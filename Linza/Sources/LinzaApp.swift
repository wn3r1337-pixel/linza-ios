import SwiftUI

@main
struct LinzaApp: App {
  @StateObject private var store: SettingsStore
  @StateObject private var assistant: Assistant
  @Environment(\.scenePhase) private var scenePhase

  init() {
    Glasses.configureSDK()
    let s = SettingsStore.shared
    _store = StateObject(wrappedValue: s)
    _assistant = StateObject(wrappedValue: Assistant(store: s))
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(store)
        .environmentObject(assistant)
        .environmentObject(assistant.glasses)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .onOpenURL { url in assistant.glasses.handle(url) }
    }
    .onChange(of: scenePhase) { _, p in assistant.scenePhaseChanged(p) }
  }
}

enum Theme {
  static let bg = Color(red: 0.043, green: 0.047, blue: 0.059)
  static let bgTop = Color(red: 0.075, green: 0.094, blue: 0.106)
  static let card = Color(red: 0.090, green: 0.098, blue: 0.118)
  static let cardHi = Color(red: 0.110, green: 0.122, blue: 0.145)
  static let accent = Color(red: 0.31, green: 0.94, blue: 0.75)
  static let listen = Color(red: 0.31, green: 0.94, blue: 0.75)
  static let think = Color(red: 1.0, green: 0.78, blue: 0.35)
  static let speak = Color(red: 0.45, green: 0.66, blue: 1.0)
  static let error = Color(red: 1.0, green: 0.42, blue: 0.42)

  static func color(_ p: Phase) -> Color {
    switch p {
    case .off: return Color.white.opacity(0.18)
    case .idle: return Color.white.opacity(0.45)
    case .listening: return listen
    case .transcribing, .thinking, .photo: return think
    case .speaking: return speak
    case .recording: return error
    }
  }
}
