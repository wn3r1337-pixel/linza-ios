import AVFoundation
import Foundation
import Speech

// MARK: - WAV

enum Wav {
  static func header(sampleRate: Int, channels: Int = 1, bitsPerSample: Int = 16, dataBytes: Int) -> Data {
    var d = Data()
    func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
    func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
    d.append("RIFF"); u32(36 + dataBytes); d.append("WAVE")
    d.append("fmt "); u32(16); u16(1); u16(channels); u32(sampleRate)
    u32(sampleRate * channels * bitsPerSample / 8); u16(channels * bitsPerSample / 8); u16(bitsPerSample)
    d.append("data"); u32(dataBytes)
    return d
  }

  static func encode(_ f: [Float], rate: Int) -> Data {
    var d = header(sampleRate: rate, dataBytes: f.count * 2)
    var pcm = [Int16](repeating: 0, count: f.count)
    for i in 0..<f.count {
      let x = max(-1, min(1, f[i]))
      pcm[i] = Int16(x < 0 ? x * 32768 : x * 32767)
    }
    pcm.withUnsafeBytes { d.append(contentsOf: $0) }
    return d
  }

  /// Простая децимация до 16 кГц усреднением.
  static func to16k(_ f: [Float], _ sr: Double) -> ([Float], Int) {
    if sr <= 16000 { return (f, Int(sr.rounded())) }
    let ratio = sr / 16000
    let n = Int(Double(f.count) / ratio)
    var out = [Float](repeating: 0, count: n)
    for i in 0..<n {
      let a = Int(Double(i) * ratio), b = min(f.count, Int(Double(i + 1) * ratio))
      var s: Float = 0
      if b > a { for j in a..<b { s += f[j] } }
      out[i] = s / Float(max(1, b - a))
    }
    return (out, 16000)
  }
}

// MARK: - Разрешения на распознавание

enum SpeechAuth {
  static func ensure() async throws {
    switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized:
      return
    case .notDetermined:
      let st = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
        SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
      }
      if st == .authorized { return }
    default:
      break
    }
    throw AppError("Нет разрешения на распознавание речи. Включи его: Настройки iPhone → Линза.")
  }
}

final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  func run(_ f: () -> Void) {
    lock.lock()
    let first = !done
    done = true
    lock.unlock()
    if first { f() }
  }
}

// MARK: - Распознавание речи (STT)

enum STT {
  private static let hallucination = "^(продолжение следует|субтитры|спасибо за (просмотр|внимание)|редактор субтитров|dimatorzok|thank you for watching|thanks for watching)"

  static func clean(_ t: String) -> String {
    var s = t.trimmed
    let quotes = CharacterSet(charactersIn: "\"«“»”")
    s = s.trimmingCharacters(in: quotes).trimmed
    if s.count < 70 && s.matches(hallucination) { return "" }
    return s
  }

  static func transcribe(_ wav: Data, snap: Snap) async throws -> String {
    switch snap.sttMode {
    case .apple, .auto: return try await apple(wav, snap)
    case .openai, .gemini:
      do {
        return snap.sttMode == .openai ? try await openAI(wav, snap) : try await gemini(wav, snap)
      } catch {
        // В автоматическом режиме при ошибке облака (нет денег, лимит, сеть) пробуем распознавание iPhone.
        if isCancel(error) || snap.s.stt != .auto { throw error }
        return try await apple(wav, snap)
      }
    }
  }

  private static func openAI(_ wav: Data, _ snap: Snap) async throws -> String {
    let key = snap.sttKey
    guard !key.isEmpty else { throw AppError("Для распознавания через OpenAI нужен ключ OpenAI") }
    let boundary = "linza-\(UUID().uuidString)"
    var body = Data()
    func field(_ name: String, _ value: String) {
      body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
    }
    body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\nContent-Type: audio/wav\r\n\r\n")
    body.append(wav)
    body.append("\r\n")
    let model = snap.s.sttOpenaiModel.trimmed
    field("model", model.isEmpty ? "gpt-4o-mini-transcribe" : model)
    if snap.s.sttLang != "auto" { field("language", snap.s.sttLang) }
    body.append("--\(boundary)--\r\n")
    let req = try Net.request(snap.sttBase + "/audio/transcriptions",
                              headers: ["Authorization": "Bearer " + key, "Content-Type": "multipart/form-data; boundary=\(boundary)"],
                              body: body, timeout: 60)
    let j = try await Net.json(req)
    return clean(j["text"] as? String ?? "")
  }

  private static func gemini(_ wav: Data, _ snap: Snap) async throws -> String {
    let key = snap.key(.gemini)
    guard !key.isEmpty else { throw AppError("Для распознавания через Gemini нужен ключ Gemini") }
    let hint = ["ru": "Речь, скорее всего, на русском.", "en": "The speech is most likely in English."][snap.s.sttLang] ?? ""
    let prompt = "Дословно расшифруй речь из аудио. \(hint) Верни только сказанный текст, без пояснений и кавычек. Если речи нет, верни пустой ответ."
    let inline: [String: Any] = ["mimeType": "audio/wav", "data": wav.base64EncodedString()]
    let parts: [[String: Any]] = [["text": prompt], ["inlineData": inline]]
    let contents: [[String: Any]] = [["role": "user", "parts": parts]]
    let m = geminiModelName(snap.s.sttGeminiModel.isEmpty ? "gemini-flash-lite-latest" : snap.s.sttGeminiModel)
    let req = try Net.request("\(snap.base(.gemini))/v1beta/models/\(m):generateContent",
                              headers: ["x-goog-api-key": key], json: ["contents": contents], timeout: 60)
    return clean(geminiText(try await Net.json(req)))
  }

  /// Распознавание iPhone по записанному файлу, на устройстве, если язык это поддерживает.
  private static func apple(_ wav: Data, _ snap: Snap) async throws -> String {
    try await SpeechAuth.ensure()
    guard let rec = SFSpeechRecognizer(locale: Locale(identifier: snap.localeId)) else {
      throw AppError("Распознавание речи iPhone не поддерживает этот язык")
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("utt-\(UUID().uuidString).wav")
    try wav.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let req = SFSpeechURLRecognitionRequest(url: url)
    req.shouldReportPartialResults = false
    req.addsPunctuation = true
    if rec.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
    let text: String = try await withCheckedThrowingContinuation { cont in
      let once = Once()
      _ = rec.recognitionTask(with: req) { result, error in
        if let result, result.isFinal {
          once.run { cont.resume(returning: result.bestTranscription.formattedString) }
        } else if let error {
          let code = (error as NSError).code
          // 1110 — речь не найдена, 203 — пустой результат.
          once.run {
            if code == 1110 || code == 203 { cont.resume(returning: "") } else { cont.resume(throwing: error) }
          }
        }
      }
    }
    withExtendedLifetime(rec) {}
    return clean(text)
  }
}

// MARK: - Облачные голоса (TTS)

enum TTS {
  /// Готовый звуковой файл (mp3 или wav) для фразы.
  static func fetch(_ mode: TTSMode, text: String, snap: Snap) async throws -> Data {
    switch mode {
    case .openai:
      var body: [String: Any] = ["model": snap.s.ttsOpenaiModel, "voice": snap.s.ttsOpenaiVoice, "input": text, "response_format": "mp3"]
      if snap.s.ttsOpenaiModel.contains("gpt-4o") {
        body["instructions"] = "Говори естественно, живо и дружелюбно, в спокойном темпе."
      }
      let req = try Net.request(snap.base(.openai) + "/audio/speech",
                                headers: ["Authorization": "Bearer " + snap.key(.openai)], json: body, timeout: 45)
      return try await Net.data(req)
    case .gemini:
      let voice: [String: Any] = ["prebuiltVoiceConfig": ["voiceName": snap.s.ttsGeminiVoice]]
      let gen: [String: Any] = ["responseModalities": ["AUDIO"], "speechConfig": ["voiceConfig": voice]]
      let parts: [[String: Any]] = [["text": text]]
      let contents: [[String: Any]] = [["role": "user", "parts": parts]]
      let m = geminiModelName(snap.s.ttsGeminiModel)
      let req = try Net.request("\(snap.base(.gemini))/v1beta/models/\(m):generateContent",
                                headers: ["x-goog-api-key": snap.key(.gemini)],
                                json: ["contents": contents, "generationConfig": gen], timeout: 45)
      let j = try await Net.json(req)
      let cands = j["candidates"] as? [[String: Any]]
      let content = cands?.first?["content"] as? [String: Any]
      let ps = content?["parts"] as? [[String: Any]] ?? []
      guard let inline = ps.compactMap({ $0["inlineData"] as? [String: Any] }).first,
            let b64 = inline["data"] as? String, let raw = Data(base64Encoded: b64) else {
        throw AppError("В ответе нет звука")
      }
      let mt = inline["mimeType"] as? String ?? ""
      if mt.matches("wav|mpeg|mp3|ogg") { return raw }
      var rate = 24000
      if let r = mt.range(of: "rate=([0-9]+)", options: .regularExpression) {
        rate = Int(mt[r].dropFirst(5)) ?? 24000
      }
      return Wav.header(sampleRate: rate, dataBytes: raw.count) + raw
    case .system:
      throw AppError("Системный голос не загружается из сети")
    }
  }
}

// MARK: - Подготовка текста к озвучке

enum SpeechText {
  /// Убирает разметку, ссылки и эмодзи — то, что плохо звучит.
  static func speakable(_ t: String) -> String {
    var s = t
    let rules: [(String, String)] = [
      ("```[\\s\\S]*?```", " "),
      ("`([^`]*)`", "$1"),
      ("!\\[[^\\]]*\\]\\([^)]*\\)", ""),
      ("\\[([^\\]]+)\\]\\([^)]*\\)", "$1"),
      ("https?://\\S+", ""),
      ("\\[\\d+(?:[,\\s]+\\d+)*\\]", ""),
      ("[*_#>~|]+", " "),
      ("(?m)^\\s*[-•·]\\s+", ""),
    ]
    for (p, r) in rules { s = s.replacingOccurrences(of: p, with: r, options: .regularExpression) }
    s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !($0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x2000)) }))
    s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    return s.trimmed
  }

  /// Позиция конца первой законченной фразы в буфере (в символах) или 0.
  static func splitAt(_ b: String) -> Int {
    let ns = b as NSString
    if let re = try? NSRegularExpression(pattern: "[.!?…]+[\"»”')\\]]*(?=\\s)|\\n+") {
      for m in re.matches(in: b, range: NSRange(location: 0, length: ns.length)) {
        let end = m.range.location + m.range.length
        if end >= 8 { return end }
      }
    }
    if ns.length > 240 {
      let head = ns.substring(to: 220) as NSString
      let comma = head.range(of: ", ", options: .backwards).location
      let space = head.range(of: " ", options: .backwards).location
      let cut = max(comma == NSNotFound ? -1 : comma, space == NSNotFound ? -1 : space)
      return cut > 40 ? cut + 1 : 220
    }
    return 0
  }
}
