import AVFoundation
import Foundation
import UIKit

/// Keeps the app running when the iPhone is locked in a pocket, so the glasses' capture
/// button keeps working. iOS lets an app with the "audio" background mode stay awake while
/// it plays audio: this plays an inaudible, silent loop, mixed with other apps' audio
/// (music, podcasts keep playing normally).
@MainActor
final class BackgroundKeepAlive {
  private var player: AVAudioPlayer?
  private(set) var isEnabled = false
  var log: ((String) -> Void)?

  init() {
    let center = NotificationCenter.default
    center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
      let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap { AVAudioSession.InterruptionType(rawValue: $0) }
      MainActor.assumeIsolated {
        if type == .ended {
          self?.log?("Arrière-plan : reprise après une interruption (appel, Siri…)")
          self?.ensureRunning()
        }
      }
    }
    center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.player = nil
        self?.ensureRunning()
      }
    }
    center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.ensureRunning() }
    }
    center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated { self?.ensureRunning() }
    }
  }

  func enable() {
    isEnabled = true
    ensureRunning()
  }

  func disable() {
    isEnabled = false
    player?.stop()
    player = nil
  }

  /// The resting audio setup: playback mixed with other apps, nothing ducked.
  static func restoreAmbientSession() {
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
    try? session.setActive(true)
  }

  func ensureRunning() {
    guard isEnabled else { return }
    if let player, player.isPlaying { return }
    // While a question is being recorded, don't touch the audio setup: just resume the loop.
    if AVAudioSession.sharedInstance().category != .playAndRecord {
      Self.restoreAmbientSession()
    }
    if player == nil {
      player = try? AVAudioPlayer(data: Self.silentWAV)
      player?.numberOfLoops = -1
      player?.volume = 0.01
    }
    if player?.play() == true {
      log?("Arrière-plan : l'app reste éveillée (écran verrouillé OK)")
    } else {
      log?("Arrière-plan : impossible de démarrer l'audio silencieux")
    }
  }

  /// One second of silence, 8 kHz mono 16-bit PCM, as a WAV file in memory.
  private static let silentWAV: Data = {
    let sampleRate: UInt32 = 8000
    let samples = Data(count: Int(sampleRate) * 2)
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
      var little = value.littleEndian
      withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: Array("RIFF".utf8))
    append(UInt32(36 + samples.count))
    data.append(contentsOf: Array("WAVEfmt ".utf8))
    append(UInt32(16))
    append(UInt16(1))  // PCM
    append(UInt16(1))  // mono
    append(sampleRate)
    append(sampleRate * 2)  // byte rate
    append(UInt16(2))  // block align
    append(UInt16(16))  // bits per sample
    data.append(contentsOf: Array("data".utf8))
    append(UInt32(samples.count))
    data.append(samples)
    return data
  }()
}
