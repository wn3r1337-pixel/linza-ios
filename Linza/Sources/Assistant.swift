import AVFoundation
import Combine
import Foundation
import Speech
import SwiftUI

enum Phase: String {
  case off, idle, listening, transcribing, thinking, speaking, photo

  var label: String {
    switch self {
    case .off: return "Нажми, чтобы запустить"
    case .idle: return "Готов"
    case .listening: return "Слушаю…"
    case .transcribing: return "Распознаю…"
    case .thinking: return "Думаю…"
    case .speaking: return "Отвечаю…"
    case .photo: return "Фотографирую…"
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
      if phase != .idle {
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
    }
  }

  private func onRemote(_ c: RemoteCommand) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    lastRemote = "\(c.rawValue), \(f.string(from: Date()))"
    guard armed else { return }
    loop.start()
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
    guard armed else { return }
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
        text = try await STT.transcribe(wav, snap: snap)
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
    if pendingImage == nil, store.s.autoPhoto, glasses.registered, Self.wantsPhoto(text) {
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
    guard armed, store.s.galleryPhoto else { return }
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

  private func ask(_ text: String, _ t: Int) async {
    lastActivity = Date()
    let img = pendingImage
    pendingImage = nil
    let sn = snap
    let t0 = Date()
    let id = addLog(LogItem(q: text, meta: "\(sn.provider.label) · \(sn.model(sn.provider))", hadImage: img != nil, thumb: img.flatMap { ImagePrep.prepare($0, maxSide: 360) }))
    let my = Msg(role: "user", text: text, image: img)
    history.append(my)
    var answered = false
    defer { if !answered { history.removeAll { $0.id == my.id } } }

    phase = .thinking
    updateNowPlaying()
    speaker.begin(sn.ttsMode, snap: sn)
    let req = ChatRequest(system: buildSystem(), msgs: historyForModel(), search: sn.s.search,
                          geo: sn.s.geo ? Geo.shared.info : nil)
    var answer = ""
    do {
      let stream = Chat.stream(sn, req, onNotice: { [weak self] m in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.showToast(m, error: false) } }
      })
      for try await d in stream {
        guard t == turn else { return }
        answer += d
        let a = answer
        updateLog(id) { $0.a = a }
        speaker.feed(d)
      }
      guard t == turn else { return }
      if answer.trimmed.isEmpty { throw AppError("Пустой ответ модели") }
      speaker.finish()
      history.append(Msg(role: "assistant", text: answer))
      answered = true
      let ms = Date().timeIntervalSince(t0) * 1000
      updateLog(id) { $0.ms = ms }
    } catch {
      guard t == turn, !isCancel(error) else { return }
      let msg = errText(error)
      updateLog(id) { $0.err = msg }
      speaker.stop()
      setIdle()
      complain(msg, spoken: "Не получилось получить ответ. \(shortErr(error))")
      return
    }
    await speaker.waitDone()
    guard t == turn else { return }
    lastActivity = Date()
    if store.s.convo && armed { listen(followup: true) } else { setIdle() }
  }

  private func repeatLast() {
    guard let last = log.last(where: { $0.divider == nil && !$0.a.isEmpty }) else { return }
    cancelTurn()
    let t = turn
    let sn = snap
    phase = .speaking
    updateNowPlaying()
    speaker.begin(sn.ttsMode, snap: sn)
    speaker.feed(last.a)
    speaker.finish()
    work = Task {
      await self.speaker.waitDone()
      if t == self.turn { self.setIdle() }
    }
  }

  func newDialog() {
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
    let base = store.s.sys.trimmed.isEmpty ? defaultSystemPrompt : store.s.sys.trimmed
    var s = base + "\n\nСейчас \(f.string(from: Date())), часовой пояс \(TimeZone.current.identifier)."
    if store.s.geo, let line = Geo.shared.promptLine { s += " " + line }
    return s
  }

  private func historyForModel() -> [Msg] {
    var h = Array(history.suffix(20))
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
