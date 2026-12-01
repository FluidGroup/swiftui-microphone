import AVFAudio
import Combine
import Foundation
import os
import SwiftUI

/// Hosts microphone controls without drawing any UI or requesting access until a recording starts.
public struct Microphone<Content: View>: View {

  @Environment(\.scenePhase) private var scenePhase
  @State private var session = RecordingSession()

  private let format: MicrophoneFormat
  private let maximumDuration: TimeInterval?
  private let meteringInterval: TimeInterval?
  private let interruptionBehavior: MicrophoneInterruptionBehavior
  private let enablesInputSelection: Bool
  private let content: (MicrophoneProxy) -> Content
  private var capture: (@MainActor (MicrophoneRecording) async -> Void)?

  public init(
    format: MicrophoneFormat = .wav,
    maximumDuration: TimeInterval? = nil,
    meteringInterval: TimeInterval? = nil,
    interruptionBehavior: MicrophoneInterruptionBehavior = .cancel,
    enablesInputSelection: Bool = false,
    @ViewBuilder content: @escaping (MicrophoneProxy) -> Content
  ) {
    self.format = format
    self.maximumDuration = maximumDuration
    self.meteringInterval = meteringInterval
    self.interruptionBehavior = interruptionBehavior
    self.enablesInputSelection = enablesInputSelection
    self.content = content
  }

  /// Enables new recordings. A recording already in progress keeps its original completion action.
  public func onAudioCapture(
    isEnabled: Bool = true,
    perform action: @escaping @MainActor (MicrophoneRecording) async -> Void
  ) -> Self {
    var microphone = self
    if isEnabled {
      microphone.capture = action
    } else {
      microphone.capture = nil
    }
    return microphone
  }

  public var body: some View {
    baseContent
      #if os(iOS)
      .task(id: enablesInputSelection) {
        guard enablesInputSelection else {
          return
        }
        await session.refreshAudioInputs(format: format, reportingErrors: false)
      }
      .modifier(
        AvailableInputsChangeModifier(
          isEnabled: enablesInputSelection,
          onChange: {
            session.scheduleAudioInputRefresh(
              format: format,
              reportingErrors: session.status == .recording
            )
          }
        )
      )
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { note in
        guard enablesInputSelection else {
          return
        }
        if let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
          AVAudioSession.RouteChangeReason(rawValue: rawReason) == .categoryChange
        {
          return
        }
        session.scheduleAudioInputRefresh(
          format: format,
          reportingErrors: session.status == .recording
        )
      }
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
        if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
          session.interrupt()
        }
      }
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
        session.interrupt()
      }
      #endif
  }

  private var baseContent: some View {
    ZStack {
      content(
        .init(
          session: session,
          format: format,
          maximumDuration: maximumDuration,
          meteringInterval: meteringInterval,
          interruptionBehavior: interruptionBehavior,
          enablesInputSelection: enablesInputSelection,
          capture: capture
        )
      )
    }
    .onAppear { session.isVisible = true }
    .onDisappear {
      session.disappear()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background {
        if interruptionBehavior == .finish && session.status == .recording {
          session.stop()
        } else {
          session.cancel()
        }
      }
    }
  }

}

/// Read and operate the microphone inside the `Microphone` that supplied this proxy.
@MainActor
public struct MicrophoneProxy {

  let session: RecordingSession
  let format: MicrophoneFormat
  let maximumDuration: TimeInterval?
  let meteringInterval: TimeInterval?
  let interruptionBehavior: MicrophoneInterruptionBehavior
  let enablesInputSelection: Bool
  let capture: (@MainActor (MicrophoneRecording) async -> Void)?

  init(
    session: RecordingSession,
    format: MicrophoneFormat = .wav,
    maximumDuration: TimeInterval? = nil,
    meteringInterval: TimeInterval? = nil,
    interruptionBehavior: MicrophoneInterruptionBehavior = .cancel,
    enablesInputSelection: Bool = false,
    capture: (@MainActor (MicrophoneRecording) async -> Void)?
  ) {
    self.session = session
    self.format = format
    self.maximumDuration = maximumDuration
    self.meteringInterval = meteringInterval
    self.interruptionBehavior = interruptionBehavior
    self.enablesInputSelection = enablesInputSelection
    self.capture = capture
  }

  public var status: MicrophoneStatus {
    session.status
  }

  public var canStartRecording: Bool {
    session.isVisible && capture != nil && status != .requestingPermission && status != .recording
  }

  public var meter: MicrophoneMeter {
    session.meter
  }

  public var availableInputs: [MicrophoneInput] {
    session.availableInputs
  }

  public var inputSelection: MicrophoneInputSelection {
    session.inputSelection
  }

  public var resolvedInput: MicrophoneInput? {
    session.resolvedInput
  }

  public var channelMode: MicrophoneChannelMode {
    session.channelMode
  }

  public var availableChannelModes: [MicrophoneChannelMode] {
    session.availableChannelModes(for: format)
  }

  public func startRecording() {
    guard canStartRecording, let capture else {
      return
    }
    session.start(
      format: format,
      maximumDuration: maximumDuration,
      meteringInterval: meteringInterval,
      interruptionBehavior: interruptionBehavior,
      enablesInputSelection: enablesInputSelection,
      receive: capture
    )
  }

  public func stopRecording() {
    session.stop()
  }

  public func cancelRecording() {
    session.cancel()
  }

  public func selectInput(_ selection: MicrophoneInputSelection) {
    session.selectInput(selection, format: format)
  }

  public func selectChannelMode(_ mode: MicrophoneChannelMode) {
    session.selectChannelMode(mode, format: format)
  }

}

public enum MicrophoneStatus: Equatable, Sendable {

  case idle
  case requestingPermission
  case recording
  case accessDenied
  case failed(String)

}

/// Retain the recording while reading its audio file, or copy/move it to keep it.
public final class MicrophoneRecording: Sendable {

  public let url: URL
  public let duration: TimeInterval
  public let meterSamples: [MicrophoneMeterSample]

  private let ownsFile = OSAllocatedUnfairLock(initialState: true)

  init(
    url: URL,
    duration: TimeInterval = 0,
    meterSamples: [MicrophoneMeterSample] = []
  ) {
    self.url = url
    self.duration = duration
    self.meterSamples = meterSamples
  }

  func relinquishOwnership() {
    ownsFile.withLock { $0 = false }
  }

  deinit {
    let shouldDelete = ownsFile.withLock { $0 }
    if shouldDelete {
      try? FileManager.default.removeItem(at: url)
    }
  }

}

#if os(iOS)
private struct AvailableInputsChangeModifier: ViewModifier {

  let isEnabled: Bool
  let onChange: @MainActor () -> Void

  func body(content: Content) -> some View {
    if #available(iOS 26.0, *) {
      content.onReceive(
        NotificationCenter.default.publisher(for: AVAudioSession.availableInputsChangeNotification)
      ) { _ in
        guard isEnabled else {
          return
        }
        onChange()
      }
    } else {
      content
    }
  }

}
#endif
