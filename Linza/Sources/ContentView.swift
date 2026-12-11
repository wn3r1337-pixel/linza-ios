import PhotosUI
import SwiftUI

struct ContentView: View {
  @EnvironmentObject var a: Assistant
  @EnvironmentObject var store: SettingsStore
  @EnvironmentObject var glasses: Glasses
  @State private var typed = ""
  @State private var pickerItem: PhotosPickerItem?
  @FocusState private var typing: Bool

  var body: some View {
    ZStack(alignment: .bottom) {
      LinearGradient(colors: [Theme.bgTop, Theme.bg], startPoint: .top, endPoint: .center).ignoresSafeArea()
      VStack(spacing: 0) {
        header
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 16) {
              if !store.snapshot().hasKey() { setupCard }
              lens.id("top")
              status
              controls
              if let img = a.pendingImage, let ui = UIImage(data: img) { pending(ui) }
              journal
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
          }
          .scrollDismissesKeyboard(.interactively)
          .onChange(of: a.log.count) { _, _ in
            withAnimation { proxy.scrollTo("latest", anchor: .center) }
          }
        }
        inputBar
      }
      if let t = a.toast {
        HStack(alignment: .top, spacing: 10) {
          Image(systemName: t.error ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
            .foregroundStyle(t.error ? Theme.error : Theme.accent)
          Text(t.text).font(.footnote).lineLimit(4)
          Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.08)))
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.bottom, 74)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .onTapGesture { a.toast = nil }
        .id(t.id)
      }
    }
    .animation(.easeOut(duration: 0.2), value: a.toast)
    .sheet(isPresented: $a.showSettings) {
      SettingsView()
        .environmentObject(store)
        .environmentObject(a)
        .environmentObject(glasses)
    }
    .onChange(of: pickerItem) { _, item in
      guard let item else { return }
      Task {
        if let d = try? await item.loadTransferable(type: Data.self) { a.attachImage(d) }
        pickerItem = nil
      }
    }
  }

  // MARK: Шапка

  private var header: some View {
    HStack(spacing: 10) {
      Text("Линза").font(.title2.weight(.bold))
      Menu {
        ForEach(Provider.allCases) { p in
          Button {
            store.s.provider = p
          } label: {
            if store.s.provider == p { Label(p.label, systemImage: "checkmark") } else { Text(p.label) }
          }
        }
      } label: {
        let sn = store.snapshot()
        HStack(spacing: 4) {
          Text("\(sn.provider.label) · \(sn.model(sn.provider))").lineLimit(1)
          Image(systemName: "chevron.down").font(.caption2)
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Theme.card, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.06)))
      }
      Spacer()
      Button { a.showSettings = true } label: {
        Image(systemName: "gearshape.fill").font(.body)
          .frame(width: 38, height: 38)
          .background(Theme.card, in: Circle())
      }
      .accessibilityLabel("Настройки")
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .foregroundStyle(.white)
  }

  private var setupCard: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Добавь API-ключ").font(.headline)
      Text("Линзе нужен ключ ChatGPT, Claude или Gemini. Он хранится только на этом iPhone, в связке ключей.")
        .font(.subheadline).foregroundStyle(.secondary)
      Button("Открыть настройки") { a.showSettings = true }
        .buttonStyle(.borderedProminent)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(14)
    .background(Theme.card, in: RoundedRectangle(cornerRadius: 16))
  }

  // MARK: Линза

  private var lens: some View {
    let c = Theme.color(a.phase)
    let lv = CGFloat(a.phase == .listening ? a.level : 0)
    return Button {
      a.onTap(.ui)
    } label: {
      ZStack {
        Circle()
          .fill(RadialGradient(colors: [Color(white: 0.16), Color(white: 0.07)], center: .center, startRadius: 4, endRadius: 120))
        Circle()
          .stroke(c, lineWidth: 8 + lv * 12)
          .shadow(color: c.opacity(a.phase == .off ? 0 : 0.6), radius: 18 + lv * 20)
        if a.phase == .thinking || a.phase == .transcribing || a.phase == .photo {
          ProgressView().tint(c).scaleEffect(1.4)
        } else {
          Image(systemName: icon)
            .font(.system(size: 44, weight: .medium))
            .foregroundStyle(c)
        }
      }
      .frame(width: 176, height: 176)
      .scaleEffect(1 + lv * 0.06)
      .animation(.easeOut(duration: 0.12), value: lv)
    }
    .buttonStyle(.plain)
    .padding(.top, 8)
    .accessibilityLabel(a.phase == .off ? "Линза: запустить" : "Линза: \(a.phase.label)")
  }

  private var icon: String {
    switch a.phase {
    case .off: return "power"
    case .idle: return "eyeglasses"
    case .listening: return "waveform"
    case .speaking: return "speaker.wave.2.fill"
    default: return "ellipsis"
    }
  }

  private var status: some View {
    VStack(spacing: 6) {
      Text(a.phase.label).font(.title3.weight(.semibold))
      if !a.heard.isEmpty && a.phase != .idle && a.phase != .off {
        Text("«\(a.heard)»").font(.subheadline).foregroundStyle(Theme.accent).multilineTextAlignment(.center)
      } else {
        Text(a.hint).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
      }
      if a.armed {
        HStack(spacing: 10) {
          if !a.micInfo.isEmpty { Label(a.micInfo, systemImage: "mic").lineLimit(1) }
          if !a.lastRemote.isEmpty { Label(a.lastRemote, systemImage: "hand.tap").lineLimit(1) }
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
      }
    }
    .frame(maxWidth: .infinity)
  }

  // MARK: Кнопки

  private var controls: some View {
    HStack(spacing: 10) {
      if glasses.registered {
        tile("Очки", "camera.viewfinder") { a.photoQuestion() }
      }
      PhotosPicker(selection: $pickerItem, matching: .images) {
        tileLabel("Галерея", "photo.on.rectangle")
      }
      .buttonStyle(.plain)
      tile("Заново", "arrow.counterclockwise") { a.newDialog() }
      if a.armed {
        tile("Стоп", "stop.fill", tint: Theme.error) { a.disarm() }
      }
    }
  }

  private func tile(_ title: String, _ icon: String, tint: Color = .white, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { tileLabel(title, icon, tint: tint) }
      .buttonStyle(.plain)
  }

  private func tileLabel(_ title: String, _ icon: String, tint: Color = .white) -> some View {
    VStack(spacing: 6) {
      Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundStyle(tint)
      Text(title).font(.caption.weight(.medium)).lineLimit(1).foregroundStyle(.white.opacity(0.85))
    }
    .frame(maxWidth: .infinity, minHeight: 64)
    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.05)))
    .contentShape(RoundedRectangle(cornerRadius: 18))
  }

  private func pending(_ ui: UIImage) -> some View {
    HStack(spacing: 12) {
      Image(uiImage: ui).resizable().scaledToFill().frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 10))
      Text("Фото уйдёт вместе со следующим вопросом").font(.footnote).foregroundStyle(.secondary)
      Spacer()
      Button { a.pendingImage = nil } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
        .foregroundStyle(.secondary)
    }
    .padding(10)
    .background(Theme.card, in: RoundedRectangle(cornerRadius: 18))
    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.accent.opacity(0.35)))
  }

  // MARK: Журнал

  private var journal: some View {
    let items = Array(a.log.suffix(60))
    let latest = items.last(where: { $0.divider == nil })
    let older = items.reversed().filter { $0.id != latest?.id }
    return LazyVStack(alignment: .leading, spacing: 10) {
      if let latest {
        LogCard(item: latest, big: true).id("latest")
      }
      if older.contains(where: { $0.divider == nil }) {
        Text("Раньше").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 8)
      }
      ForEach(older) { it in
        if let d = it.divider {
          HStack {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            Text(d).font(.caption2).foregroundStyle(.tertiary)
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
          }
          .padding(.vertical, 2)
        } else {
          LogCard(item: it, big: false)
        }
      }
    }
  }

  private var inputBar: some View {
    HStack(spacing: 8) {
      TextField("Спросить текстом", text: $typed, axis: .vertical)
        .lineLimit(1...4)
        .focused($typing)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color.white.opacity(0.06)))
        .submitLabel(.send)
        .onSubmit(send)
      Button(action: send) {
        Image(systemName: "arrow.up.circle.fill").font(.system(size: 34))
          .foregroundStyle(typed.trimmed.isEmpty ? Color.white.opacity(0.25) : Theme.accent)
      }
      .disabled(typed.trimmed.isEmpty)
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(Theme.bg)
  }

  private func send() {
    let q = typed
    typed = ""
    typing = false
    a.askTyped(q)
  }
}

struct LogCard: View {
  let item: LogItem
  let big: Bool
  @State private var expanded = false

  var body: some View {
    VStack(alignment: .leading, spacing: big ? 10 : 6) {
      if let t = item.thumb, let ui = UIImage(data: t) {
        Image(uiImage: ui).resizable().scaledToFill()
          .frame(maxWidth: .infinity)
          .frame(height: big ? 170 : 90)
          .clipShape(RoundedRectangle(cornerRadius: 14))
      }
      HStack(alignment: .top, spacing: 6) {
        if item.hadImage && item.thumb == nil { Image(systemName: "photo").foregroundStyle(.secondary) }
        Text(item.q)
          .font(big ? .subheadline.weight(.semibold) : .footnote.weight(.semibold))
          .foregroundStyle(.white.opacity(0.7))
          .lineLimit(big || expanded ? nil : 2)
          .textSelection(.enabled)
      }
      if let e = item.err {
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.error)
          Text(expanded ? e : Self.short(e))
            .font(.footnote)
            .foregroundStyle(Theme.error)
            .textSelection(.enabled)
        }
      } else if item.a.isEmpty {
        Text("…").foregroundStyle(.secondary)
      } else {
        Text(shown(item.a))
          .font(big ? .body : .subheadline)
          .foregroundStyle(.white.opacity(big ? 0.95 : 0.8))
          .lineLimit(big || expanded ? nil : 3)
          .textSelection(.enabled)
      }
      HStack {
        Text(item.meta).lineLimit(1)
        if let ms = item.ms { Text("· \(String(format: "%.1f", ms / 1000)) с") }
        Spacer()
        Text(item.t, style: .time)
      }
      .font(.caption2)
      .foregroundStyle(.tertiary)
    }
    .padding(big ? 16 : 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(big ? Theme.cardHi : Theme.card, in: RoundedRectangle(cornerRadius: big ? 22 : 16))
    .overlay(RoundedRectangle(cornerRadius: big ? 22 : 16).stroke(Color.white.opacity(big ? 0.08 : 0.04)))
    .contentShape(Rectangle())
    .onTapGesture { if !big || item.err != nil { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } }
  }

  /// Первая фраза ошибки — подробности по нажатию.
  static func short(_ e: String) -> String {
    if let r = e.range(of: #"^[^.!?]*[.!?]"#, options: .regularExpression) { return String(e[r]) + " Подробнее…" }
    return String(e.prefix(90))
  }

  private func shown(_ s: String) -> String {
    s.replacingOccurrences(of: "\\*\\*|__", with: "", options: .regularExpression)
      .replacingOccurrences(of: "(?m)^#{1,6}\\s+", with: "", options: .regularExpression)
  }
}
