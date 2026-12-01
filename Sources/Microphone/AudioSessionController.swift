import AVFAudio
import Dispatch
import Foundation

struct AudioMeterReading: Sendable, Equatable {
  let averagePower: Float
  let duration: TimeInterval
}

struct AudioRecordingStartResult: Sendable {
  let recorder: AVAudioRecorder

  #if os(iOS)
  let sessionSnapshot: AudioSessionSnapshot
  let channelMode: MicrophoneChannelMode
  let previousCategory: SavedAudioSessionCategory?
  #endif
}

enum AudioSessionControllerError: LocalizedError, Sendable {
  case noRecordingInputAvailable
  case recorderDidNotStart

  var errorDescription: String? {
    switch self {
    case .noRecordingInputAvailable:
      return "No recording input is currently available."
    case .recorderDidNotStart:
      return "The microphone could not start recording."
    }
  }
}

#if os(iOS)
struct AudioSessionSnapshot: Sendable, Equatable {
  let availableInputs: [MicrophoneInput]
  let selection: MicrophoneInputSelection
  let resolvedInput: MicrophoneInput?
  let previousCategory: SavedAudioSessionCategory?

  init(
    availableInputs: [MicrophoneInput],
    selection: MicrophoneInputSelection,
    resolvedInput: MicrophoneInput?,
    previousCategory: SavedAudioSessionCategory? = nil
  ) {
    self.availableInputs = availableInputs
    self.selection = selection
    self.resolvedInput = resolvedInput
    self.previousCategory = previousCategory
  }
}

private struct AudioInputRouteRequest: Sendable {
  let availableInputs: [MicrophoneInput]
  let selection: MicrophoneInputSelection
  let requestedInput: MicrophoneInput?

  func snapshot(
    resolvedInput: MicrophoneInput?,
    previousCategory: SavedAudioSessionCategory? = nil
  ) -> AudioSessionSnapshot {
    AudioSessionSnapshot(
      availableInputs: availableInputs,
      selection: selection,
      resolvedInput: resolvedInput,
      previousCategory: previousCategory
    )
  }
}

struct SavedAudioSessionCategory: Sendable, Equatable {
  let category: AVAudioSession.Category
  let mode: AVAudioSession.Mode
  let policy: AVAudioSession.RouteSharingPolicy
  let options: AVAudioSession.CategoryOptions
}
#endif

/// Serializes potentially blocking `AVAudioSession` and `AVAudioRecorder` calls off `MainActor`.
final class AudioSessionController: Sendable {

  private static let queue = DispatchQueue(
    label: "app.fluidgroup.microphone.session",
    qos: .userInitiated
  )

  #if os(iOS)
  private static let routeConfirmationPolicy = MicrophoneInputRouteConfirmationPolicy(
    maximumAttempts: 30
  )
  private static let routeConfirmationInterval: Duration = .milliseconds(50)
  private static let stereoInputConfirmationAttempts = 10

  func refresh(
    selection: MicrophoneInputSelection,
    applyingPreferredInput: Bool
  ) async throws -> AudioSessionSnapshot {
    try await perform {
      let session = AVAudioSession.sharedInstance()
      let previous = try Self.configureForRecordingIfNeeded(
        session,
        enablesInputSelection: true
      )
      let request = Self.makeInputRouteRequest(from: session, selection: selection)
      if applyingPreferredInput {
        Self.applyPreferredInput(request, to: session, forceRequest: false)
      }
      let resolvedInput =
        applyingPreferredInput
        ? Self.currentInput(from: request, session: session)
        : request.requestedInput
      return request.snapshot(
        resolvedInput: resolvedInput,
        previousCategory: previous
      )
    }
  }

  func startRecording(
    fileURL: URL,
    format: MicrophoneFormat,
    maximumDuration: TimeInterval?,
    meteringEnabled: Bool,
    enablesInputSelection: Bool,
    selection: MicrophoneInputSelection,
    channelMode: MicrophoneChannelMode,
    inputOrientation: AVAudioSession.StereoOrientation,
    delegate: RecordingSession
  ) async throws -> AudioRecordingStartResult {
    let setup = try await perform {
      let session = AVAudioSession.sharedInstance()
      var previous: SavedAudioSessionCategory?
      var didActivateSession = false

      do {
        previous = try Self.configureForRecordingIfNeeded(
          session,
          enablesInputSelection: enablesInputSelection
        )
        try session.setActive(true)
        didActivateSession = true

        if enablesInputSelection {
          let request = Self.makeInputRouteRequest(from: session, selection: selection)
          guard request.requestedInput != nil else {
            throw AudioSessionControllerError.noRecordingInputAvailable
          }
          Self.applyPreferredInput(request, to: session, forceRequest: true)
          return (previous, Optional(request))
        } else {
          return (previous, Optional<AudioInputRouteRequest>.none)
        }
      } catch {
        if didActivateSession {
          Self.deactivate(
            session,
            resetPreferredInput: enablesInputSelection,
            restore: previous
          )
        } else if let previous {
          Self.restoreCategory(previous, on: session)
        }
        throw error
      }
    }

    let previousCategory = setup.0
    let routeRequest = setup.1

    if let routeRequest {
      await waitForRequestedInputRoute(routeRequest)
    }

    var startedRecorder: AVAudioRecorder?
    do {
      var resolvedChannelMode: MicrophoneChannelMode = .mono
      if let routeRequest, format.supportsStereo {
        resolvedChannelMode = try await perform {
          Self.configureChannelMode(
            channelMode,
            on: AVAudioSession.sharedInstance(),
            request: routeRequest,
            inputOrientation: inputOrientation
          )
        }
        if resolvedChannelMode.channelCount == 2 {
          let hasStereoInput = await waitForStereoInputChannels()
          if !hasStereoInput {
            resolvedChannelMode = .mono
          }
        }
      }

      let channelCount = format.supportsStereo ? resolvedChannelMode.channelCount : 1
      let (recorder, snapshot) = try await perform {
        let recorder = try Self.makeRecorder(
          fileURL: fileURL,
          format: format,
          channelCount: channelCount,
          maximumDuration: maximumDuration,
          meteringEnabled: meteringEnabled,
          delegate: delegate
        )
        let snapshot: AudioSessionSnapshot
        if let routeRequest {
          let session = AVAudioSession.sharedInstance()
          snapshot = routeRequest.snapshot(
            resolvedInput: Self.currentInput(from: routeRequest, session: session)
          )
        } else {
          snapshot = AudioSessionSnapshot(
            availableInputs: [],
            selection: selection,
            resolvedInput: nil
          )
        }
        return (recorder, snapshot)
      }
      startedRecorder = recorder

      return AudioRecordingStartResult(
        recorder: recorder,
        sessionSnapshot: snapshot,
        channelMode: resolvedChannelMode,
        previousCategory: previousCategory
      )
    } catch {
      let recorderToStop = startedRecorder
      _ = try? await perform {
        recorderToStop?.delegate = nil
        recorderToStop?.stop()
        Self.deactivate(
          AVAudioSession.sharedInstance(),
          resetPreferredInput: enablesInputSelection,
          restore: previousCategory
        )
      }
      throw error
    }
  }
  #else
  func startRecording(
    fileURL: URL,
    format: MicrophoneFormat,
    maximumDuration: TimeInterval?,
    meteringEnabled: Bool,
    delegate: RecordingSession
  ) async throws -> AudioRecordingStartResult {
    try await perform {
      AudioRecordingStartResult(
        recorder: try Self.makeRecorder(
          fileURL: fileURL,
          format: format,
          channelCount: 1,
          maximumDuration: maximumDuration,
          meteringEnabled: meteringEnabled,
          delegate: delegate
        )
      )
    }
  }
  #endif

  func meter(_ recorder: AVAudioRecorder) async -> AudioMeterReading? {
    try? await perform {
      guard recorder.isRecording else {
        return nil
      }
      recorder.updateMeters()
      let channelCount = max(1, Int(recorder.format.channelCount))
      let averagePower =
        (0..<channelCount)
        .map { recorder.averagePower(forChannel: $0) }
        .max() ?? -160
      return AudioMeterReading(
        averagePower: averagePower,
        duration: recorder.currentTime
      )
    }
  }

  #if os(iOS)
  func stopRecording(
    _ recorder: AVAudioRecorder,
    deactivateSession: Bool,
    resetPreferredInput: Bool = false,
    restore previous: SavedAudioSessionCategory? = nil
  ) async -> TimeInterval {
    (try? await perform {
      let currentTime = recorder.currentTime
      let fileURL = recorder.url
      recorder.delegate = nil
      recorder.stop()
      if deactivateSession {
        Self.deactivate(
          AVAudioSession.sharedInstance(),
          resetPreferredInput: resetPreferredInput,
          restore: previous
        )
      } else if let previous {
        Self.restoreCategory(previous, on: AVAudioSession.sharedInstance())
      }
      return Self.resolvedDuration(currentTime: currentTime, fileURL: fileURL)
    }) ?? 0
  }

  func deactivateSession(
    resetPreferredInput: Bool = false,
    restore previous: SavedAudioSessionCategory? = nil
  ) async {
    _ = try? await perform {
      Self.deactivate(
        AVAudioSession.sharedInstance(),
        resetPreferredInput: resetPreferredInput,
        restore: previous
      )
    }
  }

  func restoreCategory(_ previous: SavedAudioSessionCategory) async {
    _ = try? await perform {
      Self.restoreCategory(previous, on: AVAudioSession.sharedInstance())
    }
  }
  #else
  func stopRecording(
    _ recorder: AVAudioRecorder,
    deactivateSession: Bool
  ) async -> TimeInterval {
    (try? await perform {
      let currentTime = recorder.currentTime
      let fileURL = recorder.url
      recorder.delegate = nil
      recorder.stop()
      return Self.resolvedDuration(currentTime: currentTime, fileURL: fileURL)
    }) ?? 0
  }
  #endif

  private static func resolvedDuration(
    currentTime: TimeInterval,
    fileURL: URL
  ) -> TimeInterval {
    if currentTime > 0 {
      return currentTime
    }
    guard
      let audioFile = try? AVAudioFile(forReading: fileURL),
      audioFile.fileFormat.sampleRate > 0
    else {
      return 0
    }
    return Double(audioFile.length) / audioFile.fileFormat.sampleRate
  }

  private func perform<Output: Sendable>(
    _ operation: @escaping @Sendable () throws -> Output
  ) async throws -> Output {
    try await withCheckedThrowingContinuation { continuation in
      Self.queue.async {
        do {
          continuation.resume(returning: try operation())
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  private static func makeRecorder(
    fileURL: URL,
    format: MicrophoneFormat,
    channelCount: Int,
    maximumDuration: TimeInterval?,
    meteringEnabled: Bool,
    delegate: RecordingSession
  ) throws -> AVAudioRecorder {
    let recorder = try AVAudioRecorder(
      url: fileURL,
      settings: format.recorderSettings(channelCount: channelCount)
    )
    recorder.delegate = delegate
    recorder.isMeteringEnabled = meteringEnabled
    let started = maximumDuration.map { recorder.record(forDuration: $0) } ?? recorder.record()
    guard started else {
      throw AudioSessionControllerError.recorderDidNotStart
    }
    return recorder
  }

  #if os(iOS)
  private func waitForRequestedInputRoute(_ request: AudioInputRouteRequest) async {
    guard let requestedInput = request.requestedInput else {
      return
    }

    for attemptIndex in 0..<Self.routeConfirmationPolicy.maximumAttempts {
      let activeInputIDs =
        (try? await perform {
          AVAudioSession.sharedInstance().currentRoute.inputs.map(\.uid)
        }) ?? []
      switch Self.routeConfirmationPolicy.decision(
        requestedInputID: requestedInput.id,
        activeInputIDs: activeInputIDs,
        attemptIndex: attemptIndex
      ) {
      case .confirmed, .timedOut:
        return
      case .retry:
        do {
          try await Task.sleep(for: Self.routeConfirmationInterval)
        } catch {
          return
        }
      }
    }
  }

  private func waitForStereoInputChannels() async -> Bool {
    for _ in 0..<Self.stereoInputConfirmationAttempts {
      let channelCount =
        (try? await perform {
          AVAudioSession.sharedInstance().inputNumberOfChannels
        }) ?? 1
      if channelCount >= 2 {
        return true
      }
      do {
        try await Task.sleep(for: Self.routeConfirmationInterval)
      } catch {
        return false
      }
    }
    return false
  }

  private static func configureChannelMode(
    _ requestedMode: MicrophoneChannelMode,
    on session: AVAudioSession,
    request: AudioInputRouteRequest,
    inputOrientation: AVAudioSession.StereoOrientation
  ) -> MicrophoneChannelMode {
    let ports = session.availableInputs ?? []
    guard let port = ports.first(where: { $0.uid == request.requestedInput?.id }) else {
      return .mono
    }

    guard let dataSourceOrientation = requestedMode.dataSourceOrientation else {
      if port.preferredDataSource != nil {
        try? port.setPreferredDataSource(nil)
      }
      return .mono
    }

    guard
      let dataSource = (port.dataSources ?? []).first(where: {
        $0.orientation == dataSourceOrientation
      }),
      dataSource.supportedPolarPatterns?.contains(.stereo) == true
    else {
      return .mono
    }

    do {
      try dataSource.setPreferredPolarPattern(.stereo)
      try port.setPreferredDataSource(dataSource)
      try session.setPreferredInputOrientation(inputOrientation)
      return requestedMode
    } catch {
      return .mono
    }
  }

  private static func configureForRecordingIfNeeded(
    _ session: AVAudioSession,
    enablesInputSelection: Bool
  ) throws -> SavedAudioSessionCategory? {
    var options: AVAudioSession.CategoryOptions = []
    if enablesInputSelection {
      options.insert(.allowBluetoothHFP)
      if #available(iOS 26.0, *) {
        options.insert(.bluetoothHighQualityRecording)
      }
    }
    guard
      session.category != .record
        || session.mode != .default
        || session.categoryOptions != options
    else {
      return nil
    }
    let previous = SavedAudioSessionCategory(
      category: session.category,
      mode: session.mode,
      policy: session.routeSharingPolicy,
      options: session.categoryOptions
    )
    try session.setCategory(.record, mode: .default, options: options)
    return previous
  }

  private static func makeInputRouteRequest(
    from session: AVAudioSession,
    selection: MicrophoneInputSelection
  ) -> AudioInputRouteRequest {
    let ports = session.availableInputs ?? []
    let inputs = ports.map(MicrophoneInput.init(port:))

    let effectiveSelection: MicrophoneInputSelection
    switch selection {
    case .automatic:
      effectiveSelection = .automatic
    case .input(let id) where inputs.contains(where: { $0.id == id }):
      effectiveSelection = selection
    case .input:
      effectiveSelection = .automatic
    }

    let currentInputID = session.currentRoute.inputs.first?.uid
    let requestedInput = MicrophoneInputSelectionPolicy.resolvedInput(
      for: effectiveSelection,
      availableInputs: inputs,
      currentInputID: currentInputID
    )

    return AudioInputRouteRequest(
      availableInputs: inputs,
      selection: effectiveSelection,
      requestedInput: requestedInput
    )
  }

  private static func applyPreferredInput(
    _ request: AudioInputRouteRequest,
    to session: AVAudioSession,
    forceRequest: Bool
  ) {
    let ports = session.availableInputs ?? []

    guard
      let requestedInput = request.requestedInput,
      let preferredPort = ports.first(where: { $0.uid == requestedInput.id })
    else {
      if session.preferredInput != nil {
        try? session.setPreferredInput(nil)
      }
      return
    }

    let isRequestedInputActive = session.currentRoute.inputs.contains {
      $0.uid == requestedInput.id
    }
    if forceRequest
      || session.preferredInput?.uid != requestedInput.id
      || !isRequestedInputActive
    {
      try? session.setPreferredInput(preferredPort)
    }
  }

  private static func currentInput(
    from request: AudioInputRouteRequest,
    session: AVAudioSession
  ) -> MicrophoneInput? {
    let activeInputIDs = Set(session.currentRoute.inputs.map(\.uid))
    return request.availableInputs.first { activeInputIDs.contains($0.id) }
      ?? request.requestedInput
  }

  private static func restoreCategory(
    _ previous: SavedAudioSessionCategory,
    on session: AVAudioSession
  ) {
    try? session.setCategory(
      previous.category,
      mode: previous.mode,
      policy: previous.policy,
      options: previous.options
    )
  }

  private static func deactivate(
    _ session: AVAudioSession,
    resetPreferredInput: Bool,
    restore previous: SavedAudioSessionCategory?
  ) {
    if resetPreferredInput, let preferredInput = session.preferredInput {
      if preferredInput.preferredDataSource != nil {
        try? preferredInput.setPreferredDataSource(nil)
      }
      try? session.setPreferredInput(nil)
    }
    try? session.setActive(false, options: .notifyOthersOnDeactivation)
    if let previous {
      restoreCategory(previous, on: session)
    }
  }
  #endif

}
