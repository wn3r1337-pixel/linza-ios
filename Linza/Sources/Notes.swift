import Foundation
import UserNotifications

struct Note: Codable, Identifiable, Equatable {
  var id = UUID().uuidString
  var t = Date()
  var text: String
}

struct Reminder: Codable, Identifiable, Equatable {
  var id = UUID().uuidString
  var at: Date
  var text: String
  /// Уже прозвучало в очках.
  var spoken = false
}

/// Действие, которое модель попросила сделать служебной строкой [[...]] в ответе.
enum NoteAction {
  case note(String)
  case remind(Date, String)
  case forget(Int)
  case cancel(Int)
}

/// Заметки и напоминания: хранятся на iPhone, напоминания приходят уведомлением и звучат в очках.
@MainActor
final class NotesStore: ObservableObject {
  static let shared = NotesStore()

  @Published private(set) var notes: [Note] = []
  @Published private(set) var reminders: [Reminder] = []

  private struct Saved: Codable {
    var notes: [Note]
    var reminders: [Reminder]
  }

  private static var url: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("notes.json")
  }

  private init() {
    if let d = try? Data(contentsOf: Self.url), let s = try? JSONDecoder().decode(Saved.self, from: d) {
      notes = s.notes
      reminders = s.reminders
    }
    prune()
    UNUserNotificationCenter.current().delegate = NotifDelegate.shared
  }

  private func save() {
    try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let d = try? JSONEncoder().encode(Saved(notes: notes, reminders: reminders)) {
      try? d.write(to: Self.url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
  }

  /// Убирает напоминания, которые давно прошли.
  func prune() {
    let old = Date().addingTimeInterval(-6 * 3600)
    let n = reminders.count
    reminders.removeAll { $0.at < old }
    if reminders.count != n { save() }
  }

  var upcoming: [Reminder] { reminders.filter { $0.at > Date() }.sorted { $0.at < $1.at } }

  func addNote(_ text: String) {
    let t = text.trimmed
    guard !t.isEmpty else { return }
    notes.append(Note(text: t))
    save()
  }

  func removeNote(_ id: String) {
    notes.removeAll { $0.id == id }
    save()
  }

  func clearNotes() {
    notes = []
    save()
  }

  /// Возвращает текст ошибки, если уведомления запрещены.
  @discardableResult
  func addReminder(at: Date, text: String) async -> String? {
    let r = Reminder(at: at, text: text.trimmed)
    reminders.append(r)
    reminders.sort { $0.at < $1.at }
    save()
    return await schedule(r)
  }

  func removeReminder(_ id: String) {
    reminders.removeAll { $0.id == id }
    UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    save()
  }

  func markSpoken(_ id: String) {
    guard let i = reminders.firstIndex(where: { $0.id == id }) else { return }
    reminders[i].spoken = true
    save()
  }

  /// Напоминания, время которых пришло и которые ещё не прозвучали.
  func due() -> [Reminder] {
    let now = Date()
    return reminders.filter { !$0.spoken && $0.at <= now && $0.at > now.addingTimeInterval(-600) }
  }

  private func schedule(_ r: Reminder) async -> String? {
    let c = UNUserNotificationCenter.current()
    let ok = (try? await c.requestAuthorization(options: [.alert, .sound])) ?? false
    let content = UNMutableNotificationContent()
    content.title = "Линза: напоминание"
    content.body = r.text
    content.sound = .default
    let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: r.at)
    let req = UNNotificationRequest(identifier: r.id, content: content,
                                    trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false))
    try? await c.add(req)
    return ok ? nil : "Уведомления выключены: напоминание прозвучит в очках, только пока Линза запущена. Разреши уведомления: Настройки iPhone → Линза."
  }

  // MARK: Связь с моделью

  /// Инструкция и текущие заметки для системной подсказки.
  func promptBlock() -> String {
    var s = """
    Заметки и напоминания. Ты умеешь сохранять заметки и ставить напоминания. Для этого в самом конце ответа, отдельной строкой, добавь служебную команду — её не озвучат и не покажут:
    [[NOTE: текст]] — если просят запомнить или записать что-то;
    [[REMIND: ГГГГ-ММ-ДДTЧЧ:ММ | текст]] — если просят напомнить; время местное, вычисли его из текущей даты (например, «через 20 минут», «завтра в 9»);
    [[FORGET: номер]] — удалить заметку; [[CANCEL: номер]] — отменить напоминание.
    В самом ответе коротко подтверди: «Записала», «Напомню в 18:30». Если спрашивают про заметки или напоминания — отвечай по списку ниже. Без явной просьбы команды не добавляй.
    """
    let f = DateFormatter()
    f.locale = Locale(identifier: "ru_RU")
    f.dateFormat = "d MMMM, HH:mm"
    if notes.isEmpty {
      s += "\nЗаметок пока нет."
    } else {
      s += "\nЗаметки:"
      for (i, n) in notes.enumerated() { s += "\n\(i + 1). \(n.text) (\(f.string(from: n.t)))" }
    }
    let up = upcoming
    if up.isEmpty {
      s += "\nНапоминаний нет."
    } else {
      s += "\nНапоминания:"
      for (i, r) in up.enumerated() { s += "\n\(i + 1). \(f.string(from: r.at)) — \(r.text)" }
    }
    return s
  }

  /// Выполняет команды из ответа. Возвращает короткие сообщения для всплывашки.
  func apply(_ actions: [NoteAction]) async -> [String] {
    var out: [String] = []
    let noteIds = notes.map(\.id)
    let remIds = upcoming.map(\.id)
    let f = DateFormatter()
    f.locale = Locale(identifier: "ru_RU")
    f.dateFormat = "d MMMM, HH:mm"
    for a in actions {
      switch a {
      case .note(let t):
        addNote(t)
        out.append("Заметка сохранена")
      case .remind(let d, let t):
        if let err = await addReminder(at: d, text: t) { out.append(err) } else { out.append("Напоминание на \(f.string(from: d))") }
      case .forget(let i):
        if noteIds.indices.contains(i - 1) { removeNote(noteIds[i - 1]); out.append("Заметка удалена") }
      case .cancel(let i):
        if remIds.indices.contains(i - 1) { removeReminder(remIds[i - 1]); out.append("Напоминание отменено") }
      }
    }
    return out
  }

  private static let tagRe = try! NSRegularExpression(pattern: #"\[\[\s*(NOTE|REMIND|FORGET|CANCEL)\s*:\s*([\s\S]*?)\s*\]\]"#, options: [.caseInsensitive])

  /// Достаёт служебные команды из ответа и возвращает текст без них.
  static func extract(_ text: String) -> (String, [NoteAction]) {
    let ns = text as NSString
    var actions: [NoteAction] = []
    for m in tagRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      let kind = ns.substring(with: m.range(at: 1)).uppercased()
      let arg = ns.substring(with: m.range(at: 2)).trimmed
      switch kind {
      case "NOTE":
        if !arg.isEmpty { actions.append(.note(arg)) }
      case "REMIND":
        let parts = arg.split(separator: "|", maxSplits: 1).map { String($0).trimmed }
        if parts.count == 2, let d = parseDate(parts[0]) { actions.append(.remind(d, parts[1])) }
      case "FORGET":
        if let n = Int(arg.filter(\.isNumber)) { actions.append(.forget(n)) }
      case "CANCEL":
        if let n = Int(arg.filter(\.isNumber)) { actions.append(.cancel(n)) }
      default:
        break
      }
    }
    return (stripTags(text), actions)
  }

  /// Убирает служебные строки, в том числе недописанную в конце потока.
  static func stripTags(_ text: String) -> String {
    text.replacingOccurrences(of: #"\[\[[\s\S]*?(\]\]|$)"#, with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func parseDate(_ s: String) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .current
    for fmt in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss"] {
      f.dateFormat = fmt
      if let d = f.date(from: s) { return d }
    }
    return nil
  }
}

/// Показывает напоминания и когда Линза открыта.
final class NotifDelegate: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NotifDelegate()

  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                              withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    completionHandler([.banner, .list, .sound])
  }
}
