import Foundation
import Security

// MARK: - Провайдеры

enum Provider: String, CaseIterable, Codable, Identifiable {
  case openai, anthropic, gemini, openrouter, custom
  var id: String { rawValue }

  init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    self = Provider(rawValue: raw) ?? .openai
  }

  var label: String {
    switch self {
    case .openai: return "ChatGPT"
    case .anthropic: return "Claude"
    case .gemini: return "Gemini"
    case .openrouter: return "OpenRouter"
    case .custom: return "Свой сервер"
    }
  }

  var keyURL: String {
    switch self {
    case .openai: return "https://platform.openai.com/api-keys"
    case .anthropic: return "https://console.anthropic.com/settings/keys"
    case .gemini: return "https://aistudio.google.com/apikey"
    case .openrouter: return "https://openrouter.ai/keys"
    case .custom: return ""
    }
  }

  var placeholder: String {
    switch self {
    case .openai: return "sk-..."
    case .anthropic: return "sk-ant-..."
    case .gemini: return "AIza..."
    case .openrouter: return "sk-or-..."
    case .custom: return "необязательно"
    }
  }

  var note: String {
    switch self {
    case .openai: return "Ключ OpenAI заодно включает распознавание речи Whisper и голос OpenAI."
    case .anthropic: return "Opus 5.5 — самый умный. Haiku 5.5 — самый быстрый и дешёвый для голоса. Для Opus 5.5, Sonnet 5.5 и Fable включены запасные модели: если Claude откажется отвечать, запрос сам уйдёт на другую модель. Claude не распознаёт речь сам: для этого нужен ключ OpenAI или Gemini, иначе работает распознавание iPhone."
    case .gemini: return "Ключ Gemini заодно включает распознавание речи и голос Gemini. У Google AI Studio есть бесплатный лимит."
    case .openrouter: return "Один ключ на сотни моделей, включая ChatGPT, Claude и Gemini. Удобно, если прямой доступ к сервисам закрыт."
    case .custom: return "Любой OpenAI-совместимый сервер (Chat Completions): свой прокси, LM Studio, Ollama через туннель и т. п."
    }
  }

  var presets: [String] {
    switch self {
    case .openai: return ["gpt-5-mini", "gpt-5.1", "gpt-5", "gpt-5-nano", "gpt-4.1-mini", "gpt-4o-mini"]
    case .anthropic: return ["claude-opus-5-5", "claude-sonnet-5-5", "claude-haiku-5-5", "claude-fable-5-2"]
    case .gemini: return ["gemini-flash-latest", "gemini-flash-lite-latest", "gemini-2.5-flash", "gemini-2.5-pro"]
    case .openrouter: return ["openai/gpt-5-mini", "anthropic/claude-sonnet-5.5", "anthropic/claude-haiku-5.5", "google/gemini-2.5-flash"]
    case .custom: return []
    }
  }

  var defaultModel: String {
    switch self {
    case .openai: return "gpt-5-mini"
    case .anthropic: return "claude-opus-5-5"
    case .gemini: return "gemini-flash-latest"
    case .openrouter: return "openai/gpt-5-mini"
    case .custom: return ""
    }
  }

  var defaultBase: String {
    switch self {
    case .openai: return "https://api.openai.com/v1"
    case .anthropic: return "https://api.anthropic.com"
    case .gemini: return "https://generativelanguage.googleapis.com"
    case .openrouter: return "https://openrouter.ai/api/v1"
    case .custom: return ""
    }
  }
}

enum STTMode: String, CaseIterable, Codable, Identifiable {
  case auto, openai, gemini, apple
  var id: String { rawValue }

  init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    // В веб-версии встроенное распознавание называлось «browser».
    self = raw == "browser" ? .apple : (STTMode(rawValue: raw) ?? .auto)
  }

  var label: String {
    switch self {
    case .auto: return "Автоматически"
    case .openai: return "OpenAI Whisper (или совместимый)"
    case .gemini: return "Gemini"
    case .apple: return "iPhone (бесплатно)"
    }
  }
}

enum TTSMode: String, CaseIterable, Codable, Identifiable {
  case system, openai, gemini
  var id: String { rawValue }

  init(from decoder: Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    self = TTSMode(rawValue: raw) ?? .system
  }

  var label: String {
    switch self {
    case .system: return "Голос iPhone"
    case .openai: return "OpenAI"
    case .gemini: return "Gemini"
    }
  }
}

let openAIVoices = ["alloy", "ash", "ballad", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer", "verse", "marin", "cedar"]
let geminiVoices = ["Kore", "Puck", "Charon", "Zephyr", "Aoede", "Fenrir", "Leda", "Orus", "Callirrhoe", "Autonoe", "Enceladus", "Iapetus", "Despina", "Erinome", "Gacrux", "Sulafat"]

let defaultSystemPrompt = [
  "Ты — голосовой ассистент, встроенный в умные очки. Человек говорит с тобой голосом и слышит ответ через динамики очков; экрана он не видит.",
  "Отвечай коротко и по делу: обычно одно–три предложения. Подробно — только если об этом попросили.",
  "Пиши так, как говорят вслух: без markdown, заголовков, списков, таблиц, эмодзи, ссылок и кода. Числа, единицы измерения и сокращения записывай так, чтобы их было удобно произнести.",
  "Вопрос распознан из речи и может содержать ошибки распознавания — угадывай смысл, а если он неясен, коротко переспроси.",
  "Если к вопросу приложено фото, это то, что сейчас видит пользователь: снимок сделан камерой очков или телефона.",
  "Отвечай на том же языке, на котором задан вопрос.",
].joined(separator: "\n")

/// Языки переводчика: код, название в именительном и в винительном падеже («на английский»).
struct Lang: Identifiable {
  let code: String
  let name: String
  var id: String { code }
}

let translateLangs: [Lang] = [
  Lang(code: "en", name: "английский"), Lang(code: "de", name: "немецкий"), Lang(code: "fr", name: "французский"),
  Lang(code: "es", name: "испанский"), Lang(code: "it", name: "итальянский"), Lang(code: "pt", name: "португальский"),
  Lang(code: "tr", name: "турецкий"), Lang(code: "zh", name: "китайский"), Lang(code: "ja", name: "японский"),
  Lang(code: "ko", name: "корейский"), Lang(code: "ar", name: "арабский"), Lang(code: "hi", name: "хинди"),
  Lang(code: "uk", name: "украинский"), Lang(code: "pl", name: "польский"), Lang(code: "cs", name: "чешский"),
  Lang(code: "kk", name: "казахский"), Lang(code: "uz", name: "узбекский"), Lang(code: "ka", name: "грузинский"),
  Lang(code: "hy", name: "армянский"), Lang(code: "az", name: "азербайджанский"), Lang(code: "th", name: "тайский"),
  Lang(code: "vi", name: "вьетнамский"), Lang(code: "id", name: "индонезийский"), Lang(code: "nl", name: "нидерландский"),
  Lang(code: "sv", name: "шведский"), Lang(code: "fi", name: "финский"), Lang(code: "el", name: "греческий"),
  Lang(code: "he", name: "иврит"), Lang(code: "sr", name: "сербский"),
]

func langName(_ code: String) -> String { translateLangs.first { $0.code == code }?.name ?? code }

// MARK: - Настройки

struct AppSettings: Codable, Equatable {
  var provider: Provider = .openai
  var models: [String: String] = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0.rawValue, $0.defaultModel) })
  var bases: [String: String] = Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0.rawValue, $0.defaultBase) })

  var stt: STTMode = .auto
  var sttLang: String = "ru"
  var silenceMs: Double = 1200
  var sens: Int = 2
  var sttOpenaiModel: String = "gpt-4o-mini-transcribe"
  var sttBase: String = ""
  var sttGeminiModel: String = "gemini-flash-lite-latest"

  var tts: TTSMode = .system
  var ttsRate: Double = 1.05
  var ttsVoiceSystem: String = ""
  var ttsOpenaiModel: String = "gpt-4o-mini-tts"
  var ttsOpenaiVoice: String = "coral"
  var ttsGeminiModel: String = "gemini-2.5-flash-preview-tts"
  var ttsGeminiVoice: String = "Kore"

  var convo: Bool = true
  var search: Bool = true
  var geo: Bool = false
  var contextMin: Double = 15
  var sys: String = defaultSystemPrompt

  /// Микрофон работает постоянно: так Линза слышит касания и слово-активатор при заблокированном экране.
  var alwaysOnMic: Bool = true
  var wakeWord: Bool = false
  var wakePhrase: String = "линза"
  /// Само делать фото очками, если в вопросе есть «что я вижу», «посмотри» и т. п.
  var autoPhoto: Bool = true
  /// Двойное касание очков — фото и вопрос о нём.
  var doubleTapPhoto: Bool = true
  /// Новое фото в галерее (снятое кнопкой очков через Meta AI) само прикрепляется к вопросу.
  var galleryPhoto: Bool = true

  /// Решения и объяснения: false — коротко, true — коротко вслух и подробно на экране.
  var detailed: Bool = false
  /// Режим переводчика: русский ↔ translateTo.
  var translate: Bool = false
  var translateTo: String = "en"
  /// Заметки и напоминания голосом.
  var notes: Bool = true

  static let storageKey = "linza.settings.v1"

  /// Загружает сохранённые настройки поверх значений по умолчанию: новые поля не ломают старые сохранения.
  static func load() -> AppSettings {
    guard let data = UserDefaults.standard.data(forKey: storageKey) else { return AppSettings() }
    return (try? merged(with: data)) ?? AppSettings()
  }

  /// Накладывает JSON (в том числе экспорт из веб-версии Линзы) на настройки по умолчанию.
  static func merged(with data: Data, base: AppSettings = AppSettings()) throws -> AppSettings {
    guard let stored = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
      throw AppError("Это не настройки Линзы")
    }
    let defData = try JSONEncoder().encode(base)
    guard var dict = try JSONSerialization.jsonObject(with: defData) as? [String: Any] else {
      throw AppError("Не удалось прочитать настройки")
    }
    mergeJSON(&dict, stored)
    let out = try JSONSerialization.data(withJSONObject: dict)
    return try JSONDecoder().decode(AppSettings.self, from: out)
  }

  private static func mergeJSON(_ target: inout [String: Any], _ src: [String: Any]) {
    for (k, v) in src {
      guard let cur = target[k], !(v is NSNull) else { continue }
      if var curDict = cur as? [String: Any], let srcDict = v as? [String: Any] {
        for (dk, dv) in srcDict where dv is String { curDict[dk] = dv }
        target[k] = curDict
      } else if cur is String, v is String {
        target[k] = v
      } else if cur is NSNumber, v is NSNumber {
        target[k] = v
      }
    }
  }

  func save() {
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
  }
}

// MARK: - Ключи в Keychain

enum Keychain {
  private static let service = "app.linza.keys"

  static func get(_ account: String) -> String {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return "" }
    return String(data: d, encoding: .utf8) ?? ""
  }

  static func set(_ account: String, _ value: String) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(base as CFDictionary)
    guard !value.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    // Доступ после первой разблокировки: Линза работает и с заблокированным экраном.
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(add as CFDictionary, nil)
  }
}

/// Слоты ключей: по одному на провайдера плюс отдельный ключ для распознавания речи.
let keySlots: [String] = Provider.allCases.map(\.rawValue) + ["stt"]

@MainActor
final class SettingsStore: ObservableObject {
  static let shared = SettingsStore()

  @Published var s: AppSettings {
    didSet { if s != oldValue { s.save() } }
  }

  @Published var keys: [String: String] {
    didSet {
      for slot in keySlots where keys[slot] != oldValue[slot] {
        Keychain.set(slot, (keys[slot] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
      }
    }
  }

  private init() {
    s = AppSettings.load()
    var k: [String: String] = [:]
    for slot in keySlots { k[slot] = Keychain.get(slot) }
    keys = k
  }

  func snapshot() -> Snap { Snap(s: s, keys: keys) }

  func importJSON(_ text: String) throws {
    let data = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    let merged = try AppSettings.merged(with: data, base: s)
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
      if let ks = obj["keys"] as? [String: Any] {
        for (slot, v) in ks {
          if let v = v as? String, keySlots.contains(slot), !v.isEmpty { keys[slot] = v }
        }
      }
      if let sk = obj["sttKey"] as? String, !sk.isEmpty { keys["stt"] = sk }
    }
    s = merged
  }

  /// Экспорт в формате веб-версии, вместе с ключами.
  func exportJSON() -> String {
    guard let data = try? JSONEncoder().encode(s),
          var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "{}" }
    var ks: [String: String] = [:]
    for p in Provider.allCases { ks[p.rawValue] = keys[p.rawValue] ?? "" }
    dict["keys"] = ks
    dict["sttKey"] = keys["stt"] ?? ""
    guard let out = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else { return "{}" }
    return String(data: out, encoding: .utf8) ?? "{}"
  }

  func resetAll() {
    for slot in keySlots { keys[slot] = "" }
    s = AppSettings()
  }
}

// MARK: - Снимок настроек для одного запроса

struct Snap {
  let s: AppSettings
  let keys: [String: String]

  func key(_ p: Provider) -> String { (keys[p.rawValue] ?? "").trimmed }

  func model(_ p: Provider) -> String {
    let m = (s.models[p.rawValue] ?? "").trimmed
    return m.isEmpty ? p.defaultModel : m
  }

  func base(_ p: Provider) -> String {
    var b = (s.bases[p.rawValue] ?? "").trimmed
    if b.isEmpty { b = p.defaultBase }
    while b.hasSuffix("/") { b.removeLast() }
    return b
  }

  var provider: Provider { s.provider }

  func hasKey(_ p: Provider? = nil) -> Bool {
    let p = p ?? s.provider
    if p == .custom { return !base(.custom).isEmpty && !model(.custom).isEmpty }
    return !key(p).isEmpty
  }

  var sttKey: String {
    let k = (keys["stt"] ?? "").trimmed
    return k.isEmpty ? key(.openai) : k
  }

  var sttBase: String {
    var b = s.sttBase.trimmed
    if b.isEmpty { b = base(.openai) }
    while b.hasSuffix("/") { b.removeLast() }
    return b
  }

  var sttMode: STTMode {
    if s.stt != .auto { return s.stt }
    if !sttKey.isEmpty { return .openai }
    if !key(.gemini).isEmpty { return .gemini }
    return .apple
  }

  var ttsMode: TTSMode {
    switch s.tts {
    case .openai where !key(.openai).isEmpty: return .openai
    case .gemini where !key(.gemini).isEmpty: return .gemini
    default: return .system
    }
  }

  /// Тег языка для распознавания iPhone.
  var localeId: String {
    switch s.sttLang {
    case "en": return "en-US"
    case "ru": return "ru-RU"
    default: return Locale.preferredLanguages.first ?? "ru-RU"
    }
  }
}

extension String {
  var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

  func matches(_ pattern: String) -> Bool {
    range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
  }
}
