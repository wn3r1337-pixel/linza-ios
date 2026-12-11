import Foundation

struct Msg: Identifiable {
  let id = UUID()
  var role: String   // "user" | "assistant"
  var text: String
  var image: Data?   // JPEG
}

struct GeoInfo {
  var lat: Double
  var lon: Double
  var city: String?
  var region: String?
  var country: String?
}

struct ChatRequest {
  var system: String
  var msgs: [Msg]
  var search: Bool
  var geo: GeoInfo?
}

private func dataURL(_ jpeg: Data) -> String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }

/// Текст из ответа Gemini без «мыслей».
func geminiText(_ j: [String: Any]) -> String {
  guard let cands = j["candidates"] as? [[String: Any]],
        let content = cands.first?["content"] as? [String: Any],
        let parts = content["parts"] as? [[String: Any]] else { return "" }
  return parts.compactMap { p -> String? in
    if (p["thought"] as? Bool) == true { return nil }
    return p["text"] as? String
  }.joined()
}

func geminiModelName(_ m: String) -> String {
  var s = m.trimmed
  if s.hasPrefix("models/") { s.removeFirst(7) }
  return s
}

enum Chat {
  /// Потоковый ответ выбранной модели: кусочки текста по мере генерации.
  static func stream(_ snap: Snap, _ req: ChatRequest,
                     onNotice: @escaping @Sendable (String) -> Void = { _ in }) -> AsyncThrowingStream<String, Error> {
    AsyncThrowingStream { cont in
      let task = Task {
        do {
          let yield: (String) -> Void = { _ = cont.yield($0) }
          let degraded: () -> Void = { onNotice("Поиск в интернете недоступен для этой модели — отвечаю без него") }
          switch snap.provider {
          case .openai: try await openAI(snap, req, yield, degraded)
          case .anthropic: try await anthropic(snap, req, yield, degraded)
          case .gemini: try await gemini(snap, req, yield, degraded)
          case .openrouter, .custom: try await compat(snap, req, snap.provider, yield, degraded)
          }
          cont.finish()
        } catch {
          cont.finish(throwing: error)
        }
      }
      cont.onTermination = { _ in task.cancel() }
    }
  }

  // MARK: OpenAI Responses API

  private static func openAI(_ snap: Snap, _ req: ChatRequest, _ yield: (String) -> Void, _ degraded: @escaping () -> Void) async throws {
    let m = snap.model(.openai)
    let input: [[String: Any]] = req.msgs.map { x -> [String: Any] in
      if x.role == "user", let img = x.image {
        let parts: [[String: Any]] = [
          ["type": "input_text", "text": x.text],
          ["type": "input_image", "image_url": dataURL(img)],
        ]
        return ["role": "user", "content": parts]
      }
      return ["role": x.role, "content": x.text]
    }
    var body: [String: Any] = ["model": m, "instructions": req.system, "input": input, "stream": true, "store": false]
    if m.matches("^(o[0-9]|gpt-5)") && !m.contains("chat") { body["reasoning"] = ["effort": "low"] }
    if req.search {
      var tool: [String: Any] = ["type": "web_search"]
      if let g = req.geo {
        var loc: [String: Any] = ["type": "approximate", "timezone": TimeZone.current.identifier]
        if let c = g.city { loc["city"] = c }
        if let c = g.country { loc["country"] = c }
        tool["user_location"] = loc
      }
      body["tools"] = [tool]
    }
    let bytes = try await Net.stream(snap.base(.openai) + "/responses",
                                     headers: ["Authorization": "Bearer " + snap.key(.openai)],
                                     body: body, onDegraded: degraded)
    for try await line in bytes.lines {
      guard let d = sseData(line) else { continue }
      if d == "[DONE]" { break }
      guard let j = parseJSON(d) else { continue }
      switch (j["type"] as? String) ?? "" {
      case "response.output_text.delta":
        yield(j["delta"] as? String ?? "")
      case "error":
        let e = j["error"] as? [String: Any]
        throw AppError((e?["message"] as? String) ?? (j["message"] as? String) ?? "Ошибка потока")
      case "response.failed":
        let r = j["response"] as? [String: Any]
        let e = r?["error"] as? [String: Any]
        throw AppError((e?["message"] as? String) ?? "Ответ не получен")
      default:
        break
      }
    }
  }

  // MARK: Anthropic Messages API

  static let claudeModern = "^claude-(opus|sonnet|haiku|fable|mythos)-(5|4-[6-9])"
  static let claudeFallback = "^claude-(fable-5-[12]|opus-5-5|opus-5|sonnet-5-5)$"

  private static func anthropic(_ snap: Snap, _ req: ChatRequest, _ yield: (String) -> Void, _ degraded: @escaping () -> Void) async throws {
    let m = snap.model(.anthropic)
    let messages: [[String: Any]] = req.msgs.map { x -> [String: Any] in
      if x.role == "user", let img = x.image {
        let source: [String: Any] = ["type": "base64", "media_type": "image/jpeg", "data": img.base64EncodedString()]
        let parts: [[String: Any]] = [
          ["type": "image", "source": source],
          ["type": "text", "text": x.text],
        ]
        return ["role": "user", "content": parts]
      }
      return ["role": x.role, "content": x.text]
    }
    var headers = ["x-api-key": snap.key(.anthropic), "anthropic-version": "2026-10-21"]
    var body: [String: Any] = ["model": m, "max_tokens": 16000, "stream": true, "system": req.system, "messages": messages]
    let modern = m.matches(claudeModern)
    // Голосу важна скорость: у Opus 5.5 по умолчанию effort «medium», ставим «low» явно.
    if modern { body["output_config"] = ["effort": "low"] }
    if req.search {
      var loc: [String: Any] = ["type": "approximate", "timezone": TimeZone.current.identifier]
      if let g = req.geo {
        if let c = g.city { loc["city"] = c }
        if let r = g.region { loc["region"] = r }
        if let c = g.country { loc["country"] = c }
      }
      let tool: [String: Any] = [
        "type": modern ? "web_search_20260318" : "web_search_20250305",
        "name": "web_search",
        "max_uses": 3,
        "user_location": loc,
      ]
      body["tools"] = [tool]
    }
    // Если модель откажется отвечать, сервер сам повторит запрос на запасной модели.
    if m.matches(claudeFallback) {
      body["fallbacks"] = "default"
      headers["anthropic-beta"] = "server-side-fallback-2026-07-01"
    }
    let bytes = try await Net.stream(snap.base(.anthropic) + "/v1/messages", headers: headers, body: body, onDegraded: degraded)
    var got = false
    for try await line in bytes.lines {
      guard let d = sseData(line), let j = parseJSON(d) else { continue }
      switch (j["type"] as? String) ?? "" {
      case "content_block_delta":
        if let delta = j["delta"] as? [String: Any], (delta["type"] as? String) == "text_delta", let t = delta["text"] as? String {
          got = true
          yield(t)
        }
      case "message_delta":
        if let delta = j["delta"] as? [String: Any], (delta["stop_reason"] as? String) == "refusal", !got {
          throw AppError("Модель отказалась отвечать на этот запрос")
        }
      case "error":
        let e = j["error"] as? [String: Any]
        throw AppError((e?["message"] as? String) ?? "Ошибка потока")
      default:
        break
      }
    }
  }

  // MARK: Gemini

  private static func gemini(_ snap: Snap, _ req: ChatRequest, _ yield: (String) -> Void, _ degraded: @escaping () -> Void) async throws {
    let m = geminiModelName(snap.model(.gemini))
    let contents: [[String: Any]] = req.msgs.map { x -> [String: Any] in
      var parts: [[String: Any]] = []
      if x.role == "user", let img = x.image {
        let inline: [String: Any] = ["mimeType": "image/jpeg", "data": img.base64EncodedString()]
        parts.append(["inlineData": inline])
      }
      parts.append(["text": x.text])
      return ["role": x.role == "user" ? "user" : "model", "parts": parts]
    }
    var system = req.system
    if let g = req.geo, let c = g.city { system += " Пользователь сейчас в городе \(c)." }
    let sysParts: [[String: Any]] = [["text": system]]
    var body: [String: Any] = ["systemInstruction": ["parts": sysParts], "contents": contents]
    if req.search {
      let tool: [String: Any] = ["google_search": [String: Any]()]
      body["tools"] = [tool]
    }
    let url = "\(snap.base(.gemini))/v1beta/models/\(m.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? m):streamGenerateContent?alt=sse"
    let bytes = try await Net.stream(url, headers: ["x-goog-api-key": snap.key(.gemini)], body: body, onDegraded: degraded)
    var got = false
    for try await line in bytes.lines {
      guard let d = sseData(line), let j = parseJSON(d) else { continue }
      if let e = j["error"] as? [String: Any] { throw AppError((e["message"] as? String) ?? "Ошибка потока") }
      let t = geminiText(j)
      if !t.isEmpty { got = true; yield(t) }
      let cands = j["candidates"] as? [[String: Any]]
      let fr = cands?.first?["finishReason"] as? String ?? ""
      let blocked = (j["promptFeedback"] as? [String: Any])?["blockReason"] != nil
      if !got && (blocked || fr.matches("SAFETY|PROHIBITED|BLOCKLIST")) {
        throw AppError("Ответ заблокирован фильтром безопасности")
      }
    }
  }

  // MARK: OpenAI-совместимые (OpenRouter, свой сервер)

  private static func compat(_ snap: Snap, _ req: ChatRequest, _ p: Provider, _ yield: (String) -> Void, _ degraded: @escaping () -> Void) async throws {
    let base = snap.base(p)
    guard !base.isEmpty else { throw AppError("Укажи адрес API в настройках") }
    var messages: [[String: Any]] = [["role": "system", "content": req.system]]
    for x in req.msgs {
      if x.role == "user", let img = x.image {
        let parts: [[String: Any]] = [
          ["type": "text", "text": x.text],
          ["type": "image_url", "image_url": ["url": dataURL(img)]],
        ]
        messages.append(["role": "user", "content": parts])
      } else {
        messages.append(["role": x.role, "content": x.text])
      }
    }
    var body: [String: Any] = ["model": snap.model(p), "messages": messages, "stream": true]
    if p == .openrouter && req.search {
      let plugin: [String: Any] = ["id": "web", "max_results": 3]
      body["plugins"] = [plugin]
    }
    var headers: [String: String] = [:]
    if !snap.key(p).isEmpty { headers["Authorization"] = "Bearer " + snap.key(p) }
    if p == .openrouter { headers["X-Title"] = "Linza glasses client" }
    let bytes = try await Net.stream(base + "/chat/completions", headers: headers, body: body, onDegraded: degraded)
    for try await line in bytes.lines {
      guard let d = sseData(line) else { continue }
      if d == "[DONE]" { break }
      guard let j = parseJSON(d) else { continue }
      if let e = j["error"] as? [String: Any] { throw AppError((e["message"] as? String) ?? "Ошибка потока") }
      if let choices = j["choices"] as? [[String: Any]],
         let delta = choices.first?["delta"] as? [String: Any],
         let t = delta["content"] as? String, !t.isEmpty {
        yield(t)
      }
    }
  }

  // MARK: Список моделей

  static func listModels(_ snap: Snap, _ p: Provider) async throws -> [String] {
    let key = snap.key(p), base = snap.base(p)
    if key.isEmpty && p != .openrouter && p != .custom { throw AppError("Сначала вставь ключ") }
    var ids: [String] = []
    switch p {
    case .anthropic:
      let j = try await Net.json(Net.request(base + "/v1/models?limit=100", method: "GET",
                                             headers: ["x-api-key": key, "anthropic-version": "2026-10-21"]))
      ids = (j["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    case .gemini:
      let j = try await Net.json(Net.request(base + "/v1beta/models?pageSize=1000", method: "GET", headers: ["x-goog-api-key": key]))
      ids = (j["models"] as? [[String: Any]] ?? []).compactMap { m -> String? in
        guard let name = m["name"] as? String,
              (m["supportedGenerationMethods"] as? [String] ?? []).contains("generateContent"),
              name.contains("gemini"),
              !name.matches("tts|image|embedding|audio|live|robotics|computer") else { return nil }
        return geminiModelName(name)
      }
    default:
      let h = key.isEmpty ? [:] : ["Authorization": "Bearer " + key]
      let j = try await Net.json(Net.request(base + "/models", method: "GET", headers: h))
      ids = (j["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
      if p == .openai {
        ids = ids.filter {
          $0.matches("^(gpt|o[0-9]|chatgpt)") &&
            !$0.matches("audio|realtime|tts|transcribe|image|search|embedding|instruct|codex|moderation|dall|whisper|computer|diarize")
        }
      }
    }
    ids = Array(Set(ids)).sorted()
    if ids.isEmpty { throw AppError("Список пуст") }
    return ids
  }
}
