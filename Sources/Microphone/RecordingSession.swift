import AVFAudio
import Foundation
import Observation

#if os(iOS)
import UIKit
#endif

@MainActor @Observable
final class RecordingSession: NSObject, AVAudioRecorderDelegate {

  private(set) var status = MicrophoneStatus.idle
  var isVisible = false

  let meter = MicrophoneMeter()

  private(set) var availableInputs: [MicrophoneInput] = []
  private(set) var inputSelection: MicrophoneInputSelection = .automatic
  private(set) var resolvedInput: MicrophoneInput?
  private(set) var channelMode: MicrophoneChannelMode = .mono

  // AVAudioSession is process-wide. Only its current owner can deactivate it.
  private static weak var owner: RecordingSession?

  @ObservationIgnored private let controller = AudioSessionController()
  @ObservationIgnored private var startTask: Task<Void, Never>?
  @ObservationIgnored private var pollTask: Task<Void, Never>?
  @ObservationIgnored private var stopTask: Task<Void, Never>?
  @ObservationIgnored private var inputRefreshTask: Task<Void, Never>?
  @ObservationIgnored private var recorder: AVAudioRecorder?
  @ObservationIgnored private var file: MicrophoneRecording?
  @ObservationIgnored private var fileURL: URL?
  @ObservationIgnored private var meterSamples: [MicrophoneMeterSample] = []
  @ObservationIgnored private var receive: (@MainActor (MicrophoneRecording) async -> Void)?
  @ObservationIgnored private var activeInterruptionBehavior: MicrophoneInterruptionBehavior = .cancel
  #if os(iOS)
  @ObservationIgnored private var activeEnablesInputSelection = false
  @ObservationIgnored private var previousCategory: SavedAudioSessionCategory?
  #endif
  @ObservationIgnored private let permission: @MainActor () async -> Bool

  init(permission: @escaping @MainActor () async -> Bool = { await AVAudioApplication.requestRecordPermission() }) {
    self.permission = permission
  }

  func availableChannelModes(for format: MicrophoneFormat) -> [MicrophoneChannelMode] {
    guard format.supportsStereo else {
      return [.mono]
    }
    return resolvedInput?.supportedChannelModes ?? [.mono]
  }

  func selectInput(_ selection: MicrophoneInputSelection, format: MicrophoneFormat) {
    #if os(iOS)
    switch selection {
    case .automatic:
      inputSelection = .automatic
    case .input(let id) where availableInputs.contains(where: { $0.id == id }):
      inputSelection = selection
    case .input:
      inputSelection = .automatic
    }

    resolvedInput = MicrophoneInputSelectionPolicy.resolvedInput(
      for: inputSelection,
      availableInputs: availableInputs,
      currentInputID: resolvedInput?.id
    )
    channelMode = MicrophoneChannelModePolicy.effectiveMode(
      for: channelMode,
      supportedModes: availableChannelModes(for: format)
    )
    #endif
  }

  func selectChannelMode(_ mode: MicrophoneChannelMode, format: MicrophoneFormat) {
    #if os(iOS)
    channelMode = MicrophoneChannelModePolicy.effectiveMode(
      for: mode,
      supportedModes: availableChannelModes(for: format)
    )
    #endif
  }

  func scheduleAudioInputRefresh(
    format: MicrophoneFormat,
    reportingErrors: Bool
  ) {
    #if os(iOS)
    inputRefreshTask?.cancel()
    inputRefreshTask = Task {
      try? await Task.sleep(for: .milliseconds(50))
      guard !Task.isCancelled else {
        return
      }
      await refreshAudioInputs(format: format, reportingErrors: reportingErrors)
    }
    #endif
  }

  func refreshAudioInputs(
    format: MicrophoneFormat,
    reportingErrors: Bool
  ) async {
    #if os(iOS)
    do {
      let snapshot = try await controller.refresh(
        selection: inputSelection,
        applyingPreferredInput: status == .recording
      )
      try Task.checkCancellation()
      if previousCategory == nil, let saved = snapshot.previousCategory {
        previousCategory = saved
      }
      if !isVisible {
        restoreSavedCategoryIfIdle()
        return
      }
      applyAudioSessionSnapshot(snapshot, format: format)
    } catch is CancellationError {
      return
    } catch {
      if reportingErrors {
        status = .failed(error.localizedDescription)
      }
    }
    #endif
  }

  func start(
    format: MicrophoneFormat = .wav,
    maximumDuration: TimeInterval?,
    meteringInterval: TimeInterval? = nil,
    interruptionBehavior: MicrophoneInterruptionBehavior = .cancel,
    enablesInputSelection: Bool = false,
    receive: @escaping @MainActor (MicrophoneRecording) async -> Void
  ) {
    guard isVisible, status != .recording, status != .requestingPermission, stopTask == nil else {
      return
    }
    if let maximumDuration, !maximumDuration.isFinite || maximumDuration <= 0 {
      status = .failed("Recording duration must be finite and positive.")
      return
    }
    if let meteringInterval, !meteringInterval.isFinite || meteringInterval <= 0 {
      status = .failed("Metering interval must be finite and positive.")
      return
    }

    activeInterruptionBehavior = interruptionBehavior
    #if os(iOS)
    activeEnablesInputSelection = enablesInputSelection
    #endif
    status = .requestingPermission
    startTask = Task {
      let granted = await permission()
      guard !Task.isCancelled, isVisible else {
        return
      }
      guard granted else {
        startTask = nil
        status = .accessDenied
        return
      }
      guard Self.owner == nil else {
        startTask = nil
        status = .failed("Another microphone is recording.")
        return
      }

      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(UUID()).\(format.fileExtension)")
      Self.owner = self
      self.fileURL = url
      self.file = MicrophoneRecording(url: url)
      self.meter.reset()
      self.meterSamples.removeAll(keepingCapacity: true)

      do {
        #if os(iOS)
        let effectiveChannelMode = MicrophoneChannelModePolicy.effectiveMode(
          for: channelMode,
          supportedModes: availableChannelModes(for: format)
        )
        let startResult = try await controller.startRecording(
          fileURL: url,
          format: format,
          maximumDuration: maximumDuration,
          meteringEnabled: meteringInterval != nil,
          enablesInputSelection: enablesInputSelection,
          selection: inputSelection,
          channelMode: effectiveChannelMode,
          inputOrientation: Self.currentStereoInputOrientation(),
          delegate: self
        )
        #else
        let startResult = try await controller.startRecording(
          fileURL: url,
          format: format,
          maximumDuration: maximumDuration,
          meteringEnabled: meteringInterval != nil,
          delegate: self
        )
        #endif

        guard !Task.isCancelled, isVisible else {
          let isOwner = Self.owner === self
          if isOwner {
            Self.owner = nil
          }
          #if os(iOS)
          let saved = previousCategory ?? startResult.previousCategory
          previousCategory = nil
          _ = await controller.stopRecording(
            startResult.recorder,
            deactivateSession: isOwner,
            resetPreferredInput: enablesInputSelection,
            restore: saved
          )
          #else
          _ = await controller.stopRecording(
            startResult.recorder,
            deactivateSession: isOwner
          )
          #endif
          self.file = nil
          self.fileURL = nil
          self.startTask = nil
          return
        }

        #if os(iOS)
        if self.previousCategory == nil, let saved = startResult.previousCategory {
          self.previousCategory = saved
        }
        if enablesInputSelection {
          applyAudioSessionSnapshot(startResult.sessionSnapshot, format: format)
          channelMode = startResult.channelMode
        }
        #endif

        self.recorder = startResult.recorder
        self.receive = receive
        self.startTask = nil
        self.status = .recording

        #if os(iOS)
        if enablesInputSelection {
          scheduleAudioInputRefresh(format: format, reportingErrors: false)
        }
        #endif

        if let meteringInterval {
          startPolling(interval: meteringInterval)
        }
      } catch {
        if Self.owner === self {
          Self.owner = nil
        }
        self.file = nil
        self.fileURL = nil
        self.startTask = nil
        self.status = .failed(error.localizedDescription)
      }
    }
  }

  func stop() {
    if status == .requestingPermission {
      cancel()
      return
    }
    guard status == .recording else {
      return
    }
    finish(.idle, deliver: true)
  }

  func cancel() {
    startTask?.cancel()
    startTask = nil
    inputRefreshTask?.cancel()
    inputRefreshTask = nil
    finish(.idle, deliver: false)
  }

  func disappear() {
    isVisible = false
    cancel()
    #if os(iOS)
    restoreSavedCategoryIfIdle()
    #endif
  }

  #if os(iOS)
  private func restoreSavedCategoryIfIdle() {
    guard recorder == nil, stopTask == nil, let saved = previousCategory else {
      return
    }
    previousCategory = nil
    Task {
      await controller.restoreCategory(saved)
    }
  }
  #endif

  func interrupt() {
    guard status == .recording || status == .requestingPermission else {
      return
    }
    switch activeInterruptionBehavior {
    case .cancel:
      startTask?.cancel()
      startTask = nil
      finish(.failed("Recording was interrupted. Please try again."), deliver: false)
    case .finish:
      if status == .recording {
        finish(.idle, deliver: true)
      } else {
        cancel()
      }
    }
  }

  private func finish(_ next: MicrophoneStatus, deliver: Bool) {
    pollTask?.cancel()
    pollTask = nil

    let currentRecorder = recorder
    let completedURL = fileURL
    let retainedFile = file
    let samples = meterSamples
    let action = receive
    let isOwner = Self.owner === self
    #if os(iOS)
    let savedCategory = previousCategory
    let resetPreferredInput = activeEnablesInputSelection
    previousCategory = nil
    #endif

    recorder = nil
    file = nil
    fileURL = nil
    receive = nil
    meterSamples.removeAll(keepingCapacity: true)
    if isOwner {
      Self.owner = nil
    }

    guard let currentRecorder else {
      if isOwner {
        #if os(iOS)
        Task {
          await controller.deactivateSession(
            resetPreferredInput: resetPreferredInput,
            restore: savedCategory
          )
        }
        #endif
      } else {
        #if os(iOS)
        if let savedCategory {
          Task {
            await controller.restoreCategory(savedCategory)
          }
        }
        #endif
      }
      meter.reset()
      status = next
      return
    }

    status = next
    stopTask = Task {
      #if os(iOS)
      let finalDuration = await controller.stopRecording(
        currentRecorder,
        deactivateSession: isOwner,
        resetPreferredInput: resetPreferredInput,
        restore: savedCategory
      )
      #else
      let finalDuration = await controller.stopRecording(
        currentRecorder,
        deactivateSession: isOwner
      )
      #endif
      self.stopTask = nil
      self.meter.setFinalDuration(finalDuration)

      if deliver, let completedURL, let action {
        let completed = MicrophoneRecording(
          url: completedURL,
          duration: finalDuration,
          meterSamples: samples
        )
        // Release the earlier placeholder wrapper without deleting the file;
        // `completed` now owns the temporary file.
        retainedFile?.relinquishOwnership()
        await action(completed)
        withExtendedLifetime(completed) {}
      } else {
        withExtendedLifetime(retainedFile) {}
      }
    }
  }

  private func startPolling(interval: TimeInterval) {
    pollTask?.cancel()
    pollTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, let recorder = self.recorder else {
          return
        }
        guard let reading = await self.controller.meter(recorder) else {
          return
        }
        guard !Task.isCancelled else {
          return
        }
        let sample = MicrophoneMeterSample(
          averagePower: reading.averagePower,
          duration: reading.duration,
          date: .now
        )
        self.meter.record(sample)
        self.meterSamples.append(sample)
        try? await Task.sleep(for: .seconds(interval))
      }
    }
  }

  #if os(iOS)
  private func applyAudioSessionSnapshot(
    _ snapshot: AudioSessionSnapshot,
    format: MicrophoneFormat
  ) {
    availableInputs = snapshot.availableInputs
    inputSelection = snapshot.selection
    resolvedInput = snapshot.resolvedInput
    channelMode = MicrophoneChannelModePolicy.effectiveMode(
      for: channelMode,
      supportedModes: availableChannelModes(for: format)
    )
  }

  private static func currentStereoInputOrientation() -> AVAudioSession.StereoOrientation {
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let scene =
      scenes.first { $0.activationState == .foregroundActive } ?? scenes.first

    let interfaceOrientation: UIInterfaceOrientation?
    if #available(iOS 26.0, *) {
      interfaceOrientation = scene?.effectiveGeometry.interfaceOrientation
    } else {
      interfaceOrientation = scene?.interfaceOrientation
    }

    guard let interfaceOrientation else {
      return .portrait
    }

    switch interfaceOrientation {
    case .portrait, .unknown:
      return .portrait
    case .portraitUpsideDown:
      return .portraitUpsideDown
    case .landscapeLeft:
      return .landscapeLeft
    case .landscapeRight:
      return .landscapeRight
    @unknown default:
      return .portrait
    }
  }
  #endif

  nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
    let id = ObjectIdentifier(recorder)
    Task { @MainActor in
      guard let current = self.recorder, ObjectIdentifier(current) == id else {
        return
      }
      if flag {
        finish(.idle, deliver: true)
      } else {
        finish(.failed("Recording could not be completed."), deliver: false)
      }
    }
  }

  nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
    let id = ObjectIdentifier(recorder)
    let message = error?.localizedDescription ?? "Recording could not be encoded."
    Task { @MainActor in
      guard let current = self.recorder, ObjectIdentifier(current) == id else {
        return
      }
      finish(.failed(message), deliver: false)
    }
  }

}
