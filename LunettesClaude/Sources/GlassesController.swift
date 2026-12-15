import Foundation
import Security
import MWDATCamera
import MWDATCore
import MWDATInputs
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
  /// State of the glasses' capture button, shown on the main screen.
  @Published private(set) var buttonStatus = "désactivé"
  @Published private(set) var buttonReady = false

  /// Called when the wearer presses the capture button on the glasses.
  var onCaptureButton: (() -> Void)?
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
  private var cameraState: CameraState = .stopped
  private var photoState: PhotoState = .stopped
  private var streamStopIntended = false
  private let sessionTokens = ListenerTokenBag()
  private let streamTokens = ListenerTokenBag()
  private let photoTokens = ListenerTokenBag()
  private let inputsTokens = ListenerTokenBag()
  private var inputs: Inputs?
  private var inputsDrain: Task<Void, Never>?
  private var inputsWasActive = false
  private var handsFreeWanted = false
  private var reconnectTask: Task<Void, Never>?
  private var reconnectDelay: Double = 3
  private var photoInProgress = false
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
        if state == .registered, self.handsFreeWanted, self.inputs == nil {
          await self.startHandsFree()
        }
      }
    }
    Task { [weak self] in
      guard let self else { return }
      for await deviceId in deviceSelector.activeDeviceStream() {
        self.hasActiveDevice = deviceId != nil
        self.note(deviceId == nil ? "Aucune paire de lunettes active" : "Lunettes actives détectées")
        if deviceId != nil, self.handsFreeWanted, self.inputs == nil {
          self.scheduleReconnect(after: 1)
        }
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
    stopHandsFree()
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
    guard components?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true else {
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

  // MARK: - Hands-free: the glasses' capture button

  /// Keeps a session open with the glasses and listens to their capture button.
  func startHandsFree() async {
    handsFreeWanted = true
    guard isRegistered else {
      setButton("en attente : connecte d'abord tes lunettes", ready: false)
      return
    }
    if inputs != nil, buttonReady { return }
    setButton("connexion aux lunettes…", ready: false)
    do {
      try await ensureSession()
      attachInputsIfNeeded()
      reconnectDelay = 3
    } catch {
      setButton("lunettes injoignables, nouvel essai bientôt", ready: false)
      note("Mains libres : \(error.localizedDescription)")
      scheduleReconnect(after: reconnectDelay)
      reconnectDelay = min(reconnectDelay * 2, 60)
    }
  }

  func stopHandsFree() {
    handsFreeWanted = false
    reconnectTask?.cancel()
    reconnectTask = nil
    detachInputs()
    setButton("désactivé", ready: false)
  }

  private func scheduleReconnect(after seconds: Double) {
    guard handsFreeWanted, reconnectTask == nil else { return }
    reconnectTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard let self, !Task.isCancelled else { return }
      self.reconnectTask = nil
      guard self.handsFreeWanted, !self.photoInProgress else { return }
      await self.startHandsFree()
    }
  }

  private func setButton(_ text: String, ready: Bool) {
    if buttonStatus != text { note("Bouton des lunettes : \(text)") }
    buttonStatus = text
    buttonReady = ready
  }

  private func attachInputsIfNeeded() {
    guard inputs == nil, let session, session.state == .started else { return }
    // Only the capture button: the touchpad keeps controlling music and calls as usual.
    let configuration = InputsConfiguration(sources: [.captureButton], consumeBack: false)
    let attached: Inputs?
    do {
      attached = try session.addInputs(configuration: configuration)
    } catch {
      setButton("refusé par les lunettes (\(String(describing: error)))", ready: false)
      return
    }
    guard let newInputs = attached else {
      setButton("non disponible sur ces lunettes", ready: false)
      return
    }
    inputs = newInputs
    inputsWasActive = false
    setButton("activation…", ready: false)
    inputsDrain = Task { [weak self] in
      for await event in newInputs.events {
        await self?.receive(event)
      }
    }
    newInputs.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleInputsState(state) }
    }.store(in: inputsTokens)
    newInputs.errorPublisher.listen { [weak self] error in
      let text = error.description
      Task { @MainActor in
        self?.setButton("erreur : \(text)", ready: false)
      }
    }.store(in: inputsTokens)
    if newInputs.state == .active { handleInputsState(.active) }
  }

  private func handleInputsState(_ state: InputsState) {
    switch state {
    case .active:
      inputsWasActive = true
      setButton("prêt : appuie sur le bouton photo des lunettes", ready: true)
    case .inactive:
      // A photo takes the button away; once it was listening, attach it again.
      guard inputsWasActive else { return }
      setButton("réactivation…", ready: false)
      if !photoInProgress { reviveInputs() }
    default:
      break
    }
  }

  private func receive(_ event: InputEvent) {
    switch event {
    case let .capture(press, source, _):
      note("Bouton photo : \(press) (\(source))")
      guard press == .shortPress else { return }
      onCaptureButton?()
    default:
      note("Autre geste ignoré : \(event)")
    }
  }

  private func detachInputs() {
    inputsDrain?.cancel()
    inputsDrain = nil
    inputsTokens.clear()
    if inputs != nil { try? session?.removeInputs() }
    inputs = nil
    inputsWasActive = false
  }

  private func reviveInputs() {
    guard handsFreeWanted else { return }
    detachInputs()
    attachInputsIfNeeded()
  }

  // MARK: - Photo

  /// Takes one JPEG photo with the glasses' camera and returns its bytes.
  func takePhoto() async throws -> Data {
    guard isRegistered else {
      throw GlassesError.message("L'app n'est pas encore connectée à tes lunettes. Appuie sur « Connecter mes lunettes ».")
    }
    photoInProgress = true
    defer { photoInProgress = false }
    try await ensureSession()
    try await ensureCameraPermission()
    do {
      let data = try await captureStill()
      await afterPhoto()
      return data
    } catch {
      await afterPhoto()
      throw error
    }
  }

  /// Frees the camera (battery, heat) and gives the capture button back.
  private func afterPhoto() async {
    await releaseCamera()
    if handsFreeWanted, session?.state == .started {
      try? await Task.sleep(for: .milliseconds(500))
      if inputs?.state != .active { reviveInputs() }
    }
  }

  private func captureStill() async throws -> Data {
    try await startCameraWithRetry()
    guard let camera else {
      throw GlassesError.message("La caméra des lunettes n'est pas prête.")
    }
    // Best quality: a real still photo, sent over Bluetooth.
    do {
      return try await captureHighQuality(on: camera)
    } catch {
      note("Photo haute qualité impossible (\(error.localizedDescription)), on prend une image du flux vidéo")
    }
    // Fallback: a frame from the video stream.
    camera.photo.stop()
    if streamState != .streaming {
      streamStopIntended = false
      camera.stream.start()
      try await waitUntil(seconds: 15, failure: "La caméra des lunettes n'a pas redémarré.") {
        self.streamState == .streaming || self.streamState == .stopped
      }
    }
    guard streamState == .streaming else {
      throw GlassesError.message("La caméra des lunettes n'a pas pu prendre la photo.")
    }
    return try await capture(on: camera.stream)
  }

  private func captureHighQuality(on camera: MWDATCamera.Camera) async throws -> Data {
    let photo = camera.photo
    photoState = .stopped
    photo.statePublisher.listen { [weak self] state in
      Task { @MainActor in
        self?.photoState = state
        self?.note("Photo : \(state)")
      }
    }.store(in: photoTokens)
    photo.photoDataPublisher.listen { [weak self] data in
      let bytes = data.imageData
      Task { @MainActor in self?.deliverPhoto(bytes) }
    }.store(in: photoTokens)
    photo.errorPublisher.listen { [weak self] error in
      let text = Self.describe(error)
      Task { @MainActor in
        self?.note("Erreur photo : \(text)")
        self?.failPendingPhoto(text)
      }
    }.store(in: photoTokens)

    photo.start()
    try await waitUntil(seconds: 10, failure: "l'appareil photo n'a pas démarré") { self.photoState == .started }
    // Stills and video compete for the sensor: put the video down first.
    streamStopIntended = true
    camera.stream.stop()
    try? await waitUntil(seconds: 3, failure: "") { self.streamState == .stopped }
    try? await Task.sleep(for: .milliseconds(200))

    return try await withCheckedThrowingContinuation { continuation in
      pendingPhoto = continuation
      let id = UUID()
      pendingPhotoID = id
      photo.capturePhoto(resolution: .large, quality: .high)
      note("Photo demandée")
      Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(25))
        guard self?.pendingPhotoID == id else { return }
        self?.failPendingPhoto("la photo n'est pas arrivée à temps")
      }
    }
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
    pendingPhotoID = UUID()
    continuation.resume(throwing: GlassesError.message(message))
  }

  private func deliverPhoto(_ data: Data) {
    guard let continuation = pendingPhoto else { return }
    pendingPhoto = nil
    pendingPhotoID = UUID()
    note("Photo reçue (\(data.count / 1024) Ko)")
    continuation.resume(returning: data)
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
          let text = String(describing: error)
          Task { @MainActor in
            self?.lastSessionError = text
            self?.note("Erreur de session : \(text)")
          }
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
    note("Session : \(state)")
    if state == .stopped {
      streamTokens.clear()
      photoTokens.clear()
      camera = nil
      streamState = .stopped
      failPendingPhoto("La connexion aux lunettes a été coupée.")
      inputsDrain?.cancel()
      inputsDrain = nil
      inputsTokens.clear()
      inputs = nil
      inputsWasActive = false
      cleanupSession()
      if handsFreeWanted {
        setButton("lunettes déconnectées, reconnexion…", ready: false)
        scheduleReconnect(after: reconnectDelay)
      }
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

  private func startCameraWithRetry() async throws {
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
      attachInputsIfNeeded()
    }
  }

  /// Attaches the camera and starts its video stream, which is what powers the sensor up.
  private func attachAndStartCamera() async throws {
    guard let session, session.state == .started else {
      throw GlassesError.message("La session avec les lunettes n'est pas active.")
    }
    let config = StreamConfiguration(
      videoCodec: VideoCodec.hvc1,
      resolution: StreamingResolution.low,
      frameRate: 15
    )
    guard let newCamera = try session.addCamera(config: config) else {
      throw GlassesError.message("Impossible d'ouvrir la caméra des lunettes.")
    }
    camera = newCamera
    cameraState = newCamera.state
    streamStopIntended = false
    lastStreamError = nil
    newCamera.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.cameraState = state }
    }.store(in: streamTokens)
    let stream = newCamera.stream
    stream.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleStreamState(state) }
    }.store(in: streamTokens)
    stream.photoDataPublisher.listen { [weak self] photo in
      let bytes = photo.data
      Task { @MainActor in self?.deliverPhoto(bytes) }
    }.store(in: streamTokens)
    stream.errorPublisher.listen { [weak self] error in
      let text = Self.describe(error)
      Task { @MainActor in
        self?.lastStreamError = text
        self?.note("Erreur caméra : \(text) [\(String(describing: error))]")
        self?.failPendingPhoto(text)
      }
    }.store(in: streamTokens)

    streamState = .starting
    stream.start()
    note("Caméra demandée")
    try await waitUntil(seconds: 20, failure: "La caméra des lunettes n'a pas démarré. Réessaie.") {
      self.streamState == .streaming || self.streamState == .stopped
    }
    guard streamState == .streaming else {
      let reason = lastStreamError ?? "la caméra des lunettes n'a pas démarré"
      throw GlassesError.message(reason)
    }
    note("Caméra prête")
  }

  private var lastStreamError: String?

  /// Stops and detaches the camera, if any, and waits briefly for the SDK to confirm.
  private func releaseCamera() async {
    guard let activeCamera = camera else { return }
    activeCamera.photo.stop()
    streamStopIntended = true
    activeCamera.stop()
    try? await waitUntil(seconds: 5, failure: "") {
      self.cameraState == .stopped && self.streamState == .stopped
    }
    streamTokens.clear()
    photoTokens.clear()
    camera = nil
    streamState = .stopped
    cameraState = .stopped
    photoState = .stopped
  }

  /// Ends the device session completely so the next attempt starts clean.
  private func resetSession() async {
    guard let current = session else { return }
    detachInputs()
    current.stop()
    try? await waitUntil(seconds: 8, failure: "") { self.session == nil || self.sessionState == .stopped }
    cleanupSession()
    sessionState = .idle
  }

  private func handleStreamState(_ state: StreamState) {
    streamState = state
    note("Flux caméra : \(state)")
    if state == .stopped, !streamStopIntended {
      failPendingPhoto(lastStreamError ?? "La caméra s'est arrêtée avant la photo.")
    }
  }

  // MARK: - Helpers

  nonisolated static func describe(_ error: StreamError) -> String {
    switch error {
    case .deviceNotConnected, .deviceNotFound:
      return "Le téléphone n'a pas pu rejoindre le Wi-Fi des lunettes. Autorise « Réseau local » pour Lunettes Claude dans les Réglages de l'iPhone, et accepte de rejoindre le Wi-Fi des lunettes si on te le demande."
    case .permissionDenied:
      return "L'accès à la caméra des lunettes est refusé dans l'app Meta AI."
    case .hingesClosed:
      return "Les branches des lunettes sont repliées : déplie-les et mets-les."
    case .thermalHot:
      return "Les lunettes sont trop chaudes, attends quelques minutes."
    case .batteryLow:
      return "La batterie des lunettes est trop faible."
    case .peakPowerLimit:
      return "Les lunettes manquent de puissance (batterie), réessaie plus tard."
    case .timeout:
      return "Les lunettes ont mis trop de temps à répondre. Réessaie."
    default:
      return "Erreur de la caméra des lunettes (\(error.description))."
    }
  }

  nonisolated static func describe(_ error: PhotoError) -> String {
    switch error {
    case .busy: return "l'appareil photo des lunettes est occupé"
    case .permissionDenied: return "accès à la caméra refusé dans l'app Meta AI"
    case .deviceHealthCritical: return "lunettes trop chaudes ou batterie trop faible"
    case .deviceDisconnected: return "lunettes déconnectées"
    case let .captureFailure(underlying), let .sessionSetupFailed(underlying):
      return "\(error.description)\(underlying.map { " (\($0))" } ?? "")"
    default: return error.description
    }
  }

  private func waitUntil(seconds: Double, failure: String, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
      if Date() > deadline { throw GlassesError.message(failure) }
      try await Task.sleep(for: .milliseconds(100))
    }
  }
}
