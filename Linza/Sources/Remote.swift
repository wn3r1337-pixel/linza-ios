import Foundation
import MediaPlayer
import Speech

// MARK: - Касания очков через «сейчас играет»

enum RemoteCommand: String {
  case toggle = "касание"
  case next = "двойное касание"
  case previous = "тройное касание"
}

@MainActor
final class RemoteControl {
  var onCommand: ((RemoteCommand) -> Void)?
  private var enabled = false

  func enable() {
    guard !enabled else { return }
    enabled = true
    let c = MPRemoteCommandCenter.shared()
    let map: [(MPRemoteCommand, RemoteCommand)] = [
      (c.togglePlayPauseCommand, .toggle),
      (c.playCommand, .toggle),
      (c.pauseCommand, .toggle),
      (c.stopCommand, .toggle),
      (c.nextTrackCommand, .next),
      (c.previousTrackCommand, .previous),
    ]
    for (cmd, rc) in map {
      cmd.isEnabled = true
      _ = cmd.addTarget { [weak self] _ in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.onCommand?(rc) } }
        return .success
      }
    }
  }

  func disable() {
    guard enabled else { return }
    enabled = false
    let c = MPRemoteCommandCenter.shared()
    for cmd in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand, c.stopCommand, c.nextTrackCommand, c.previousTrackCommand] {
      cmd.removeTarget(nil)
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
  }

  func update(title: String, artist: String) {
    guard enabled else { return }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = [
      MPMediaItemPropertyTitle: title,
      MPMediaItemPropertyArtist: artist,
      MPMediaItemPropertyAlbumTitle: "Касание очков — вопрос",
      MPNowPlayingInfoPropertyPlaybackRate: 1.0,
      MPNowPlayingInfoPropertyIsLiveStream: true,
    ]
  }
}

// MARK: - Слово-активатор (распознавание на устройстве)

@MainActor
final class WakeListener {
  var onWake: (() -> Void)?
  var onFatal: ((String) -> Void)?

  private var recognizer: SFSpeechRecognizer?
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var restartTimer: Timer?
  private weak var mic: MicPipeline?
  private var phrase = ""
  private var gen = 0
  private var paused = false
  private var beganAt = Date()
  private var quickFails = 0

  var isOn: Bool { recognizer != nil }

  static func normalize(_ s: String) -> String {
    s.lowercased()
      .replacingOccurrences(of: "ё", with: "е")
      .replacingOccurrences(of: "[^\\p{L}\\p{N} ]", with: " ", options: .regularExpression)
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmed
  }

  /// Возвращает текст ошибки, если слово-активатор недоступно.
  func start(mic: MicPipeline, localeId: String, phrase: String) -> String? {
    stop()
    guard let r = SFSpeechRecognizer(locale: Locale(identifier: localeId)) else {
      return "Слово-активатор не поддерживает этот язык."
    }
    guard r.supportsOnDeviceRecognition else {
      return "Для слова-активатора нужно распознавание речи на iPhone без интернета, а для этого языка его нет. Включи диктовку на этом языке в настройках iPhone."
    }
    let p = Self.normalize(phrase)
    guard !p.isEmpty else { return "Укажи слово-активатор в настройках." }
    recognizer = r
    self.mic = mic
    self.phrase = p
    paused = false
    quickFails = 0
    begin()
    return nil
  }

  func stop() {
    stopTask()
    recognizer = nil
  }

  func pause() {
    paused = true
    stopTask()
  }

  func resume() {
    guard recognizer != nil, paused || task == nil else { return }
    paused = false
    if task == nil { begin() }
  }

  /// Убирает слово-активатор из начала распознанного вопроса.
  func strip(_ text: String) -> String {
    let lower = text.lowercased().replacingOccurrences(of: "ё", with: "е")
    let words = phrase.split(separator: " ").map(String.init)
    guard let first = words.first, let r = lower.range(of: first) else { return text }
    var idx = r.upperBound
    for w in words.dropFirst() {
      if let r2 = lower.range(of: w, range: idx..<lower.endIndex) { idx = r2.upperBound }
    }
    let offset = lower.distance(from: lower.startIndex, to: idx)
    guard offset <= text.count else { return text }
    let rest = text[text.index(text.startIndex, offsetBy: offset)...]
    return String(rest).trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
  }

  private func begin() {
    guard let r = recognizer, let mic, !paused else { return }
    gen += 1
    let g = gen
    let req = SFSpeechAudioBufferRecognitionRequest()
    req.requiresOnDeviceRecognition = true
    req.shouldReportPartialResults = true
    req.contextualStrings = [phrase]
    request = req
    beganAt = Date()
    mic.setWakeRequest(req)
    task = r.recognitionTask(with: req) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let ended = (result?.isFinal ?? false) || error != nil
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(g, text, ended) } }
    }
    restartTimer?.invalidate()
    restartTimer = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
      DispatchQueue.main.async { MainActor.assumeIsolated { self?.restart(after: 0.1) } }
    }
  }

  private func handle(_ g: Int, _ text: String?, _ ended: Bool) {
    guard g == gen else { return }
    if let text, Self.normalize(text).contains(phrase) {
      stopTask()
      paused = true
      onWake?()
      return
    }
    if ended {
      if Date().timeIntervalSince(beganAt) < 2 { quickFails += 1 } else { quickFails = 0 }
      if quickFails >= 6 {
        stop()
        onFatal?("Слово-активатор выключено: распознавание речи iPhone не запускается.")
        return
      }
      restart(after: quickFails > 0 ? Double(quickFails) * 1.5 : 0.2)
    }
  }

  private func restart(after delay: Double) {
    stopTask()
    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
      MainActor.assumeIsolated {
        guard let self, self.recognizer != nil, !self.paused, self.task == nil else { return }
        self.begin()
      }
    }
  }

  private func stopTask() {
    gen += 1
    restartTimer?.invalidate()
    restartTimer = nil
    mic?.setWakeRequest(nil)
    request?.endAudio()
    task?.cancel()
    task = nil
    request = nil
  }
}
