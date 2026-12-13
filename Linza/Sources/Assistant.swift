import AVFoundation
import Combine
import Foundation
import Speech
import SwiftUI

enum Phase: String {
  case off, idle, listening, transcribing, thinking, speaking, photo, recording

  var label: String {
    switch self {
    case .off: return "Нажми, чтобы запустить"
    case .idle: return "Готов"
    case .listening: return "Слушаю…"
    case .transcribing: return "Распознаю…"
    case .thinking: return "Думаю…"
    case .speaking: return "Отвечаю…"
    case .photo: return "Фотографирую…"
    case .recording: return "Записываю конспект…"
    }
  }
}

enum TapSource { case ui, glasses }

struct LogItem: Identifiable, Codable, Equatable {
  var id = UUID().uuidString
  var t = Date()
  var q = ""
  var a = ""
  var meta = ""
  var hadImage = false
  /// Маленькая копия фото для карточки в журнале.
  var thumb: Data?
  var err: String?
  var ms: Double?
  var divider: String?
  /// Что прозвучало вслух, если на экране ответ длиннее (подробное решение, конспект).
  var say: String?
  /// Полная расшифровка записи для конспекта.
  var full: String?
}

struct Toast: Equatable {
  let id = UUID()
  let text: String
  let error: Bool
}

enum LogStore {
  static var url: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("log.json")
  }

  static func load() -> [LogItem] {
    guard let d = try? Data(contentsOf: url) else { return [] }
    return (try? JSONDecoder().decode([LogItem].self, from: d)) ?? []
  }

  static func save(_ items: [LogItem]) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let d = try? JSONEncoder().encode(Array(items.suffix(200))) {
      try? d.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
  }
}

/// Сердце Линзы: касание → запись → распознавание → ответ модели → озвучка.
@MainActor
final class Assistant: ObservableObject {
  @Published private(set) var phase: Phase = .off
  @Published var level: Float = 0
  @Published var heard = ""
  @Published var toast: Toast?
  @Published private(set) var log: [LogItem] = []
  @Published var pendingImage: Data?
  @Published var showSettings = false
  @Published private(set) var lastRemote = ""
  @Published private(set) var micInfo = ""
  @Published private(set) var lecture: LectureState?

  let store: SettingsStore
  let glasses = Glasses()

  private let mic = MicPipeline()
  private let speaker = Speaker()
  private let earcons = Earcons()
  private let gallery = GalleryWatcher()
  private let loop = SilentLoop()
  private let remote = RemoteControl()
  private let wake = WakeListener()

  private var turn = 0
  private var work: Task<Void, Never>?
  private var history: [Msg] = []
  private var lastActivity = Date()
  private var lastTap = Date.distantPast
  private var inBackground = false
  private var toastTask: Task<Void, Never>?
  private var saveTask: Task<Void, Never>?
  private var observers: [NSObjectProtocol] = []
  private var settingsSub: AnyCancellable?
  private var gallerySub: AnyCancellable?
  private var lectureChain: Task<Void, Never>?
  private var reminderTask: Task<Void, Never>?
  let notes = NotesStore.shared

  var armed: Bool { phase != .off }
  var snap: Snap { store.snapshot() }

  var hint: String {
    switch phase {
    case .off: return "Ответы будут звучать в очках, если они подключены к iPhone по Bluetooth"
    case .idle:
      var h = "Коснись сенсора на дужке очков или нажми на линзу"
      if store.s.wakeWord && store.s.alwaysOnMic { h += ", или скажи «\(store.s.wakePhrase)»" }
      return h
    case .listening: return "Говори. Замолчишь — вопрос уйдёт сам. Касание — отправить сразу"
    case .transcribing, .thinking: return "Касание — отменить"
    case .speaking: return "Касание — перебить и спросить снова"
    case .photo: return "Камера очков делает снимок"
    case .recording: return "Записываю и расшифровываю. «Готово» или двойное касание очков — закончить и сделать конспект"
    }
  }

  init(store: SettingsStore) {
    self.store = store
    log = LogStore.load()
    speaker.onStart = { [weak self] in
      guard let self, self.phase == .thinking else { return }
      self.phase = .speaking
      self.updateNowPlaying()
    }
    speaker.onWarn = { [weak self] e in
      self?.showToast("Облачный голос недоступен: \(errText(e)). Говорю голосом iPhone.", error: true)
    }
    remote.onCommand = { [weak self] c in self?.onRemote(c) }
    wake.onWake = { [weak self] in self?.onWakeWord() }
    wake.onFatal = { [weak self] m in self?.showToast(m, error: true) }
    mic.onRestartFailed = { [weak self] e in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.micFailed(e) } }
    }
    observeAudioSession()
    gallery.onNewPhoto = { [weak self] d in self?.galleryPhoto(d) }
    gallerySub = store.$s
      .map(\.galleryPhoto)
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] _ in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.syncGallery() } }
      }
    settingsSub = store.$s
      .removeDuplicates { a, b in
        a.alwaysOnMic == b.alwaysOnMic && a.wakeWord == b.wakeWord && a.wakePhrase == b.wakePhrase && a.sttLang == b.sttLang
      }
      .dropFirst()
      .sink { [weak self] _ in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.applyAudioSettings() } }
      }
  }

  // MARK: Включение и выключение

  func arm() {
    guard phase == .off else { return }
    phase = .idle
    remote.enable()
    updateNowPlaying()
    if store.s.geo { Geo.shared.refresh() }
    startReminderLoop()
    Task {
      let ok = await AVAudioApplication.requestRecordPermission()
      guard self.armed else { return }
      if !ok {
        self.showToast("Нет доступа к микрофону. Разреши его: Настройки iPhone → Линза.", error: true)
      }
      if self.store.s.wakeWord || self.snap.sttMode == .apple {
        try? await SpeechAuth.ensure()
      }
      self.reassertAudio()
      self.syncGallery()
      await self.earcons.play(.ready)
      if !self.snap.hasKey() && !self.inBackground { self.showSettings = true }
    }
  }

  func disarm() {
    if phase == .recording { abortLecture() }
    reminderTask?.cancel()
    reminderTask = nil
    cancelTurn()
    wake.stop()
    mic.stop()
    loop.stop()
    remote.disable()
    glasses.stopSession()
    gallery.stop()
    AudioSessionCtl.deactivate()
    phase = .off
    level = 0
    heard = ""
  }

  /// Восстанавливает звук: сессию, тихую петлю, микрофон и слово-активатор.
  private func reassertAudio() {
    guard armed else { return }
    do {
      if store.s.alwaysOnMic {
        try AudioSessionCtl.record()
        loop.start()
        if !mic.running { try mic.start() }
      } else {
        if !mic.running { try AudioSessionCtl.playback() }
        loop.start()
      }
    } catch {
      micFailed(error)
    }
    micInfo = AudioSessionCtl.inputName
    if phase == .idle { startWakeIfNeeded() }
    updateNowPlaying()
  }

  private func applyAudioSettings() {
    guard armed else { return }
    wake.stop()
    if !store.s.alwaysOnMic {
      if store.s.wakeWord { showToast("Слово-активатор работает только с постоянно включённым микрофоном", error: false) }
      if phase == .idle {
        mic.stop()
        try? AudioSessionCtl.playback()
      }
    }
    reassertAudio()
  }

  private func micFailed(_ e: Error) {
    showToast("Микрофон отключился: \(errText(e)). Открой Линзу, чтобы включить его снова.", error: true)
    Task { await earcons.play(.error) }
  }

  private func startWakeIfNeeded() {
    guard store.s.wakeWord, store.s.alwaysOnMic, mic.running else {
      wake.stop()
      return
    }
    guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
      showToast("Для слова-активатора разреши распознавание речи: Настройки iPhone → Линза.", error: true)
      return
    }
    if wake.isOn {
      wake.resume()
      return
    }
    if let err = wake.start(mic: mic, localeId: snap.localeId, phrase: store.s.wakePhrase) {
      showToast(err, error: true)
    }
  }

  private func releaseMicIfTapMode() {
    guard !store.s.alwaysOnMic, mic.running else { return }
    mic.stop()
    try? AudioSessionCtl.playback()
    loop.start()
  }

  // MARK: Жизненный цикл

  func scenePhaseChanged(_ p: ScenePhase) {
    switch p {
    case .active:
      inBackground = false
      if armed { reassertAudio() }
    case .background:
      inBackground = true
      updateNowPlaying()
    default:
      break
    }
  }

  private func observeAudioSession() {
    let nc = NotificationCenter.default
    observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
      let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
      let type = raw.flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
      MainActor.assumeIsolated { self?.interruption(type) }
    })
    observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, self.armed else { return }
        self.mic.stop()
        self.loop.stop()
        self.reassertAudio()
      }
    })
    observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.micInfo = AudioSessionCtl.inputName }
    })
  }

  private func interruption(_ type: AVAudioSession.InterruptionType?) {
    guard armed, let type else { return }
    switch type {
    case .began:
      if phase != .idle && phase != .recording {
        cancelTurn()
        setIdle()
      }
      wake.pause()
    case .ended:
      Task {
        try? await Task.sleep(nanoseconds: 600_000_000)
        self.mic.stop()
        self.reassertAudio()
      }
    @unknown default:
      break
    }
  }

  private func updateNowPlaying() {
    let sn = snap
    remote.update(title: "Линза · \(phase.label)", artist: "\(sn.provider.label) · \(sn.model(sn.provider))")
  }

  // MARK: Касания

  func onTap(_ source: TapSource) {
    let now = Date()
    guard now.timeIntervalSince(lastTap) > 0.6 else { return }
    lastTap = now
    switch phase {
    case .off:
      if source == .ui { arm() }
    case .idle:
      listen(followup: false)
    case .listening:
      mic.stopUtterance()
    case .transcribing, .thinking, .photo:
      cancelTurn()
      setIdle()
      Task { await earcons.play(.cancel) }
    case .speaking:
      listen(followup: false)
    case .recording:
      // Одиночное касание очков легко сделать случайно: запись заканчивают кнопкой или двойным касанием.
      if source == .ui { finishLecture() }
    }
  }

  private func onRemote(_ c: RemoteCommand) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    lastRemote = "\(c.rawValue), \(f.string(from: Date()))"
    guard armed else { return }
    loop.start()
    if phase == .recording {
      if c == .next { finishLecture() }
      updateNowPlaying()
      return
    }
    switch c {
    case .toggle: onTap(.glasses)
    case .next: if store.s.doubleTapPhoto && glasses.registered { photoQuestion() } else { onTap(.glasses) }
    case .previous: repeatLast()
    }
    updateNowPlaying()
  }

  private func onWakeWord() {
    guard armed, phase == .idle else { return }
    listen(followup: false, fromWake: true)
  }

  // MARK: Ход разговора

  private func cancelTurn() {
    turn += 1
    work?.cancel()
    work = nil
    mic.cancelUtterance()
    speaker.stop()
    level = 0
  }

  private func setIdle() {
    phase = .idle
    level = 0
    releaseMicIfTapMode()
    startWakeIfNeeded()
    updateNowPlaying()
  }

  func listen(followup: Bool, fromWake: Bool = false) {
    guard armed, phase != .recording else { return }
    cancelTurn()
    let t = turn
    let sn = snap
    guard sn.hasKey() else {
      setIdle()
      complain("Добавь ключ \(sn.provider.label) в настройках", spoken: "Нужен ключ в настройках.")
      if !inBackground { showSettings = true }
      return
    }
    expireContext()
    if store.s.geo { Geo.shared.refresh() }
    wake.pause()
    heard = ""
    phase = .listening
    updateNowPlaying()
    work = Task { await self.runListen(t, followup: followup, fromWake: fromWake) }
  }

  private func runListen(_ t: Int, followup: Bool, fromWake: Bool) async {
    if !mic.running {
      if inBackground {
        setIdle()
        complain("В фоне iPhone не даёт включить микрофон. Включи «Микрофон всегда включён» в настройках или открой Линзу.",
                 spoken: "Открой Линзу на телефоне.")
        return
      }
      do {
        try AudioSessionCtl.record()
        try mic.start()
        loop.start()
        micInfo = AudioSessionCtl.inputName
        try? await Task.sleep(nanoseconds: 450_000_000)   // Bluetooth переключается на микрофон очков
      } catch {
        guard t == turn else { return }
        setIdle()
        complain("Не удалось включить микрофон: \(errText(error))", spoken: "Не удалось включить микрофон.")
        return
      }
    }
    guard t == turn else { return }
    if !fromWake { await earcons.play(.listen) }
    guard t == turn else { return }

    let s = store.s
    let cfg = VADConfig(silenceMs: s.silenceMs, sens: s.sens, noSpeechMs: followup ? 6000 : 9000)
    let res: UtteranceResult = await withCheckedContinuation { (c: CheckedContinuation<UtteranceResult, Never>) in
      mic.beginUtterance(cfg, prerollSec: fromWake ? 2.5 : 0, voiced: fromWake,
                         onLevel: { [weak self] v in MainActor.assumeIsolated { self?.level = v } },
                         done: { c.resume(returning: $0) })
    }
    guard t == turn else { return }

    var text = ""
    switch res {
    case .cancelled:
      return
    case .noData:
      mic.stop()
      setIdle()
      complain("Микрофон не передаёт звук. Нажми на линзу на экране, чтобы перезапустить.", spoken: "Микрофон молчит.")
      return
    case .noSpeech:
      setIdle()
      Task { await earcons.play(.cancel) }
      if !inBackground { showToast("Не услышала вопрос. Коснись и говори громче или ближе к очкам.", error: false) }
      return
    case .speech(let wav, _):
      releaseMicIfTapMode()
      Task { await earcons.play(.send) }
      phase = .transcribing
      updateNowPlaying()
      do {
        text = try await STT.transcribe(wav, snap: sttSnap)
      } catch {
        guard t == turn, !isCancel(error) else { return }
        setIdle()
        complain("Не удалось распознать речь. \(errText(error))", spoken: "Не удалось распознать речь. \(shortErr(error))")
        return
      }
    }
    guard t == turn else { return }

    if fromWake {
      let rest = wake.strip(text)
      if rest.isEmpty {
        listen(followup: false)
        return
      }
      text = rest
    }
    if text.isEmpty {
      setIdle()
      Task { await earcons.play(.cancel) }
      showToast("Не расслышал", error: false)
      return
    }
    heard = text
    if pendingImage == nil, store.s.autoPhoto, !store.s.translate, glasses.registered, Self.wantsPhoto(text) {
      if let err = await takeGlassesPhoto(t) {
        guard t == turn else { return }
        showToast("Фото с очков не получилось: \(err)", error: true)
        Task { await earcons.play(.error) }
      }
      guard t == turn else { return }
    }
    await ask(text, t)
  }

  /// Возвращает текст ошибки или nil, если снимок готов (лежит в pendingImage).
  private func takeGlassesPhoto(_ t: Int) async -> String? {
    let prev = phase
    phase = .photo
    updateNowPlaying()
    Task { await earcons.play(.photo) }
    do {
      let d = try await glasses.capturePhoto(appActive: !inBackground)
      if t == turn {
        pendingImage = d
        phase = prev
      }
      return nil
    } catch {
      if t == turn { phase = prev }
      return errText(error)
    }
  }

  /// Двойное касание очков или кнопка: снимок с очков и вопрос о нём.
  func photoQuestion() {
    if !armed { arm() }
    guard phase != .recording else { return }
    cancelTurn()
    let t = turn
    wake.pause()
    work = Task {
      if let err = await self.takeGlassesPhoto(t) {
        guard t == self.turn else { return }
        self.setIdle()
        self.complain("Фото с очков не получилось: \(err)", spoken: "Не получилось сделать фото.")
        return
      }
      guard t == self.turn else { return }
      self.listen(followup: false)
    }
  }

  /// Включает или выключает слежение за галереей по настройке.
  func syncGallery() {
    if armed && store.s.galleryPhoto {
      Task {
        let ok = await gallery.start()
        if !ok && !inBackground {
          showToast("Нет доступа к фото. Разреши «Все фото»: Настройки iPhone → Линза → Фото.", error: true)
        }
      }
    } else {
      gallery.stop()
    }
  }

  /// Новое фото в галерее: например, снятое кнопкой очков и импортированное Meta AI.
  private func galleryPhoto(_ data: Data) {
    guard armed, store.s.galleryPhoto, phase != .recording else { return }
    Task { await earcons.play(.photo) }
    showToast("Новое фото из галереи прикреплено", error: false)
    attachImage(data)
  }

  func attachImage(_ data: Data) {
    pendingImage = ImagePrep.prepare(data) ?? data
    if armed && (phase == .idle || phase == .speaking) { listen(followup: false) }
  }

  func askTyped(_ text: String) {
    let q = text.trimmed
    guard !q.isEmpty else { return }
    if !armed { arm() }
    guard phase != .recording else {
      showToast("Сейчас идёт запись конспекта", error: false)
      return
    }
    let sn = snap
    guard sn.hasKey() else {
      complain("Добавь ключ \(sn.provider.label) в настройках")
      showSettings = true
      return
    }
    cancelTurn()
    expireContext()
    if store.s.geo { Geo.shared.refresh() }
    wake.pause()
    heard = q
    let t = turn
    work = Task { await self.ask(q, t) }
  }

  /// Снимок настроек для распознавания: в переводчике язык речи определяется сам.
  private var sttSnap: Snap {
    let sn = snap
    guard sn.s.translate else { return sn }
    var s2 = sn.s
    s2.sttLang = "auto"
    return Snap(s: s2, keys: sn.keys)
  }

  /// Языки для выбора голоса iPhone: в переводчике — русский и язык перевода.
  private func voiceLangs(_ sn: Snap) -> [String] {
    guard sn.s.translate else { return [] }
    let code = sn.s.translateTo == "zh" ? "zh-Hans" : sn.s.translateTo
    return ["ru", code]
  }

  private func ask(_ text: String, _ t: Int) async {
    lastActivity = Date()
    let img = pendingImage
    pendingImage = nil
    let sn = snap
    let meta = sn.s.translate ? "Переводчик · ru ↔ \(sn.s.translateTo)" : "\(sn.provider.label) · \(sn.model(sn.provider))"
    let id = addLog(LogItem(q: text, meta: meta, hadImage: img != nil, thumb: img.flatMap { ImagePrep.prepare($0, maxSide: 360) }))
    let my = Msg(role: "user", text: text, image: img)
    history.append(my)
    var answered = false
    defer { if !answered { history.removeAll { $0.id == my.id } } }

    let req = ChatRequest(system: buildSystem(), msgs: historyForModel(), search: sn.s.search && !sn.s.translate,
                          geo: sn.s.geo ? Geo.shared.info : nil)
    guard let r = await streamAnswer(req, logId: id, t: t, sn: sn) else { return }
    history.append(Msg(role: "assistant", text: r.shown))
    answered = true
    if sn.s.notes && !sn.s.translate && !r.actions.isEmpty {
      let msgs = await notes.apply(r.actions)
      if !msgs.isEmpty { showToast(msgs.joined(separator: ". "), error: msgs.contains { $0.hasPrefix("Уведомления выключены") }) }
    }
    await speaker.waitDone()
    guard t == turn else { return }
    lastActivity = Date()
    if store.s.convo && armed { listen(followup: true) } else { setIdle() }
  }

  /// Получает ответ модели потоком: показывает в журнале и озвучивает только часть до «===» и служебных строк.
  /// Возвращает текст для экрана и команды заметок или nil при отмене и ошибке (ошибку уже показали).
  private func streamAnswer(_ req: ChatRequest, logId id: String, t: Int, sn: Snap) async -> (shown: String, actions: [NoteAction])? {
    let t0 = Date()
    phase = .thinking
    updateNowPlaying()
    speaker.langs = voiceLangs(sn)
    speaker.begin(sn.ttsMode, snap: sn)
    var answer = ""
    var fed = 0
    var cut = false
    do {
      let stream = Chat.stream(sn, req, onNotice: { [weak self] m in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.showToast(m, error: false) } }
      })
      for try await d in stream {
        guard t == turn else { return nil }
        answer += d
        let shown = Self.display(answer)
        updateLog(id) { $0.a = shown }
        if !cut {
          let (lim, c) = Self.speakLimit(answer, final: false)
          if lim > fed { speaker.feed((answer as NSString).substring(with: NSRange(location: fed, length: lim - fed))) }
          fed = max(fed, lim)
          cut = c
        }
      }
      guard t == turn else { return nil }
      if answer.trimmed.isEmpty { throw AppError("Пустой ответ модели") }
      if !cut {
        let (lim, c) = Self.speakLimit(answer, final: true)
        if lim > fed { speaker.feed((answer as NSString).substring(with: NSRange(location: fed, length: lim - fed))) }
        fed = max(fed, lim)
        cut = c
      }
      speaker.finish()
      let (clean, actions) = NotesStore.extract(answer)
      let shown = Self.display(clean)
      let said = NotesStore.stripTags((answer as NSString).substring(to: fed)).trimmed
      let ms = Date().timeIntervalSince(t0) * 1000
      updateLog(id) {
        $0.a = shown
        $0.ms = ms
        $0.say = cut && !said.isEmpty ? said : nil
      }
      return (shown, actions)
    } catch {
      guard t == turn, !isCancel(error) else { return nil }
      let msg = errText(error)
      updateLog(id) { $0.err = msg }
      speaker.stop()
      setIdle()
      complain(msg, spoken: "Не получилось получить ответ. \(shortErr(error))")
      return nil
    }
  }

  /// Сколько символов (UTF-16) ответа можно озвучить: до «===» или «[[». Во время потока придерживает хвост «=» и «[».
  static func speakLimit(_ s: String, final: Bool) -> (Int, Bool) {
    let ns = s as NSString
    var cutAt = NSNotFound
    for mark in ["===", "[["] {
      let r = ns.range(of: mark)
      if r.location != NSNotFound { cutAt = min(cutAt, r.location) }
    }
    if cutAt != NSNotFound { return (cutAt, true) }
    var end = ns.length
    if !final {
      var held = 0
      while end > 0, held < 2 {
        let c = ns.character(at: end - 1)
        if c == 61 || c == 91 { end -= 1; held += 1 } else { break }   // «=» и «[»
      }
    }
    return (end, false)
  }

  /// Текст для экрана: без служебных строк, разделитель «===» становится пустой строкой.
  static func display(_ s: String) -> String {
    NotesStore.stripTags(s)
      .replacingOccurrences(of: #"[ \t]*\n?[ \t]*={3,}[ \t]*\n?"#, with: "\n\n", options: .regularExpression)
      .trimmed
  }

  // MARK: Конспект

  /// Начинает долгую запись: лекция, урок, встреча. Расшифровка идёт кусками по ходу записи.
  func startLecture() {
    if !armed { arm() }
    guard phase != .recording else { return }
    let sn = snap
    guard sn.hasKey() else {
      complain("Добавь ключ \(sn.provider.label) в настройках")
      showSettings = true
      return
    }
    cancelTurn()
    wake.pause()
    phase = .recording
    lecture = LectureState()
    updateNowPlaying()
    let t = turn
    work = Task {
      if !self.mic.running {
        do {
          try AudioSessionCtl.record()
          try self.mic.start()
          self.loop.start()
          self.micInfo = AudioSessionCtl.inputName
        } catch {
          guard t == self.turn else { return }
          self.lecture = nil
          self.setIdle()
          self.complain("Не удалось включить микрофон: \(errText(error))", spoken: "Не удалось включить микрофон.")
          return
        }
      }
      self.mic.startRecording(chunkSec: 45) { [weak self] f, sr, voiced in
        MainActor.assumeIsolated { self?.lectureChunk(f, sr, voiced) }
      }
      await self.earcons.play(.listen)
    }
    showToast("Записываю. Можно заблокировать телефон. Закончить — «Готово» или двойное касание очков.", error: false)
  }

  private func lectureChunk(_ f: [Float], _ sr: Double, _ voiced: Bool) {
    guard lecture != nil else { return }
    let idx = lecture!.parts.count
    lecture!.parts.append("")
    guard voiced else { return }
    lecture!.pending += 1
    let prev = lectureChain
    let sn = sttSnap
    lectureChain = Task {
      await prev?.value
      let wav = await Task.detached { () -> Data in
        let (s16, r) = Wav.to16k(f, sr)
        return Wav.encode(s16, rate: r)
      }.value
      var text = ""
      do {
        text = try await STT.transcribe(wav, snap: sn)
      } catch {
        if !isCancel(error) { self.showToast("Кусок записи не распознался: \(errText(error))", error: true) }
      }
      guard self.lecture != nil, idx < self.lecture!.parts.count else { return }
      self.lecture!.parts[idx] = text
      self.lecture!.pending -= 1
    }
  }

  /// Заканчивает запись, дожидается расшифровки и делает конспект.
  func finishLecture() {
    guard phase == .recording, lecture != nil else { return }
    cancelTurn()
    let t = turn
    phase = .transcribing
    updateNowPlaying()
    Task { await earcons.play(.send) }
    work = Task {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        self.mic.stopRecording(flush: true) { c.resume() }
      }
      await self.lectureChain?.value
      guard t == self.turn, let lec = self.lecture else { return }
      self.lecture = nil
      self.lectureChain = nil
      let transcript = lec.text.trimmed
      let mins = max(1, Int((Date().timeIntervalSince(lec.started) / 60).rounded()))
      if transcript.isEmpty {
        self.setIdle()
        self.complain("В записи не удалось разобрать речь", spoken: "Ничего не разобрала.")
        return
      }
      await self.summarize(transcript, minutes: mins, t)
    }
  }

  /// Выключение во время записи: сохраняем расшифровку без конспекта.
  private func abortLecture() {
    mic.stopRecording(flush: false) {}
    if let lec = lecture, !lec.text.trimmed.isEmpty {
      _ = addLog(LogItem(q: "Запись (без конспекта)", a: lec.text, meta: "Конспект", full: lec.text))
    }
    lecture = nil
    lectureChain = nil
  }

  private func summarize(_ transcript: String, minutes: Int, _ t: Int) async {
    let sn = snap
    let id = addLog(LogItem(q: "Конспект · \(minutes) мин", meta: "\(sn.provider.label) · \(sn.model(sn.provider))", full: transcript))
    let sys = """
    Ты делаешь конспект по расшифровке лекции, урока, встречи или разговора. Расшифровка получена из речи кусками и может содержать ошибки распознавания — исправляй их по смыслу, ничего не выдумывай.
    Формат ответа: сначала одно–два предложения — самое главное; их озвучат в очках. Затем отдельная строка ===. Затем подробный конспект для экрана с разделами: «Коротко»; «Главное» — пункты; «Задачи и договорённости» — кто, что и к какому сроку; «Термины и формулы»; «Вопросы на потом». Пустые разделы пропускай.
    Без markdown: заголовок раздела — отдельной строкой, пункты начинай с «— ». Пиши на языке расшифровки.
    """
    let req = ChatRequest(system: sys, msgs: [Msg(role: "user", text: "Расшифровка, \(minutes) мин:\n\n\(transcript)")],
                          search: false, geo: nil)
    guard let r = await streamAnswer(req, logId: id, t: t, sn: sn) else { return }
    // В историю диалога: можно сразу спросить «какие задачи нам дали?».
    let clip = transcript.count > 30000 ? "…" + String(transcript.suffix(30000)) : transcript
    history.append(Msg(role: "user", text: "Я записал лекцию или встречу (\(minutes) мин). Расшифровка:\n\(clip)\n\nСделай конспект."))
    history.append(Msg(role: "assistant", text: r.shown))
    lastActivity = Date()
    await speaker.waitDone()
    guard t == turn else { return }
    setIdle()
  }

  // MARK: Напоминания

  private func startReminderLoop() {
    reminderTask?.cancel()
    reminderTask = Task { [weak self] in
      while !Task.isCancelled {
        self?.checkReminders()
        try? await Task.sleep(nanoseconds: 15_000_000_000)
      }
    }
  }

  /// Пришло время напоминания — проговариваем его в очках, если Линза свободна.
  private func checkReminders() {
    guard armed, store.s.notes, phase == .idle, let r = notes.due().first else { return }
    notes.markSpoken(r.id)
    _ = addLog(LogItem(q: "Напоминание", a: r.text, meta: "Заметки"))
    cancelTurn()
    let t = turn
    let sn = snap
    phase = .speaking
    updateNowPlaying()
    work = Task {
      await self.earcons.play(.ready)
      guard t == self.turn else { return }
      self.speaker.langs = []
      self.speaker.begin(sn.ttsMode, snap: sn)
      self.speaker.feed("Напоминание: \(r.text)")
      self.speaker.finish()
      await self.speaker.waitDone()
      if t == self.turn { self.setIdle() }
    }
  }

  private func repeatLast() {
    guard phase != .recording, let last = log.last(where: { $0.divider == nil && !$0.a.isEmpty }) else { return }
    cancelTurn()
    let t = turn
    let sn = snap
    phase = .speaking
    updateNowPlaying()
    speaker.langs = voiceLangs(sn)
    speaker.begin(sn.ttsMode, snap: sn)
    speaker.feed(last.say ?? last.a)
    speaker.finish()
    work = Task {
      await self.speaker.waitDone()
      if t == self.turn { self.setIdle() }
    }
  }

  func newDialog() {
    guard phase != .recording else { return }
    cancelTurn()
    history = []
    pendingImage = nil
    heard = ""
    addDivider("Новый диалог")
    if armed { setIdle() }
    showToast("Начинаем заново", error: false)
  }

  // MARK: Контекст для модели

  private func buildSystem() -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "ru_RU")
    f.dateFormat = "EEEE, d MMMM yyyy, HH:mm"
    let st = store.s
    if st.translate {
      return """
      Ты — переводчик в умных очках. Человек слышит перевод через динамики очков.
      Если реплика на русском — переведи её на язык: \(langName(st.translateTo)). Если реплика на любом другом языке — переведи её на русский.
      Выводи только перевод: без пояснений, кавычек, транскрипции и пометок вроде «Перевод:». Переводи естественно, как сказал бы носитель языка, сохраняй смысл, тон и вежливость.
      Если приложено фото — переведи текст на нём на русский (а русский текст — на язык: \(langName(st.translateTo))).
      Реплика распознана из речи и может содержать ошибки — угадывай смысл.
      """
    }
    let base = st.sys.trimmed.isEmpty ? defaultSystemPrompt : st.sys.trimmed
    var s = base
    if st.detailed {
      s += "\n\nРежим подробных решений. Если просят решить задачу, пример или уравнение, что-то рассчитать, объяснить или разобрать: сначала одно–два предложения с итоговым ответом — их озвучат. Затем отдельная строка ===. После неё — подробное решение для экрана: по шагам, с формулами и промежуточными вычислениями. Формулы пиши простым текстом: x^2, sqrt(2), дроби через /. Для экрана можно использовать нумерованные шаги. Если вопрос простой и разбор не нужен — отвечай как обычно, без ===."
    } else {
      s += "\n\nЕсли просят решить задачу или пример — дай итоговый ответ и, если нужно, одну короткую фразу пояснения, без расписывания шагов."
    }
    s += "\n\nСейчас \(f.string(from: Date())), часовой пояс \(TimeZone.current.identifier)."
    if st.geo, let line = Geo.shared.promptLine { s += " " + line }
    if st.notes { s += "\n\n" + notes.promptBlock() }
    return s
  }

  private func historyForModel() -> [Msg] {
    var h = Array(history.suffix(store.s.translate ? 6 : 20))
    while let f = h.first, f.role != "user" { h.removeFirst() }
    let lastImg = h.lastIndex { $0.image != nil }
    return h.enumerated().map { i, m in
      if m.image != nil && i != lastImg {
        return Msg(role: m.role, text: m.text + " [к этому сообщению было приложено фото]", image: nil)
      }
      return m
    }
  }

  private func expireContext() {
    let mins = store.s.contextMin
    if mins > 0, !history.isEmpty, Date().timeIntervalSince(lastActivity) > mins * 60 {
      history = []
      addDivider("Новый разговор")
    }
  }

  static func wantsPhoto(_ text: String) -> Bool {
    let s = text.lowercased().replacingOccurrences(of: "ё", with: "е")
    let p = "сфоткай|сфотографируй|сделай (фото|снимок)|(на|по|с) (фото|снимке|картинке)|что (я )?(сейчас )?вижу|что (там|передо мной|впереди|у меня в руках?)|посмотри|глянь|взгляни|что (ты )?видишь|прочитай,? что|что (тут|там|здесь) написано|опиши,? что (я )?вижу|what am i (looking at|seeing)|look at this|read (this|that)"
    // «Не фотографируй», «без фото» — точно не снимаем.
    if s.matches("(не|без) ?(с?фот|сним|фоткай)|без фото|no photo|don.t (take|snap)") { return false }
    return s.matches(p)
  }

  // MARK: Сообщения

  func complain(_ display: String, spoken: String? = nil) {
    showToast(display, error: true)
    let say = spoken ?? display
    Task {
      await self.earcons.play(.error)
      guard self.armed, self.phase == .idle, !self.speaker.isActive else { return }
      self.speaker.begin(.system, snap: self.snap)
      self.speaker.feed(say)
      self.speaker.finish()
    }
  }

  func showToast(_ text: String, error: Bool) {
    toast = Toast(text: text, error: error)
    toastTask?.cancel()
    toastTask = Task {
      try? await Task.sleep(nanoseconds: error ? 6_000_000_000 : 2_800_000_000)
      if !Task.isCancelled { self.toast = nil }
    }
  }

  // MARK: Журнал

  @discardableResult
  private func addLog(_ item: LogItem) -> String {
    log.append(item)
    saveLogSoon()
    return item.id
  }

  private func updateLog(_ id: String, _ change: (inout LogItem) -> Void) {
    guard let i = log.lastIndex(where: { $0.id == id }) else { return }
    change(&log[i])
    saveLogSoon()
  }

  private func addDivider(_ text: String) {
    var it = LogItem()
    it.divider = text
    log.append(it)
    saveLogSoon()
  }

  func clearLog() {
    log = []
    LogStore.save([])
  }

  private func saveLogSoon() {
    saveTask?.cancel()
    saveTask = Task {
      try? await Task.sleep(nanoseconds: 1_000_000_000)
      guard !Task.isCancelled else { return }
      LogStore.save(self.log)
    }
  }
}
