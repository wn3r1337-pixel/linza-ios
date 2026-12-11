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
  static let bg = Color(red: 0.055, green: 0.063, blue: 0.078)
  static let card = Color(red: 0.094, green: 0.106, blue: 0.125)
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
    }
  }
}
