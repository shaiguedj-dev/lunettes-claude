import Foundation
import Security
import SwiftUI
import UIKit

/// Ties it together: photo from the glasses -> Claude -> answer read aloud.
@MainActor
final class AppModel: ObservableObject {
  static let shared = AppModel()

  enum Status: Equatable {
    case idle
    case takingPhoto
    case thinking
    case listening
    case error(String)
  }

  @Published var status: Status = .idle
  @Published var lastPhoto: UIImage?
  @Published var conversation: [(question: String, answer: String)] = []
  @Published var apiKey: String = Keychain.read("anthropic_api_key") ?? "" {
    didSet { Keychain.write("anthropic_api_key", apiKey) }
  }
  @Published var model: String = UserDefaults.standard.string(forKey: "model") ?? "claude-opus-5-5" {
    didSet { UserDefaults.standard.set(model, forKey: "model") }
  }
  @Published var firstQuestion: String =
    UserDefaults.standard.string(forKey: "firstQuestion") ?? "Dis-moi en deux phrases ce que tu vois." {
    didSet { UserDefaults.standard.set(firstQuestion, forKey: "firstQuestion") }
  }
  @Published var listenAfterAnswer: Bool = UserDefaults.standard.bool(forKey: "listenAfterAnswer") {
    didSet { UserDefaults.standard.set(listenAfterAnswer, forKey: "listenAfterAnswer") }
  }

  let glasses = GlassesController()
  let voice = VoiceIO()
  private let claude = ClaudeClient()

  var isBusy: Bool { status == .takingPhoto || status == .thinking }

  /// The main action: one press = photo + answer.
  func photoAndAsk() async {
    guard !isBusy else { return }
    guard !apiKey.trimmingCharacters(in: .whitespaces).isEmpty else {
      fail("Ajoute d'abord ta clé API Claude dans les réglages (roue dentée).")
      return
    }
    voice.stopSpeaking()
    status = .takingPhoto
    do {
      let jpeg = try await glasses.takePhoto()
      lastPhoto = UIImage(data: jpeg)
      conversation = []
      status = .thinking
      let question = firstQuestion
      let answer = try await claude.ask(aboutPhoto: jpeg, question: question, apiKey: apiKey, model: model)
      conversation.append((question, answer))
      status = .idle
      voice.speak(answer)
      if listenAfterAnswer { await listenWhenDoneSpeaking() }
    } catch {
      fail(error.localizedDescription)
    }
  }

  /// Follow-up question about the last photo (typed or spoken).
  func ask(_ question: String) async {
    let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !isBusy else { return }
    status = .thinking
    do {
      let answer = try await claude.followUp(text, apiKey: apiKey, model: model)
      conversation.append((text, answer))
      status = .idle
      voice.speak(answer)
    } catch {
      fail(error.localizedDescription)
    }
  }

  func toggleListening() async {
    if voice.isListening {
      voice.stopListening()
      try? await Task.sleep(for: .milliseconds(600))  // let the recognizer finish the last words
      let text = voice.partialTranscript
      status = .idle
      await ask(text)
    } else {
      guard await voice.requestPermissions() else {
        fail("Autorise le micro et la reconnaissance vocale dans Réglages > Lunettes Claude.")
        return
      }
      do {
        try voice.startListening()
        status = .listening
      } catch {
        fail(error.localizedDescription)
      }
    }
  }

  private func listenWhenDoneSpeaking() async {
    while voice.isSpeaking { try? await Task.sleep(for: .milliseconds(200)) }
    if status == .idle { await toggleListening() }
  }

  func connectGlasses() async {
    do {
      try await glasses.connect()
    } catch {
      fail("Connexion impossible : \(error.localizedDescription). Vérifie que le mode développeur est activé dans l'app Meta AI. Détails dans Réglages > Diagnostic.")
    }
  }

  private func fail(_ message: String) {
    status = .error(message)
    voice.speak(message)
  }
}

/// Stores the API key in the iOS Keychain rather than in plain settings.
enum Keychain {
  static func read(_ key: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrAccount as String: key,
      kSecReturnData as String: true,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func write(_ key: String, _ value: String) {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(query as CFDictionary)
    guard !value.isEmpty else { return }
    var attributes = query
    attributes[kSecValueData as String] = Data(value.utf8)
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    SecItemAdd(attributes as CFDictionary, nil)
  }
}
