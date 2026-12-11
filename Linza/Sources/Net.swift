import Foundation

// MARK: - Ошибки

struct AppError: LocalizedError {
  let text: String
  init(_ text: String) { self.text = text }
  var errorDescription: String? { text }
}

struct APIError: LocalizedError {
  let status: Int
  let message: String

  var prefix: String {
    switch status {
    case 401: return "Неверный API-ключ"
    case 403: return "Доступ запрещён (регион или права ключа)"
    case 404: return "Модель или адрес не найдены"
    case 429: return "Лимит запросов или закончились средства на счёте"
    case 500...: return "Сервис временно недоступен"
    default: return ""
    }
  }

  var errorDescription: String? { prefix.isEmpty ? message : "\(prefix). \(message)" }
}

func isCancel(_ e: Error) -> Bool {
  if e is CancellationError { return true }
  if let u = e as? URLError, u.code == .cancelled { return true }
  return false
}

private func isNetwork(_ e: Error) -> Bool {
  guard let u = e as? URLError else { return false }
  switch u.code {
  case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .timedOut, .networkConnectionLost,
       .dnsLookupFailed, .secureConnectionFailed, .internationalRoamingOff, .dataNotAllowed:
    return true
  default:
    return false
  }
}

/// Подробный текст ошибки для экрана.
func errText(_ e: Error) -> String {
  if isCancel(e) { return "Отменено" }
  if isNetwork(e) {
    return "Нет связи с сервером. Проверь интернет; если сервис недоступен в твоей стране — нужен VPN, OpenRouter или свой прокси."
  }
  return (e as? LocalizedError)?.errorDescription ?? e.localizedDescription
}

/// Короткая фраза для озвучки.
func shortErr(_ e: Error) -> String {
  if isNetwork(e) { return "Нет связи с сервером." }
  if let a = e as? APIError {
    switch a.status {
    case 401: return "Неверный ключ."
    case 403: return "Доступ запрещён."
    case 404: return "Модель не найдена."
    case 429: return "Превышен лимит или закончились средства."
    case 500...: return "Сервис временно недоступен."
    default: break
    }
  }
  return "Ошибка запроса."
}

// MARK: - HTTP

enum Net {
  static let session: URLSession = {
    let c = URLSessionConfiguration.default
    c.timeoutIntervalForRequest = 90
    c.timeoutIntervalForResource = 600
    c.waitsForConnectivity = false
    c.httpAdditionalHeaders = ["User-Agent": "Linza-iOS/1.0"]
    return URLSession(configuration: c)
  }()

  static func request(_ url: String, method: String = "POST", headers: [String: String] = [:],
                      json: [String: Any]? = nil, body: Data? = nil, timeout: TimeInterval = 90) throws -> URLRequest {
    guard let u = URL(string: url) else { throw AppError("Неверный адрес: \(url)") }
    var r = URLRequest(url: u, timeoutInterval: timeout)
    r.httpMethod = method
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    if let json {
      r.httpBody = try JSONSerialization.data(withJSONObject: json)
      r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    } else if let body {
      r.httpBody = body
    }
    return r
  }

  static func apiError(_ data: Data, status: Int) -> APIError {
    var msg = String(data: data, encoding: .utf8) ?? ""
    if let j = try? JSONSerialization.jsonObject(with: data) {
      let o: Any = (j as? [Any])?.first ?? j
      if let d = o as? [String: Any] {
        if let e = d["error"] as? [String: Any], let m = e["message"] as? String { msg = m }
        else if let e = d["error"] as? String { msg = e }
        else if let m = d["message"] as? String { msg = m }
        else if let m = d["detail"] as? String { msg = m }
      }
    }
    msg = String(msg.trimmed.prefix(400))
    if msg.isEmpty { msg = HTTPURLResponse.localizedString(forStatusCode: status) }
    return APIError(status: status, message: msg)
  }

  static func data(_ r: URLRequest) async throws -> Data {
    let (d, resp) = try await session.data(for: r)
    let st = (resp as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(st) else { throw apiError(d, status: st) }
    return d
  }

  static func json(_ r: URLRequest) async throws -> [String: Any] {
    let d = try await data(r)
    guard let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
      throw AppError("Неожиданный ответ сервера")
    }
    return j
  }

  /// Необязательные параметры: если сервер на них ругается (400), запрос повторяется без них.
  static let optionalKeys = ["tools", "plugins", "fallbacks", "output_config", "reasoning"]

  /// Открывает поток SSE. `onDegraded` вызывается, если пришлось отказаться от поиска в интернете.
  static func stream(_ url: String, headers: [String: String], body: [String: Any],
                     onDegraded: (() -> Void)? = nil) async throws -> URLSession.AsyncBytes {
    let (bytes, resp) = try await session.bytes(for: request(url, headers: headers, json: body))
    let st = (resp as? HTTPURLResponse)?.statusCode ?? 0
    if (200..<300).contains(st) { return bytes }
    let first = try await collect(bytes)
    guard st == 400, optionalKeys.contains(where: { body[$0] != nil }) else { throw apiError(first, status: st) }

    var b = body
    for k in optionalKeys { b.removeValue(forKey: k) }
    var h = headers
    h.removeValue(forKey: "anthropic-beta")
    let (bytes2, resp2) = try await session.bytes(for: request(url, headers: h, json: b))
    let st2 = (resp2 as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(st2) else {
      let d2 = try await collect(bytes2)
      throw apiError(d2, status: st2)
    }
    if body["tools"] != nil || body["plugins"] != nil { onDegraded?() }
    return bytes2
  }

  static func collect(_ bytes: URLSession.AsyncBytes) async throws -> Data {
    var d = Data()
    for try await b in bytes {
      d.append(b)
      if d.count > 64_000 { break }
    }
    return d
  }
}

/// Полезная нагрузка строки SSE `data: ...`.
func sseData(_ line: String) -> String? {
  guard line.hasPrefix("data:") else { return nil }
  return String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
}

func parseJSON(_ s: String) -> [String: Any]? {
  guard let d = s.data(using: .utf8) else { return nil }
  return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
}

extension Data {
  mutating func append(_ s: String) { append(contentsOf: Array(s.utf8)) }
}
