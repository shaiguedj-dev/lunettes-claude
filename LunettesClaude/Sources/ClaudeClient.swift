import Foundation
import UIKit

/// Minimal client for the Claude Messages API (raw HTTPS; there is no official Swift SDK).
/// Keeps the whole conversation about the current photo so follow-up questions have context.
final class ClaudeClient {
  static let systemPrompt = """
    Tu es l'assistant de Shai. Il porte des lunettes connectées et t'envoie des photos de ce qu'il voit.
    Tes réponses sont lues à voix haute dans ses lunettes : réponds en français, en phrases courtes \
    et naturelles, sans listes à puces, sans titres, sans markdown ni émojis.
    Si la photo montre une ou plusieurs questions (exercice, quiz, formulaire, panneau, document), \
    réponds à chacune dans l'ordre, en rappelant brièvement de quelle question il s'agit, et explique \
    ta réponse en une phrase. Sinon, décris l'essentiel de la scène en deux ou trois phrases, \
    en lisant les textes importants. Si la photo est floue ou illisible, dis-le et propose de la reprendre. \
    Si tu n'es pas sûr, dis-le simplement.
    """

  private var messages: [[String: Any]] = []

  /// Starts a new conversation with a fresh photo.
  func ask(aboutPhoto jpeg: Data, question: String, apiKey: String, model: String) async throws -> String {
    messages = []
    let image = Self.prepare(jpeg)
    let content: [[String: Any]] = [
      [
        "type": "image",
        "source": ["type": "base64", "media_type": "image/jpeg", "data": image.base64EncodedString()],
      ],
      ["type": "text", "text": question],
    ]
    messages.append(["role": "user", "content": content])
    return try await send(apiKey: apiKey, model: model)
  }

  /// Follow-up question about the same photo.
  func followUp(_ question: String, apiKey: String, model: String) async throws -> String {
    guard !messages.isEmpty else {
      throw GlassesError.message("Prends d'abord une photo.")
    }
    messages.append(["role": "user", "content": [["type": "text", "text": question]]])
    return try await send(apiKey: apiKey, model: model)
  }

  private func send(apiKey: String, model: String) async throws -> String {
    var body: [String: Any] = [
      "model": model,
      "max_tokens": 4096,
      "system": Self.systemPrompt,
      "messages": messages,
    ]
    var betas: [String] = []
    if model.hasPrefix("claude-opus") || model.hasPrefix("claude-sonnet") {
      // Medium effort: careful enough to answer written questions correctly, still quick.
      body["output_config"] = ["effort": "medium"]
      // If a safety classifier declines, let the API retry on a fallback model in the same call.
      body["fallbacks"] = "default"
      betas.append("server-side-fallback-2026-07-01")
    }

    var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
    request.httpMethod = "POST"
    request.timeoutInterval = 120
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
    request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
    if !betas.isEmpty {
      request.setValue(betas.joined(separator: ","), forHTTPHeaderField: "anthropic-beta")
    }
    request.httpBody = try JSONSerialization.data(withJSONObject: body)

    let (data, response) = try await URLSession.shared.data(for: request)
    let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0

    guard status == 200 else {
      // Drop the unanswered user turn so the conversation stays valid.
      if !messages.isEmpty { messages.removeLast() }
      let error = json["error"] as? [String: Any]
      let text = error?["message"] as? String ?? String(data: data, encoding: .utf8) ?? "?"
      switch status {
      case 401: throw GlassesError.message("Clé API Claude invalide. Vérifie-la dans les réglages.")
      case 402, 403: throw GlassesError.message("Compte Claude sans crédit ou bloqué : \(text)")
      case 429: throw GlassesError.message("Trop de demandes d'un coup, réessaie dans quelques secondes.")
      case 529: throw GlassesError.message("Claude est surchargé, réessaie dans un instant.")
      default: throw GlassesError.message("Erreur Claude (\(status)) : \(text)")
      }
    }

    let content = json["content"] as? [[String: Any]] ?? []
    // Keep every block (thinking included) exactly as returned, so the next turn is valid.
    messages.append(["role": "assistant", "content": content])

    if json["stop_reason"] as? String == "refusal" {
      return "Désolé, je ne peux pas répondre à ça."
    }
    let answer = content
      .filter { $0["type"] as? String == "text" }
      .compactMap { $0["text"] as? String }
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return answer.isEmpty ? "Je n'ai pas de réponse." : answer
  }

  /// Scales the photo down to at most 1568 px on its long side (what the API uses anyway)
  /// so uploads stay small and fast.
  static func prepare(_ jpeg: Data) -> Data {
    guard let image = UIImage(data: jpeg) else { return jpeg }
    let maxSide: CGFloat = 1568
    let longSide = max(image.size.width, image.size.height)
    guard longSide > maxSide else { return jpeg }
    let scale = maxSide / longSide
    let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    return resized.jpegData(compressionQuality: 0.85) ?? jpeg
  }
}
