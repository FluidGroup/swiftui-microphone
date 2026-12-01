import AVFAudio
import Foundation
import Observation

/// Output encoding for a `Microphone` recording.
public struct MicrophoneFormat: Equatable, Sendable {

  private enum Storage: Equatable, Sendable {
    case wav
    case aac(sampleRate: Double)
  }

  private let storage: Storage

  /// Mono 16 kHz, 16-bit Linear PCM WAV (`.wav`).
  public static let wav = Self(storage: .wav)

  /// MPEG-4 AAC (`.m4a`).
  public static func aac(sampleRate: Double = 44_100) -> Self {
    Self(storage: .aac(sampleRate: sampleRate))
  }

  var fileExtension: String {
    switch storage {
    case .wav:
      return "wav"
    case .aac:
      return "m4a"
    }
  }

  var supportsStereo: Bool {
    switch storage {
    case .wav:
      return false
    case .aac:
      return true
    }
  }

  func recorderSettings(channelCount: Int) -> [String: Any] {
    switch storage {
    case .wav:
      return [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false,
        AVLinearPCMIsBigEndianKey: false,
      ]
    case .aac(let sampleRate):
      return [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: max(1, channelCount),
        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
      ]
    }
  }

}

/// Controls what happens to an active take when the system interrupts audio.
public enum MicrophoneInterruptionBehavior: Equatable, Sendable {

  /// Discards the unfinished take and moves status to `.failed`.
  case cancel

  /// Stops and delivers the audio captured before the interruption.
  case finish

}

/// One metered measurement taken while recording.
public struct MicrophoneMeterSample: Equatable, Sendable {

  /// Decibel level treated as silence when computing `normalizedLevel`.
  public static let silenceFloor: Float = -50

  /// Loudest active channel average power in decibels (`-160...0`).
  public let averagePower: Float

  /// Perceptual loudness in `0...1`, linear in decibels above `silenceFloor`.
  public let normalizedLevel: Float

  /// Elapsed recording duration in seconds at the time of measurement.
  public let duration: TimeInterval

  /// Wall-clock timestamp of the measurement.
  public let date: Date

  public init(
    averagePower: Float,
    duration: TimeInterval,
    date: Date
  ) {
    self.averagePower = averagePower
    self.normalizedLevel = Self.normalizedLevel(fromDecibels: averagePower)
    self.duration = duration
    self.date = date
  }

  /// Maps average power in decibels to a perceptual `0...1` value.
  public static func normalizedLevel(fromDecibels decibels: Float) -> Float {
    guard decibels.isFinite else {
      return 0
    }
    let clamped = max(decibels, silenceFloor)
    return (clamped - silenceFloor) / -silenceFloor
  }

}

/// Isolates high-frequency duration and level updates from unrelated `Microphone` controls.
@MainActor @Observable
public final class MicrophoneMeter {

  public private(set) var duration: TimeInterval = 0
  public private(set) var latestSample: MicrophoneMeterSample?

  init() {}

  func reset() {
    duration = 0
    latestSample = nil
  }

  func record(_ sample: MicrophoneMeterSample) {
    duration = sample.duration
    latestSample = sample
  }

  func setFinalDuration(_ duration: TimeInterval) {
    self.duration = duration
    latestSample = nil
  }

}
