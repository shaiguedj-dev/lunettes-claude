import Foundation
import Security
import MWDATCamera
import MWDATCore
import UIKit

enum GlassesError: LocalizedError {
  case message(String)
  var errorDescription: String? {
    switch self {
    case .message(let text): return text
    }
  }
}

/// Talks to the Ray-Ban Meta glasses through Meta's Device Access Toolkit:
/// registration with the Meta AI app, a device session, and one photo per call.
@MainActor
final class GlassesController: ObservableObject {
  @Published private(set) var registrationState: RegistrationState
  @Published private(set) var hasActiveDevice = false
  @Published private(set) var sessionState: DeviceSessionState = .idle
  @Published private(set) var streamState: StreamState = .stopped
  @Published private(set) var deviceCount = 0
  /// Short diagnostic log shown in Settings, newest first.
  @Published private(set) var log: [String] = []

  func note(_ text: String) {
    let time = Date().formatted(date: .omitted, time: .standard)
    log.insert("\(time)  \(text)", at: 0)
    if log.count > 40 { log.removeLast() }
    NSLog("[LunettesClaude] \(text)")
  }

  var registrationText: String { Self.describe(registrationState) }

  static func describe(_ state: RegistrationState) -> String {
    switch state {
    case .registered: return "connectée ✅"
    case .registering: return "en cours…"
    case .available: return "prête à se connecter"
    case .unavailable: return "indisponible"
    default: return String(describing: state)
    }
  }

  /// Team ID the app is actually signed with (Sideloadly uses the free Apple ID's personal team),
  /// read from the keychain access-group prefix.
  static let signingTeamID: String = {
    let account = "team-id-probe"
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrAccount as String: account,
    ]
    var add = base
    add[kSecValueData as String] = Data("x".utf8)
    SecItemAdd(add as CFDictionary, nil)
    var query = base
    query[kSecReturnAttributes as String] = true
    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
      let attributes = result as? [String: Any],
      let group = attributes[kSecAttrAccessGroup as String] as? String,
      let team = group.split(separator: ".").first
    else { return "inconnu" }
    return String(team)
  }()

  static var plistTeamID: String {
    let mwdat = Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any]
    let value = mwdat?["TeamID"] as? String ?? ""
    return value.isEmpty ? "(vide)" : value
  }

  private let wearables: WearablesInterface
  private let deviceSelector: AutoDeviceSelector
  private var session: DeviceSession?
  private var camera: MWDATCamera.Camera?
  private let sessionTokens = ListenerTokenBag()
  private let streamTokens = ListenerTokenBag()
  private var pendingPhoto: CheckedContinuation<Data, Error>?
  private var pendingPhotoID = UUID()
  private var lastSessionError: String?

  init() {
    do {
      try Wearables.configure()
    } catch {
      NSLog("[LunettesClaude] Wearables.configure failed: \(error)")
    }
    wearables = Wearables.shared
    registrationState = wearables.registrationState
    deviceSelector = AutoDeviceSelector(wearables: wearables)

    Task { [weak self] in
      guard let self else { return }
      for await state in wearables.registrationStateStream() {
        self.registrationState = state
        self.note("Enregistrement Meta : \(Self.describe(state))")
      }
    }
    Task { [weak self] in
      guard let self else { return }
      for await deviceId in deviceSelector.activeDeviceStream() {
        self.hasActiveDevice = deviceId != nil
        self.note(deviceId == nil ? "Aucune paire de lunettes active" : "Lunettes actives détectées")
      }
    }
    Task { [weak self] in
      guard let self else { return }
      for await devices in wearables.devicesStream() {
        self.deviceCount = devices.count
        self.note("Lunettes connues de Meta AI : \(devices.count)")
      }
    }
    note("Démarrage. État d'enregistrement : \(registrationState)")
    note("Bundle : \(Bundle.main.bundleIdentifier ?? "?"), équipe de signature : \(Self.signingTeamID), TeamID déclaré : \(Self.plistTeamID)")
  }

  var isRegistered: Bool { registrationState == .registered }

  // MARK: - Registration (opens the Meta AI app once)

  func connect() async throws {
    note("Demande d'enregistrement envoyée à Meta AI (état actuel : \(registrationState))")
    do {
      try await wearables.startRegistration()
      note("Meta AI a été ouvert")
    } catch {
      note("Erreur d'enregistrement : \(String(describing: error))")
      throw error
    }
  }

  func disconnect() async {
    do {
      try await wearables.startUnregistration()
      note("Désenregistrement demandé")
    } catch {
      note("Erreur de désenregistrement : \(String(describing: error))")
    }
  }

  func handleOpenURL(_ url: URL) async {
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let names = components?.queryItems?.map(\.name).joined(separator: ", ") ?? "-"
    let action = components?.queryItems?.first(where: { $0.name == "metaWearablesAction" })?.value
    note("Retour de Meta AI reçu (paramètres : \(names), action : \(action ?? "aucune"))")
    guard action != nil || components?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else {
      note("Lien ignoré : pas de metaWearablesAction")
      return
    }
    do {
      let handled = try await wearables.handleUrl(url)
      note("Réponse traitée par le kit Meta : \(handled)")
    } catch {
      note("Erreur en traitant la réponse de Meta AI : \(String(describing: error))")
    }
  }

  // MARK: - Photo

  /// Takes one JPEG photo with the glasses' camera and returns its bytes.
  func takePhoto() async throws -> Data {
    guard isRegistered else {
      throw GlassesError.message("L'app n'est pas encore connectée à tes lunettes. Appuie sur « Connecter mes lunettes ».")
    }
    try await ensureSession()
    try await ensureCameraPermission()
    try await ensureStream()

    guard let stream = camera?.stream else {
      throw GlassesError.message("La caméra des lunettes n'est pas prête.")
    }

    let data: Data
    do {
      data = try await capture(on: stream)
    } catch {
      await releaseCamera()
      throw error
    }
    // Free the camera so the glasses don't keep streaming (battery, heat).
    await releaseCamera()
    return data
  }

  private func capture(on stream: MWDATCamera.Stream) async throws -> Data {
    try await withCheckedThrowingContinuation { continuation in
      pendingPhoto = continuation
      let id = UUID()
      pendingPhotoID = id
      if !stream.capturePhoto(format: .jpeg) {
        pendingPhoto = nil
        continuation.resume(throwing: GlassesError.message("Les lunettes n'ont pas pu prendre la photo. Réessaie dans un instant."))
        return
      }
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(15))
        guard self?.pendingPhotoID == id else { return }
        self?.failPendingPhoto("La photo n'est pas arrivée à temps. Réessaie.")
      }
    }
  }

  private func failPendingPhoto(_ message: String) {
    guard let continuation = pendingPhoto else { return }
    pendingPhoto = nil
    continuation.resume(throwing: GlassesError.message(message))
  }

  // MARK: - Session

  private func ensureSession() async throws {
    if let session, session.state == .started { return }
    if session == nil || session?.state == .stopped || session?.state == .idle {
      lastSessionError = nil
      do {
        let newSession = try wearables.createSession(deviceSelector: deviceSelector)
        session = newSession
        newSession.statePublisher.listen { [weak self] state in
          Task { @MainActor in self?.handleSessionState(state) }
        }.store(in: sessionTokens)
        newSession.errorPublisher.listen { [weak self] error in
          Task { @MainActor in self?.lastSessionError = error.localizedDescription }
        }.store(in: sessionTokens)
        sessionState = .starting
        try newSession.start()
      } catch {
        cleanupSession()
        throw GlassesError.message("Impossible de joindre les lunettes : \(error.localizedDescription). Vérifie qu'elles sont allumées, sur ton nez et connectées à l'app Meta AI.")
      }
    }
    try await waitUntil(seconds: 20, failure: "Les lunettes ne répondent pas. Mets-les sur ton nez et vérifie qu'elles sont connectées à l'app Meta AI.") {
      self.sessionState == .started || self.sessionState == .stopped
    }
    if sessionState != .started {
      let detail = lastSessionError.map { " (\($0))" } ?? ""
      throw GlassesError.message("La connexion aux lunettes a échoué\(detail).")
    }
  }

  private func handleSessionState(_ state: DeviceSessionState) {
    sessionState = state
    if state == .stopped {
      streamTokens.clear()
      camera = nil
      streamState = .stopped
      failPendingPhoto("La connexion aux lunettes a été coupée.")
      cleanupSession()
    }
  }

  private func cleanupSession() {
    sessionTokens.clear()
    session = nil
  }

  // MARK: - Camera

  private func ensureCameraPermission() async throws {
    if try await wearables.checkPermissionStatus(.camera) == .granted { return }
    let status = try await wearables.requestPermission(.camera)
    guard status == .granted else {
      throw GlassesError.message("L'accès à la caméra des lunettes a été refusé dans l'app Meta AI.")
    }
  }

  private func ensureStream() async throws {
    if streamState == .streaming, camera != nil { return }
    // A camera left over from an earlier attempt blocks addCamera ("already active"): release it first.
    await releaseCamera()
    do {
      try await attachAndStartCamera()
    } catch {
      note("Caméra : \(error.localizedDescription) -> on réinitialise la session et on réessaie")
      await releaseCamera()
      await resetSession()
      try await ensureSession()
      try await attachAndStartCamera()
    }
  }

  private func attachAndStartCamera() async throws {
    guard let session, session.state == .started else {
      throw GlassesError.message("La session avec les lunettes n'est pas active.")
    }
    let config = StreamConfiguration(
      videoCodec: VideoCodec.hvc1,
      resolution: StreamingResolution.low,
      frameRate: 24
    )
    guard let newCamera = try session.addCamera(config: config) else {
      throw GlassesError.message("Impossible d'ouvrir la caméra des lunettes.")
    }
    camera = newCamera
    let stream = newCamera.stream
    stream.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleStreamState(state) }
    }.store(in: streamTokens)
    stream.photoDataPublisher.listen { [weak self] photo in
      let bytes = photo.data
      Task { @MainActor in self?.deliverPhoto(bytes) }
    }.store(in: streamTokens)
    stream.errorPublisher.listen { [weak self] error in
      let text = error.localizedDescription
      Task { @MainActor in
        self?.note("Erreur caméra : \(text)")
        self?.failPendingPhoto("Erreur caméra : \(text)")
      }
    }.store(in: streamTokens)

    streamState = .starting
    stream.start()
    note("Caméra demandée")
    do {
      try await waitUntil(seconds: 20, failure: "La caméra des lunettes n'a pas démarré. Réessaie.") {
        self.streamState == .streaming || self.streamState == .stopped
      }
    } catch {
      await releaseCamera()
      throw error
    }
    guard streamState == .streaming else {
      await releaseCamera()
      throw GlassesError.message("La caméra des lunettes n'a pas démarré (Wi-Fi des lunettes refusé, lunettes trop chaudes ou batterie faible ?).")
    }
    note("Caméra prête")
  }

  /// Stops and detaches the camera, if any, and waits briefly for the SDK to confirm.
  private func releaseCamera() async {
    guard let activeCamera = camera else { return }
    activeCamera.stop()
    try? await waitUntil(seconds: 5, failure: "") { self.streamState == .stopped }
    streamTokens.clear()
    camera = nil
    streamState = .stopped
  }

  /// Ends the device session completely so the next attempt starts clean.
  private func resetSession() async {
    guard let current = session else { return }
    current.stop()
    try? await waitUntil(seconds: 8, failure: "") { self.session == nil || self.sessionState == .stopped }
    cleanupSession()
    sessionState = .idle
  }

  private func handleStreamState(_ state: StreamState) {
    streamState = state
    if state == .stopped {
      streamTokens.clear()
      camera = nil
      failPendingPhoto("La caméra s'est arrêtée avant la photo.")
    }
  }

  private func deliverPhoto(_ data: Data) {
    guard let continuation = pendingPhoto else { return }
    pendingPhoto = nil
    continuation.resume(returning: data)
  }

  // MARK: - Helpers

  private func waitUntil(seconds: Double, failure: String, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
      if Date() > deadline { throw GlassesError.message(failure) }
      try await Task.sleep(for: .milliseconds(100))
    }
  }
}
