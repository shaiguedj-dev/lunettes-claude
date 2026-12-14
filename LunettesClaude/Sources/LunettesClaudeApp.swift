import AppIntents
import SwiftUI

@main
struct LunettesClaudeApp: App {
  @StateObject private var model = AppModel.shared

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(model)
        .environmentObject(model.glasses)
        .environmentObject(model.voice)
        .onOpenURL { url in
          Task { await model.glasses.handleOpenURL(url) }
        }
    }
  }
}

/// Lets the iPhone Action Button, Back Tap, Siri or a Shortcut trigger
/// "photo + ask Claude" without touching the screen.
struct PhotoForClaudeIntent: AppIntent {
  static var title: LocalizedStringResource = "Photo pour Claude"
  static var description = IntentDescription("Prend une photo avec les lunettes et demande à Claude ce qu'il voit.")
  static var openAppWhenRun: Bool = true

  @MainActor
  func perform() async throws -> some IntentResult {
    Task { await AppModel.shared.photoAndAsk() }
    return .result()
  }
}

struct AskClaudeIntent: AppIntent {
  static var title: LocalizedStringResource = "Question à Claude"
  static var description = IntentDescription("Écoute ta question sur la dernière photo et la pose à Claude.")
  static var openAppWhenRun: Bool = true

  @MainActor
  func perform() async throws -> some IntentResult {
    Task { await AppModel.shared.toggleListening() }
    return .result()
  }
}

struct LunettesShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: PhotoForClaudeIntent(),
      phrases: ["Photo pour \(.applicationName)", "Regarde avec \(.applicationName)"],
      shortTitle: "Photo pour Claude",
      systemImageName: "eyeglasses"
    )
    AppShortcut(
      intent: AskClaudeIntent(),
      phrases: ["Question à \(.applicationName)"],
      shortTitle: "Question à Claude",
      systemImageName: "mic"
    )
  }
}
