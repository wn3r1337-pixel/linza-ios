import AVFoundation
import NaturalLanguage
import Foundation
import Speech

// MARK: - Аудиосессия

enum AudioSessionCtl {
  /// Запись через микрофон очков (Bluetooth HFP); без очков — микрофон и громкий динамик телефона.
  static func record() throws {
    let s = AVAudioSession.sharedInstance()
    if s.category != .playAndRecord || !s.categoryOptions.contains(.allowBluetoothHFP) {
      try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
    }
    try s.setActive(true)
    preferGlassesMic()
  }

  /// Только воспроизведение: звук в очках в хорошем качестве (A2DP).
  static func playback() throws {
    let s = AVAudioSession.sharedInstance()
    if s.category != .playback {
      try s.setCategory(.playback, mode: .default, options: [])
    }
    try s.setActive(true)
  }

  static func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  static func preferGlassesMic() {
    let s = AVAudioSession.sharedInstance()
    if let bt = s.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) {
      try? s.setPreferredInput(bt)
    }
  }

  /// Название текущего входа: «очки» или «телефон».
  static var inputName: String {
    let s = AVAudioSession.sharedInstance()
    if let i = s.currentRoute.inputs.first {
      return i.portType == .bluetoothHFP ? "очки (\(i.portName))" : i.portName
    }
    return "нет"
  }

  static var glassesConnected: Bool {
    let s = AVAudioSession.sharedInstance()
    let out = s.currentRoute.outputs.contains { [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE].contains($0.portType) }
    let inp = s.availableInputs?.contains { $0.portType == .bluetoothHFP } ?? false
    return out || inp
  }
}

// MARK: - Проигрыватель коротких звуков и облачного голоса

@MainActor
final class ClipPlayer: NSObject, AVAudioPlayerDelegate {
  private var player: AVAudioPlayer?
  private var cont: CheckedContinuation<Void, Never>?

  var isPlaying: Bool { player?.isPlaying ?? false }

  /// Играет звук до конца (или до stop()).
  func play(_ data: Data, volume: Float = 1) async {
    stop()
    guard let p = try? AVAudioPlayer(data: data) else { return }
    player = p
    p.delegate = self
    p.volume = volume
    p.prepareToPlay()
    let pid = ObjectIdentifier(p)
    let limit = p.duration + 2
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      cont = c
      if !p.play() { finish(pid) }
      DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
        MainActor.assumeIsolated { self?.finish(pid) }
      }
    }
  }

  func stop() {
    guard let p = player else { return }
    p.stop()
    finish(ObjectIdentifier(p))
  }

  private func finish(_ pid: ObjectIdentifier) {
    guard let p = player, ObjectIdentifier(p) == pid else { return }
    player = nil
    let c = cont
    cont = nil
    c?.resume()
  }

  nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) {
    let pid = ObjectIdentifier(p)
    DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(pid) } }
  }

  nonisolated func audioPlayerDecodeErrorDidOccur(_ p: AVAudioPlayer, error: Error?) {
    let pid = ObjectIdentifier(p)
    DispatchQueue.main.async { MainActor.assumeIsolated { self.finish(pid) } }
  }
}

// MARK: - Тихая петля: Линза становится «сейчас играет», и касание очков приходит к ней

@MainActor
final class SilentLoop {
  private var player: AVAudioPlayer?

  private lazy var silence: Data = {
    let sr = 8000, n = sr * 10
    var f = [Float](repeating: 0, count: n)
    for i in 0..<n { f[i] = Float.random(in: -0.00003...0.00003) }
    return Wav.encode(f, rate: sr)
  }()

  var isPlaying: Bool { player?.isPlaying ?? false }

  func start() {
    if player == nil {
      player = try? AVAudioPlayer(data: silence)
      player?.numberOfLoops = -1
      player?.volume = 1
      player?.prepareToPlay()
    }
    if player?.isPlaying == false { player?.play() }
  }

  func stop() {
    player?.stop()
    player = nil
  }
}

// MARK: - Сигналы

enum Earcon: String {
  case ready, listen, send, cancel, error, photo

  var spec: [(Double, Double)] {
    switch self {
    case .ready: return [(659, 70), (0, 25), (880, 70), (0, 25), (1319, 120)]
    case .listen: return [(784, 70), (0, 30), (1175, 120)]
    case .send: return [(1175, 60), (0, 25), (880, 100)]
    case .cancel: return [(523, 140)]
    case .error: return [(330, 120), (0, 70), (262, 180)]
    case .photo: return [(1568, 40), (0, 40), (1568, 40)]
    }
  }
}

@MainActor
final class Earcons {
  private let player = ClipPlayer()
  private var cache: [Earcon: Data] = [:]

  func play(_ e: Earcon) async {
    if cache[e] == nil { cache[e] = Self.make(e.spec) }
    await player.play(cache[e]!)
  }

  func stop() { player.stop() }

  private static func make(_ spec: [(Double, Double)], vol: Float = 0.3) -> Data {
    let sr = 44100.0
    let total = spec.reduce(0) { $0 + $1.1 }
    var out = [Float](repeating: 0, count: Int((total / 1000 * sr).rounded(.up)))
    var o = 0
    for (f, ms) in spec {
      let n = Int((ms / 1000 * sr).rounded())
      var i = 0
      while i < n && o < out.count {
        if f > 0 {
          let env = max(0, min(1, Double(i) / (sr * 0.008), Double(n - i) / (sr * 0.035)))
          out[o] = Float(sin(2 * Double.pi * f * Double(i) / sr) * env) * vol
        }
        i += 1
        o += 1
      }
    }
    return Wav.encode(out, rate: Int(sr))
  }
}

// MARK: - Системный голос iPhone

@MainActor
final class SystemVoice: NSObject, AVSpeechSynthesizerDelegate {
  private let synth = AVSpeechSynthesizer()
  private var cont: CheckedContinuation<Void, Never>?
  private var current: AVSpeechUtterance?

  override init() {
    super.init()
    synth.delegate = self
    synth.usesApplicationAudioSession = true
  }

  static func voices() -> [AVSpeechSynthesisVoice] {
    AVSpeechSynthesisVoice.speechVoices()
      .filter { $0.language.hasPrefix("ru") || $0.language.hasPrefix("en") }
      .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
  }

  static func pick(lang: String, preferred: String) -> AVSpeechSynthesisVoice? {
    let pre = String(lang.split(separator: "-").first ?? "ru").lowercased()
    if !preferred.isEmpty, let v = AVSpeechSynthesisVoice(identifier: preferred), v.language.lowercased().hasPrefix(pre) { return v }
    let c = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.lowercased().hasPrefix(pre) }
    return c.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: lang)
  }

  /// Язык фразы: из заданных вариантов (переводчик) или любой.
  static func language(of text: String, among: [String]) -> String {
    let r = NLLanguageRecognizer()
    if !among.isEmpty {
      r.languageConstraints = among.map { NLLanguage(rawValue: $0) }
    } else if text.matches("[а-яё]") {
      return "ru-RU"
    } else {
      r.languageHints = [.english: 0.6, .russian: 0.2]
    }
    r.processString(text)
    if let l = r.dominantLanguage?.rawValue { return l }
    return text.matches("[а-яё]") ? "ru-RU" : "en-US"
  }

  func say(_ text: String, rate: Double, voiceId: String, langs: [String] = []) async {
    stop()
    let u = AVSpeechUtterance(string: text)
    let lang = Self.language(of: text, among: langs)
    u.voice = Self.pick(lang: lang, preferred: voiceId)
    let r = AVSpeechUtteranceDefaultSpeechRate * Float(max(0.5, min(2, rate)))
    u.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(AVSpeechUtteranceMaximumSpeechRate, r))
    current = u
    let limit = 4 + Double(text.count) * 0.11 / max(0.5, rate)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      cont = c
      synth.speak(u)
      DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
        MainActor.assumeIsolated { self?.done(u) }
      }
    }
  }

  func stop() {
    if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    if let u = current { done(u) }
  }

  private func done(_ u: AVSpeechUtterance) {
    guard current === u else { return }
    current = nil
    let c = cont
    cont = nil
    c?.resume()
  }

  nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
    DispatchQueue.main.async { MainActor.assumeIsolated { self.done(u) } }
  }

  nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
    DispatchQueue.main.async { MainActor.assumeIsolated { self.done(u) } }
  }
}

// MARK: - Определение конца фразы (VAD)

struct VADConfig {
  var silenceMs: Double
  var sens: Int
  var noSpeechMs: Double
  var maxMs: Double = 45000
}

enum UtteranceResult {
  case speech(Data, Double)
  case noSpeech
  case noData
  case cancelled
}

/// Копит звук и решает, когда человек договорил. Работает только на очереди аудио.
final class Utterance {
  let cfg: VADConfig
  var onLevel: ((Float) -> Void)?
  var onDone: ((UtteranceResult) -> Void)?

  private var chunks: [[Float]] = []
  private var times: [Double] = []
  private var t: Double = 0
  private var sr: Double = 48000
  private var floor: Float?
  private var voicedMs: Double = 0
  private var maxRms: Float = 0
  private var started = false
  private var startT: Double = 0
  private var lastVoiceT: Double = 0
  private var done = false
  private var lastFeed = Date()
  private var ignoreUntil: Double = 150
  private var timer: DispatchSourceTimer?

  init(_ cfg: VADConfig) { self.cfg = cfg }

  func startWatchdog(on queue: DispatchQueue) {
    let tm = DispatchSource.makeTimerSource(queue: queue)
    tm.schedule(deadline: .now() + 0.3, repeating: 0.3)
    tm.setEventHandler { [weak self] in
      guard let self else { return }
      if Date().timeIntervalSince(self.lastFeed) > 2.5 { self.finish(had: self.started, nodata: self.chunks.isEmpty) }
    }
    tm.resume()
    timer = tm
  }

  /// Звук, записанный до начала (например, вместе со словом-активатором).
  func prefill(_ f: [Float], sr: Double, voiced: Bool) {
    guard !f.isEmpty else { return }
    self.sr = sr
    chunks.append(f)
    times.append(t)
    t += Double(f.count) / sr * 1000
    ignoreUntil = t
    if voiced {
      started = true
      startT = 0
      lastVoiceT = t
    }
  }

  func feed(_ f: [Float], sr: Double) {
    if done || f.isEmpty { return }
    if !chunks.isEmpty && sr != self.sr { return }
    self.sr = sr
    lastFeed = Date()
    let dur = Double(f.count) / sr * 1000
    var s: Float = 0
    for x in f { s += x * x }
    let rms = (s / Float(f.count)).squareRoot()
    chunks.append(f)
    times.append(t)
    t += dur
    if t < ignoreUntil { return }   // хвост сигнала «слушаю»

    maxRms = max(maxRms, rms)
    if let fl = floor {
      floor = rms < fl ? fl * 0.6 + rms * 0.4 : fl * 0.985 + rms * 0.015
    } else {
      // Человек часто начинает говорить сразу после сигнала: не принимаем голос за фоновый шум.
      floor = min(rms, 0.003)
    }
    // Голос с микрофона очков по Bluetooth заметно тише, чем с iPhone, поэтому пороги низкие.
    let ks: [Float] = [0, 3.0, 2.2, 1.7], mins: [Float] = [0, 0.012, 0.006, 0.003]
    let idx = max(1, min(3, cfg.sens))
    let thr = max((floor ?? 0) * ks[idx], mins[idx])
    minThr = mins[idx]
    onLevel?(min(1, rms / (thr * 2.5)))

    if !started {
      if rms > thr {
        voicedMs += dur
        if voicedMs >= 160 {
          started = true
          startT = max(0, t - voicedMs - 350)
          lastVoiceT = t
        }
      } else {
        voicedMs = max(0, voicedMs - dur * 0.5)
      }
      if !started && t > cfg.noSpeechMs {
        // Детектор не уверен, но звук был: отдаём всю запись распознаванию, пусть решит оно.
        if maxRms >= minThr { forceAll() }
        finish(had: started)
      }
    } else {
      if rms > thr * 0.75 { lastVoiceT = t }
      if t - lastVoiceT >= cfg.silenceMs || t - startT >= cfg.maxMs { finish(had: true) }
    }
  }

  /// Касание «отправить сразу»: отправляем записанное, даже если детектор голоса его не заметил.
  func stop() {
    if !started && maxRms > 0.0015 { forceAll() }
    finish(had: started)
  }

  private var minThr: Float = 0.006

  private func forceAll() {
    started = true
    startT = 0
    lastVoiceT = t
  }
  func cancel() { finish(had: false, cancelled: true) }

  func finish(had: Bool, nodata: Bool = false, cancelled: Bool = false) {
    if done { return }
    done = true
    timer?.cancel()
    timer = nil
    onLevel?(0)
    if cancelled { onDone?(.cancelled); return }
    if !had { onDone?(nodata ? .noData : .noSpeech); return }
    let endT = min(t, lastVoiceT + 400)
    var all: [Float] = []
    for i in chunks.indices {
      let ts = times[i], te = ts + Double(chunks[i].count) / sr * 1000
      if te < startT || ts > endT { continue }
      all.append(contentsOf: chunks[i])
    }
    let (data, rate) = Wav.to16k(all, sr)
    onDone?(.speech(Wav.encode(data, rate: rate), Double(data.count) / Double(rate) * 1000))
  }
}

// MARK: - Микрофон

/// Постоянный поток с микрофона: буфер последних секунд, текущая фраза и слово-активатор.
final class MicPipeline {
  private let engine = AVAudioEngine()
  private let q = DispatchQueue(label: "linza.audio")
  private let wakeLock = NSLock()
  private var wakeRequest: SFSpeechAudioBufferRecognitionRequest?
  private var configObserver: NSObjectProtocol?

  // Только на главном потоке.
  private(set) var running = false
  var onRestartFailed: ((Error) -> Void)?

  // Только на очереди q.
  private var ring: [[Float]] = []
  private var ringRate: Double = 16000
  private var ringSamples = 0
  private var utt: Utterance?
  private var recorder: ChunkRecorder?

  init() {
    configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
      self?.restartAfterRouteChange()
    }
  }

  func start() throws {
    guard !running else { return }
    let input = engine.inputNode
    let fmt = input.outputFormat(forBus: 0)
    guard fmt.sampleRate > 0, fmt.channelCount > 0 else { throw AppError("Нет доступного микрофона") }
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in
      self?.tap(buf)
    }
    engine.prepare()
    do {
      try engine.start()
    } catch {
      input.removeTap(onBus: 0)
      throw error
    }
    running = true
  }

  func stop() {
    if running {
      engine.stop()
      engine.inputNode.removeTap(onBus: 0)
      running = false
    }
    q.async {
      self.utt?.cancel()
      self.utt = nil
      self.ring = []
      self.ringSamples = 0
    }
  }

  private func restartAfterRouteChange() {
    guard running else { return }
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    running = false
    q.async { self.ring = []; self.ringSamples = 0 }
    do {
      try start()
    } catch {
      onRestartFailed?(error)
    }
  }

  func setWakeRequest(_ r: SFSpeechAudioBufferRecognitionRequest?) {
    wakeLock.lock()
    wakeRequest = r
    wakeLock.unlock()
  }

  /// Поток звука (не главный).
  private func tap(_ buf: AVAudioPCMBuffer) {
    wakeLock.lock()
    let wr = wakeRequest
    wakeLock.unlock()
    wr?.append(buf)

    guard let ch = buf.floatChannelData else { return }
    let n = Int(buf.frameLength)
    let chans = Int(buf.format.channelCount)
    var mono = Array(UnsafeBufferPointer(start: ch[0], count: n))
    if chans > 1 {
      for c in 1..<chans {
        let p = ch[c]
        for i in 0..<n { mono[i] += p[i] }
      }
      let k = 1 / Float(chans)
      for i in 0..<n { mono[i] *= k }
    }
    let sr = buf.format.sampleRate
    q.async { [weak self] in self?.process(mono, sr) }
  }

  private func process(_ f: [Float], _ sr: Double) {
    if sr != ringRate {
      ring = []
      ringSamples = 0
      ringRate = sr
    }
    ring.append(f)
    ringSamples += f.count
    while ringSamples > Int(sr * 5), let first = ring.first {
      ring.removeFirst()
      ringSamples -= first.count
    }
    utt?.feed(f, sr: sr)
    recorder?.feed(f, sr: sr)
  }

  /// Долгая запись кусками (конспект). Куски приходят на главный поток.
  func startRecording(chunkSec: Double, onChunk: @escaping ([Float], Double, Bool) -> Void) {
    q.async {
      let r = ChunkRecorder(seconds: chunkSec)
      r.onChunk = { f, sr, voiced in DispatchQueue.main.async { onChunk(f, sr, voiced) } }
      self.recorder = r
    }
  }

  /// Заканчивает запись; последний кусок приходит до вызова done.
  func stopRecording(flush: Bool, done: @escaping () -> Void) {
    q.async {
      if flush { self.recorder?.flush() }
      self.recorder = nil
      DispatchQueue.main.async { done() }
    }
  }

  /// Начинает новую фразу. Колбэки приходят на главный поток; done вызывается ровно один раз.
  func beginUtterance(_ cfg: VADConfig, prerollSec: Double, voiced: Bool,
                      onLevel: @escaping (Float) -> Void, done: @escaping (UtteranceResult) -> Void) {
    q.async {
      self.utt?.cancel()
      let u = Utterance(cfg)
      u.onLevel = { v in DispatchQueue.main.async { onLevel(v) } }
      u.onDone = { [weak self, weak u] r in
        if let self, let u, self.utt === u { self.utt = nil }
        DispatchQueue.main.async { done(r) }
      }
      if prerollSec > 0, !self.ring.isEmpty {
        let need = Int(prerollSec * self.ringRate)
        var tail: [Float] = []
        for chunk in self.ring.reversed() {
          tail.insert(contentsOf: chunk, at: 0)
          if tail.count >= need { break }
        }
        if tail.count > need { tail.removeFirst(tail.count - need) }
        u.prefill(tail, sr: self.ringRate, voiced: voiced)
      }
      self.utt = u
      u.startWatchdog(on: self.q)
    }
  }

  func stopUtterance() { q.async { self.utt?.stop() } }

  func cancelUtterance() {
    q.async {
      self.utt?.cancel()
      self.utt = nil
    }
  }
}
