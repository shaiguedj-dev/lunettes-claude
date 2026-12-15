import AVFoundation
import Foundation
import Speech

/// Reads answers aloud (through the glasses' speakers when they are the audio output)
/// and turns a spoken question into text.
@MainActor
final class VoiceIO: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
  @Published private(set) var isSpeaking = false
  @Published private(set) var isListening = false
  @Published private(set) var partialTranscript = ""

  private let synthesizer = AVSpeechSynthesizer()
  private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR"))
  private let audioEngine = AVAudioEngine()
  private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
  private var recognitionTask: SFSpeechRecognitionTask?

  override init() {
    super.init()
    synthesizer.delegate = self
  }

  // MARK: - Speaking

  func speak(_ text: String) {
    stopListening()
    let session = AVAudioSession.sharedInstance()
    // A2DP playback gives good quality in the glasses' open-ear speakers.
    try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
    try? session.setActive(true)
    synthesizer.stopSpeaking(at: .immediate)
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = AVSpeechSynthesisVoice(language: "fr-FR")
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate
    isSpeaking = true
    synthesizer.speak(utterance)
  }

  func stopSpeaking() {
    synthesizer.stopSpeaking(at: .immediate)
    isSpeaking = false
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    Task { @MainActor in
      self.isSpeaking = false
      // Stop ducking other apps' audio once the answer is read (unless more is queued).
      if !self.synthesizer.isSpeaking, !self.isListening { BackgroundKeepAlive.restoreAmbientSession() }
    }
  }

  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    Task { @MainActor in self.isSpeaking = false }
  }

  // MARK: - Listening

  func requestPermissions() async -> Bool {
    let speech = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
    }
    let mic = await AVAudioApplication.requestRecordPermission()
    return speech && mic
  }

  /// Starts listening. Call `stopListening()` to get the final text.
  func startListening() throws {
    guard let recognizer, recognizer.isAvailable else {
      throw GlassesError.message("La reconnaissance vocale en français n'est pas disponible.")
    }
    stopSpeaking()
    stopListening()
    partialTranscript = ""

    let session = AVAudioSession.sharedInstance()
    // HFP lets iOS use the glasses' microphones when they are connected.
    try session.setCategory(.playAndRecord, mode: .measurement, options: [.allowBluetooth, .defaultToSpeaker])
    try session.setActive(true, options: .notifyOthersOnDeactivation)

    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    recognitionRequest = request

    let input = audioEngine.inputNode
    let format = input.outputFormat(forBus: 0)
    input.removeTap(onBus: 0)
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      request.append(buffer)
    }
    audioEngine.prepare()
    try audioEngine.start()
    isListening = true

    recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, _ in
      guard let text = result?.bestTranscription.formattedString else { return }
      Task { @MainActor in self?.partialTranscript = text }
    }
  }

  /// Stops listening and returns what was understood.
  @discardableResult
  func stopListening() -> String {
    guard isListening else { return partialTranscript }
    audioEngine.stop()
    audioEngine.inputNode.removeTap(onBus: 0)
    recognitionRequest?.endAudio()
    recognitionTask?.finish()
    recognitionRequest = nil
    recognitionTask = nil
    isListening = false
    BackgroundKeepAlive.restoreAmbientSession()
    return partialTranscript
  }
}
