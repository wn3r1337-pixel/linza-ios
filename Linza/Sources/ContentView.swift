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
    ZStack(alignment: .top) {
      Theme.bg.ignoresSafeArea()
      VStack(spacing: 0) {
        header
        ScrollViewReader { proxy in
          ScrollView {
            VStack(spacing: 18) {
              if !store.snapshot().hasKey() { setupCard }
              lens
              status
              controls
              if let img = a.pendingImage, let ui = UIImage(data: img) { pending(ui) }
              journal
              Color.clear.frame(height: 1).id("bottom")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
          }
          .scrollDismissesKeyboard(.interactively)
          .onChange(of: a.log.count) { _, _ in
            withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
          }
        }
        inputBar
      }
      if let t = a.toast {
        Text(t.text)
          .font(.callout)
          .padding(.horizontal, 14).padding(.vertical, 10)
          .background(t.error ? Theme.error.opacity(0.92) : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
          .foregroundStyle(t.error ? Color.black : Color.white)
          .padding(.horizontal, 20)
          .padding(.top, 54)
          .transition(.move(edge: .top).combined(with: .opacity))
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
      Text("Линза").font(.title2.weight(.semibold))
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
        .font(.footnote)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.white.opacity(0.08), in: Capsule())
      }
      Spacer()
      Button { a.showSettings = true } label: {
        Image(systemName: "gearshape").font(.title3)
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
          .stroke(c, lineWidth: 10 + lv * 14)
          .shadow(color: c.opacity(a.phase == .off ? 0 : 0.6), radius: 18 + lv * 20)
        if a.phase == .thinking || a.phase == .transcribing || a.phase == .photo {
          ProgressView().tint(c).scaleEffect(1.4)
        } else {
          Image(systemName: icon)
            .font(.system(size: 44, weight: .medium))
            .foregroundStyle(c)
        }
      }
      .frame(width: 210, height: 210)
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
        pill("Фото очков", "camera.viewfinder") { a.photoQuestion() }
      }
      PhotosPicker(selection: $pickerItem, matching: .images) {
        pillLabel("Фото", "photo")
      }
      pill("Заново", "arrow.counterclockwise") { a.newDialog() }
      if a.armed {
        pill("Стоп", "power") { a.disarm() }
      }
    }
  }

  private func pill(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { pillLabel(title, icon) }
  }

  private func pillLabel(_ title: String, _ icon: String) -> some View {
    Label(title, systemImage: icon)
      .font(.footnote.weight(.medium))
      .lineLimit(1)
      .padding(.horizontal, 12).padding(.vertical, 9)
      .background(Color.white.opacity(0.08), in: Capsule())
      .foregroundStyle(.white)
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
    .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
  }

  // MARK: Журнал

  private var journal: some View {
    LazyVStack(alignment: .leading, spacing: 10) {
      ForEach(a.log.suffix(60)) { it in
        if let d = it.divider {
          HStack {
            Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
            Text(d).font(.caption).foregroundStyle(.tertiary)
            Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
          }
          .padding(.vertical, 4)
        } else {
          LogCard(item: it)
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
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18))
        .submitLabel(.send)
        .onSubmit(send)
      Button(action: send) {
        Image(systemName: "arrow.up.circle.fill").font(.system(size: 32))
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

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .top, spacing: 6) {
        if item.hadImage { Image(systemName: "photo").foregroundStyle(.secondary) }
        Text(item.q).font(.subheadline.weight(.semibold)).textSelection(.enabled)
      }
      if let e = item.err {
        Text(e).font(.subheadline).foregroundStyle(Theme.error).textSelection(.enabled)
      } else if item.a.isEmpty {
        Text("…").foregroundStyle(.secondary)
      } else {
        Text(shown(item.a)).font(.subheadline).foregroundStyle(.white.opacity(0.88)).textSelection(.enabled)
      }
      HStack {
        Text(item.meta)
        if let ms = item.ms { Text("· \(String(format: "%.1f", ms / 1000)) с") }
        Spacer()
        Text(item.t, style: .time)
      }
      .font(.caption2)
      .foregroundStyle(.tertiary)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
  }

  private func shown(_ s: String) -> String {
    s.replacingOccurrences(of: "\\*\\*|__", with: "", options: .regularExpression)
      .replacingOccurrences(of: "(?m)^#{1,6}\\s+", with: "", options: .regularExpression)
  }
}
