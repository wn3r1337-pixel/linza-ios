import AVFoundation
import SwiftUI

struct SettingsView: View {
  @EnvironmentObject var store: SettingsStore
  @EnvironmentObject var a: Assistant
  @EnvironmentObject var glasses: Glasses
  @Environment(\.dismiss) private var dismiss

  @State private var showKey = false
  @State private var models: [String] = []
  @State private var loadingModels = false
  @State private var testResult = ""
  @State private var testOK = false
  @State private var testing = false
  @State private var importText = ""
  @State private var confirmReset = false
  @State private var testPhoto: UIImage?
  @State private var photoBusy = false

  private var p: Provider { store.s.provider }

  var body: some View {
    NavigationStack {
      Form {
        modelSection
        pocketSection
        sttSection
        ttsSection
        behaviorSection
        modesSection
        glassesSection
        promptSection
        transferSection
        aboutSection
      }
      .navigationTitle("Настройки")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
      }
      .onChange(of: store.s.provider) { _, _ in
        models = []
        testResult = ""
      }
      .alert("Камера очков", isPresented: Binding(get: { glasses.message != nil }, set: { if !$0 { glasses.message = nil } })) {
        Button("OK") { glasses.message = nil }
      } message: {
        Text(glasses.message ?? "")
      }
    }
  }

  // MARK: Привязки

  private func key(_ slot: String) -> Binding<String> {
    Binding(get: { store.keys[slot] ?? "" }, set: { store.keys[slot] = $0 })
  }

  private var modelBinding: Binding<String> {
    Binding(get: { store.s.models[p.rawValue] ?? "" }, set: { store.s.models[p.rawValue] = $0 })
  }

  private var baseBinding: Binding<String> {
    Binding(get: { store.s.bases[p.rawValue] ?? "" }, set: { store.s.bases[p.rawValue] = $0 })
  }

  // MARK: Модель

  private var modelSection: some View {
    Section {
      Picker("Сервис", selection: $store.s.provider) {
        ForEach(Provider.allCases) { Text($0.label).tag($0) }
      }
      HStack {
        Group {
          if showKey {
            TextField(p.placeholder, text: key(p.rawValue))
          } else {
            SecureField(p.placeholder, text: key(p.rawValue))
          }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .font(.system(.body, design: .monospaced))
        Button { showKey.toggle() } label: { Image(systemName: showKey ? "eye.slash" : "eye") }
          .buttonStyle(.borderless)
        Button {
          if let s = UIPasteboard.general.string { store.keys[p.rawValue] = s.trimmed }
        } label: { Image(systemName: "doc.on.clipboard") }
          .buttonStyle(.borderless)
      }
      if !p.keyURL.isEmpty, let u = URL(string: p.keyURL) {
        Link("Получить ключ \(p.label)", destination: u)
      }
      HStack {
        TextField("Модель", text: modelBinding)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
        Menu {
          ForEach(p.presets + models.filter { !p.presets.contains($0) }, id: \.self) { m in
            Button(m) { store.s.models[p.rawValue] = m }
          }
          Divider()
          Button(loadingModels ? "Загружаю…" : "Загрузить список с сервера") { Task { await loadModels() } }
        } label: {
          Image(systemName: "list.bullet")
        }
      }
      if p == .custom || p == .openrouter {
        TextField("Адрес API", text: baseBinding)
          .keyboardType(.URL)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
      }
      Button {
        Task { await test() }
      } label: {
        HStack {
          Text("Проверить соединение")
          Spacer()
          if testing { ProgressView() }
        }
      }
      .disabled(testing)
      if !testResult.isEmpty {
        Text(testResult).font(.footnote).foregroundStyle(testOK ? Theme.accent : Theme.error)
      }
    } header: {
      Text("Модель")
    } footer: {
      Text(p.note)
    }
  }

  // MARK: Работа в кармане

  private var pocketSection: some View {
    Section {
      Toggle("Микрофон всегда включён", isOn: $store.s.alwaysOnMic)
      Toggle("Слово-активатор", isOn: $store.s.wakeWord)
        .disabled(!store.s.alwaysOnMic)
      if store.s.wakeWord {
        TextField("Слово", text: $store.s.wakePhrase)
          .textInputAutocapitalization(.never)
      }
      Toggle("Двойное касание — фото и вопрос", isOn: $store.s.doubleTapPhoto)
      Toggle("Брать новое фото из галереи", isOn: $store.s.galleryPhoto)
    } header: {
      Text("Работа в кармане")
    } footer: {
      Text("Микрофон включается, пока экран открыт, и дальше работает с заблокированным телефоном: iOS не даёт приложениям включать микрофон в фоне. Пока Линза запущена, очки работают как гарнитура (звук чуть проще), а музыка из других приложений на паузе. Слово-активатор распознаётся прямо на iPhone, без интернета: скажи его и сразу вопрос, например «Линза, какая завтра погода». Касание сенсора очков работает как и раньше; последнее полученное касание видно под линзой. Новое фото из галереи: сними кнопкой на очках — Meta AI сохранит снимок в галерею (включи там автоимпорт), а Линза сама его прикрепит и начнёт слушать вопрос.")
    }
  }

  // MARK: Распознавание

  private var sttSection: some View {
    Section {
      Picker("Распознавание", selection: $store.s.stt) {
        ForEach(STTMode.allCases) { Text($0.label).tag($0) }
      }
      Picker("Язык", selection: $store.s.sttLang) {
        Text("Русский").tag("ru")
        Text("English").tag("en")
        Text("Определять сам").tag("auto")
      }
      VStack(alignment: .leading) {
        Text("Пауза до отправки: \(String(format: "%.1f", store.s.silenceMs / 1000)) с")
        Slider(value: $store.s.silenceMs, in: 600...3000, step: 100)
      }
      Picker("Чувствительность", selection: $store.s.sens) {
        Text("Низкая (шумно)").tag(1)
        Text("Средняя").tag(2)
        Text("Высокая (тихо)").tag(3)
      }
      DisclosureGroup("Модели и свой сервер") {
        LabeledField("Модель OpenAI", text: $store.s.sttOpenaiModel)
        LabeledField("Адрес (например, Groq)", text: $store.s.sttBase, placeholder: "https://api.groq.com/openai/v1")
        SecureField("Ключ для этого адреса", text: key("stt"))
          .textInputAutocapitalization(.never)
        LabeledField("Модель Gemini", text: $store.s.sttGeminiModel)
      }
    } header: {
      Text("Распознавание речи")
    } footer: {
      Text("Сейчас работает: \(store.snapshot().sttMode.label). «Автоматически» выбирает OpenAI, если есть ключ OpenAI, иначе Gemini, иначе распознавание iPhone. Для Groq Whisper укажи адрес https://api.groq.com/openai/v1, ключ Groq и модель whisper-large-v3-turbo.")
    }
  }

  // MARK: Голос

  private var ttsSection: some View {
    Section {
      Picker("Голос", selection: $store.s.tts) {
        ForEach(TTSMode.allCases) { Text($0.label).tag($0) }
      }
      switch store.s.tts {
      case .system:
        Picker("Голос iPhone", selection: $store.s.ttsVoiceSystem) {
          Text("Лучший доступный").tag("")
          ForEach(SystemVoice.voices(), id: \.identifier) { v in
            Text("\(v.name) — \(v.language)\(v.quality == .premium ? " ★★" : v.quality == .enhanced ? " ★" : "")").tag(v.identifier)
          }
        }
        VStack(alignment: .leading) {
          Text("Скорость: \(String(format: "%.2f", store.s.ttsRate))")
          Slider(value: $store.s.ttsRate, in: 0.6...1.8, step: 0.05)
        }
      case .openai:
        Picker("Голос OpenAI", selection: $store.s.ttsOpenaiVoice) {
          ForEach(openAIVoices, id: \.self) { Text($0).tag($0) }
        }
        LabeledField("Модель", text: $store.s.ttsOpenaiModel)
      case .gemini:
        Picker("Голос Gemini", selection: $store.s.ttsGeminiVoice) {
          ForEach(geminiVoices, id: \.self) { Text($0).tag($0) }
        }
        LabeledField("Модель", text: $store.s.ttsGeminiModel)
      }
    } header: {
      Text("Голос ответа")
    } footer: {
      Text("Голос iPhone бесплатный и работает сразу. Самый естественный русский — «Милена (улучшенный)»: скачай его в Настройки iPhone → Универсальный доступ → Устный контент → Голоса → Русский. Голоса OpenAI и Gemini звучат живее, но стоят денег и нужен ключ этого сервиса.")
    }
  }

  // MARK: Поведение

  private var behaviorSection: some View {
    Section {
      Toggle("Режим разговора", isOn: $store.s.convo)
      Toggle("Поиск в интернете", isOn: $store.s.search)
      Toggle("Учитывать местоположение", isOn: $store.s.geo)
      Toggle("Само делать фото очками", isOn: $store.s.autoPhoto)
      Stepper(value: $store.s.contextMin, in: 0...120, step: 5) {
        Text(store.s.contextMin == 0 ? "Помнить разговор всегда" : "Забывать разговор через \(Int(store.s.contextMin)) мин")
      }
    } header: {
      Text("Поведение")
    } footer: {
      Text("Режим разговора: после ответа Линза сама слушает следующий вопрос. Фото очками делается само, если спросить «что я вижу», «что это за…», «прочитай» и т. п. (нужна подключённая камера очков).")
    }
  }

  // MARK: Режимы

  private var modesSection: some View {
    Section {
      Picker("Решения", selection: $store.s.detailed) {
        Text("Коротко").tag(false)
        Text("Подробно").tag(true)
      }
      Toggle("Переводчик", isOn: $store.s.translate)
      Picker("Язык перевода", selection: $store.s.translateTo) {
        ForEach(translateLangs) { l in Text(l.name.capitalized).tag(l.code) }
      }
      Toggle("Заметки и напоминания", isOn: $store.s.notes)
      NavigationLink {
        NotesView()
      } label: {
        LabeledContent("Мои заметки", value: "\(NotesStore.shared.notes.count) · напоминаний \(NotesStore.shared.upcoming.count)")
      }
    } header: {
      Text("Режимы")
    } footer: {
      Text("Подробно: вслух звучит короткий ответ, а пошаговое решение с формулами появляется на экране. Переводчик: русская речь переводится на выбранный язык, любая другая — на русский. Заметки: скажи «запомни, что…» или «напомни через 20 минут…» — напоминание придёт уведомлением и прозвучит в очках. Конспект лекции или встречи — кнопка «Конспект» на главном экране.")
    }
  }

  // MARK: Камера очков

  private var glassesSection: some View {
    Section {
      LabeledContent("Статус", value: glasses.statusText)
      if glasses.available {
        LabeledContent("Очков найдено", value: "\(glasses.deviceCount)")
        LabeledContent("Готовы к съёмке", value: glasses.deviceReady ? "да" : "нет — наденьте очки")
        if glasses.registered {
          Button("Разрешить доступ к камере") { Task { _ = await glasses.requestCameraPermission() } }
          Button("Диагностика очков") { Task { glasses.message = await glasses.diagnostics() } }
          Button {
            Task { await shootTest() }
          } label: {
            HStack {
              Text("Сделать тестовое фото")
              Spacer()
              if photoBusy { ProgressView() }
            }
          }
          .disabled(photoBusy)
          if let img = testPhoto {
            Image(uiImage: img).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 10))
          }
          Button("Отключить от Meta AI", role: .destructive) { glasses.unregister() }
        } else {
          Button("Подключить к Meta AI") { glasses.register() }
        }
      }
    } header: {
      Text("Камера очков")
    } footer: {
      Text("Чтобы Линза видела то же, что и ты: в приложении Meta AI открой Настройки → «О приложении» (App Info), пять раз нажми на номер версии и включи появившийся Developer Mode. Потом нажми «Подключить к Meta AI» и подтверди. Снимки уходят только выбранной модели вместе с вопросом.")
    }
  }

  // MARK: Промпт

  private var promptSection: some View {
    Section {
      TextEditor(text: $store.s.sys)
        .frame(minHeight: 160)
        .font(.footnote)
      Button("Вернуть по умолчанию") { store.s.sys = defaultSystemPrompt }
    } header: {
      Text("Инструкция для модели")
    }
  }

  // MARK: Перенос и сброс

  private var transferSection: some View {
    Section {
      Button("Скопировать настройки с ключами") {
        UIPasteboard.general.string = store.exportJSON()
        a.showToast("Скопировано. Не отправляй это никому: внутри ключи.", error: false)
      }
      TextField("Вставь настройки из веб-версии Линзы", text: $importText, axis: .vertical)
        .lineLimit(1...4)
        .font(.footnote)
      Button("Применить вставленные настройки") {
        do {
          try store.importJSON(importText)
          importText = ""
          a.showToast("Настройки применены", error: false)
        } catch {
          a.showToast(errText(error), error: true)
        }
      }
      .disabled(importText.trimmed.isEmpty)
      Button("Очистить журнал") { a.clearLog() }
      Button("Сбросить всё, включая ключи", role: .destructive) { confirmReset = true }
        .confirmationDialog("Удалить все настройки и ключи?", isPresented: $confirmReset, titleVisibility: .visible) {
          Button("Сбросить", role: .destructive) {
            a.disarm()
            store.resetAll()
            a.clearLog()
          }
        }
    } header: {
      Text("Перенос и сброс")
    } footer: {
      Text("В веб-версии Линзы: Настройки → Перенос → «Скопировать», потом вставь сюда.")
    }
  }

  private var aboutSection: some View {
    Section {
      LabeledContent("Версия", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))")
      LabeledContent("Микрофон", value: AudioSessionCtl.inputName)
    } footer: {
      Text("Ключи хранятся в связке ключей iPhone. Запросы идут напрямую в выбранный сервис, без посредников.")
    }
  }

  // MARK: Действия

  private func loadModels() async {
    loadingModels = true
    defer { loadingModels = false }
    do {
      models = try await Chat.listModels(store.snapshot(), p)
      a.showToast("Загружено моделей: \(models.count). Открой список ещё раз.", error: false)
    } catch {
      a.showToast("Не удалось получить список: \(errText(error))", error: true)
    }
  }

  private func test() async {
    testing = true
    testResult = "Проверяю…"
    defer { testing = false }
    let sn = store.snapshot()
    guard sn.hasKey() else {
      testOK = false
      testResult = "Нет ключа или модели"
      return
    }
    let t0 = Date()
    do {
      var txt = ""
      let req = ChatRequest(system: "Отвечай одним словом.", msgs: [Msg(role: "user", text: "Скажи слово «работает».")], search: false, geo: nil)
      for try await d in Chat.stream(sn, req) { txt += d }
      testOK = true
      testResult = "Работает: «\(String(txt.trimmed.prefix(60)))», \(String(format: "%.1f", Date().timeIntervalSince(t0))) с"
    } catch {
      testOK = false
      testResult = errText(error)
    }
  }

  private func shootTest() async {
    photoBusy = true
    defer { photoBusy = false }
    do {
      let d = try await glasses.capturePhoto(appActive: true)
      testPhoto = UIImage(data: d)
    } catch {
      glasses.message = errText(error)
    }
  }
}

struct LabeledField: View {
  let title: String
  @Binding var text: String
  var placeholder: String = ""

  init(_ title: String, text: Binding<String>, placeholder: String = "") {
    self.title = title
    self._text = text
    self.placeholder = placeholder
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      TextField(placeholder.isEmpty ? title : placeholder, text: $text)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }
  }
}

/// Список заметок и напоминаний.
struct NotesView: View {
  @ObservedObject private var notes = NotesStore.shared
  @State private var newNote = ""

  var body: some View {
    Form {
      Section("Напоминания") {
        if notes.upcoming.isEmpty {
          Text("Нет. Скажи: «напомни завтра в 9 позвонить маме»").foregroundStyle(.secondary)
        }
        ForEach(notes.upcoming) { r in
          VStack(alignment: .leading, spacing: 2) {
            Text(r.text)
            Text(r.at.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
          }
        }
        .onDelete { idx in
          let ids = idx.map { notes.upcoming[$0].id }
          for id in ids { notes.removeReminder(id) }
        }
      }
      Section("Заметки") {
        if notes.notes.isEmpty {
          Text("Нет. Скажи: «запомни, что я припарковался на втором уровне»").foregroundStyle(.secondary)
        }
        ForEach(notes.notes.reversed()) { n in
          VStack(alignment: .leading, spacing: 2) {
            Text(n.text).textSelection(.enabled)
            Text(n.t.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
          }
        }
        .onDelete { idx in
          let list = Array(notes.notes.reversed())
          let ids = idx.map { list[$0].id }
          for id in ids { notes.removeNote(id) }
        }
        HStack {
          TextField("Новая заметка", text: $newNote)
          Button("Добавить") {
            notes.addNote(newNote)
            newNote = ""
          }
          .disabled(newNote.trimmed.isEmpty)
        }
      }
    }
    .navigationTitle("Заметки")
    .navigationBarTitleDisplayMode(.inline)
  }
}
