import AVFAudio
import Foundation

/// A recording input reported by the system audio session.
public struct MicrophoneInput: Identifiable, Equatable, Hashable, Sendable {

  /// Broad connection class used by automatic input selection.
  public enum Kind: Equatable, Hashable, Sendable {
    case builtIn
    case wired
    case wireless
    case other
  }

  /// Stable system port identifier.
  public let id: String

  /// System-provided device name.
  public let name: String

  /// Connection class used for automatic preference and fallback.
  public let kind: Kind

  /// Channel modes this microphone can record, with `.mono` always first.
  public let supportedChannelModes: [MicrophoneChannelMode]

  public init(
    id: String,
    name: String,
    kind: Kind,
    supportedChannelModes: [MicrophoneChannelMode] = [.mono]
  ) {
    self.id = id
    self.name = name
    self.kind = kind
    self.supportedChannelModes = supportedChannelModes
  }

}

/// Transient microphone preference for a `Microphone` view.
public enum MicrophoneInputSelection: Equatable, Hashable, Sendable {

  /// Prefers a connected wireless microphone, then the current route, then built-in.
  case automatic

  /// Requests one available input by its stable identifier.
  case input(id: MicrophoneInput.ID)

}

/// Channel layout requested for a recording take.
public enum MicrophoneChannelMode: Equatable, Hashable, Sendable {

  case mono
  case stereoFront
  case stereoBack

  public var channelCount: Int {
    switch self {
    case .mono:
      return 1
    case .stereoFront, .stereoBack:
      return 2
    }
  }

}

enum MicrophoneInputSelectionPolicy {

  static func resolvedInput(
    for selection: MicrophoneInputSelection,
    availableInputs: [MicrophoneInput],
    currentInputID: MicrophoneInput.ID?
  ) -> MicrophoneInput? {
    switch selection {
    case .automatic:
      return automaticInput(
        availableInputs: availableInputs,
        currentInputID: currentInputID
      )
    case .input(let id):
      return availableInputs.first { $0.id == id }
        ?? automaticInput(
          availableInputs: availableInputs,
          currentInputID: currentInputID
        )
    }
  }

  private static func automaticInput(
    availableInputs: [MicrophoneInput],
    currentInputID: MicrophoneInput.ID?
  ) -> MicrophoneInput? {
    let currentInput = availableInputs.first { $0.id == currentInputID }

    if currentInput?.kind == .wireless {
      return currentInput
    }
    if let wirelessInput = availableInputs.first(where: { $0.kind == .wireless }) {
      return wirelessInput
    }
    if let currentInput {
      return currentInput
    }
    return availableInputs.first(where: { $0.kind == .builtIn })
      ?? availableInputs.first
  }

}

enum MicrophoneChannelModePolicy {

  static func effectiveMode(
    for selection: MicrophoneChannelMode,
    supportedModes: [MicrophoneChannelMode]
  ) -> MicrophoneChannelMode {
    supportedModes.contains(selection) ? selection : .mono
  }

}

struct MicrophoneInputRouteConfirmationPolicy: Sendable {

  enum Decision: Sendable, Equatable {
    case confirmed
    case retry
    case timedOut
  }

  let maximumAttempts: Int

  init(maximumAttempts: Int) {
    precondition(maximumAttempts > 0)
    self.maximumAttempts = maximumAttempts
  }

  func decision(
    requestedInputID: MicrophoneInput.ID,
    activeInputIDs: [MicrophoneInput.ID],
    attemptIndex: Int
  ) -> Decision {
    precondition((0..<maximumAttempts).contains(attemptIndex))

    if activeInputIDs.contains(requestedInputID) {
      return .confirmed
    }
    if attemptIndex + 1 < maximumAttempts {
      return .retry
    }
    return .timedOut
  }

}

#if os(iOS)
extension MicrophoneInput {

  init(port: AVAudioSessionPortDescription) {
    self.init(
      id: port.uid,
      name: port.portName,
      kind: Self.kind(for: port.portType),
      supportedChannelModes: Self.supportedChannelModes(for: port)
    )
  }

  private static func supportedChannelModes(
    for port: AVAudioSessionPortDescription
  ) -> [MicrophoneChannelMode] {
    var modes: [MicrophoneChannelMode] = [.mono]
    for dataSource in port.dataSources ?? [] {
      guard dataSource.supportedPolarPatterns?.contains(.stereo) == true else {
        continue
      }
      if dataSource.orientation == .front, !modes.contains(.stereoFront) {
        modes.append(.stereoFront)
      }
      if dataSource.orientation == .back, !modes.contains(.stereoBack) {
        modes.append(.stereoBack)
      }
    }
    return modes
  }

  private static func kind(for portType: AVAudioSession.Port) -> Kind {
    switch portType {
    case .builtInMic:
      return .builtIn
    case .bluetoothHFP, .bluetoothLE:
      return .wireless
    case .headsetMic, .lineIn, .usbAudio:
      return .wired
    default:
      return .other
    }
  }

}

extension MicrophoneChannelMode {

  var dataSourceOrientation: AVAudioSession.Orientation? {
    switch self {
    case .mono:
      return nil
    case .stereoFront:
      return .front
    case .stereoBack:
      return .back
    }
  }

}
#endif
