import Foundation
import Testing
@testable import Microphone

struct MicrophonePolicyTests {

  @Test func automaticSelectionPrefersWirelessOverCurrentBuiltInInput() {
    let builtIn = MicrophoneInput(id: "built-in", name: "iPhone Microphone", kind: .builtIn)
    let airPods = MicrophoneInput(id: "airpods", name: "AirPods", kind: .wireless)

    let resolved = MicrophoneInputSelectionPolicy.resolvedInput(
      for: .automatic,
      availableInputs: [builtIn, airPods],
      currentInputID: builtIn.id
    )

    #expect(resolved == airPods)
  }

  @Test func automaticSelectionKeepsCurrentWirelessInput() {
    let firstWireless = MicrophoneInput(id: "wireless-1", name: "Mic 1", kind: .wireless)
    let currentWireless = MicrophoneInput(id: "wireless-2", name: "Mic 2", kind: .wireless)

    let resolved = MicrophoneInputSelectionPolicy.resolvedInput(
      for: .automatic,
      availableInputs: [firstWireless, currentWireless],
      currentInputID: currentWireless.id
    )

    #expect(resolved == currentWireless)
  }

  @Test func automaticSelectionKeepsValidCurrentInputWithoutWirelessHardware() {
    let builtIn = MicrophoneInput(id: "built-in", name: "Built-In", kind: .builtIn)
    let wired = MicrophoneInput(id: "wired", name: "USB Mic", kind: .wired)

    let resolved = MicrophoneInputSelectionPolicy.resolvedInput(
      for: .automatic,
      availableInputs: [builtIn, wired],
      currentInputID: wired.id
    )

    #expect(resolved == wired)
  }

  @Test func unavailableExplicitSelectionFallsBackToAutomaticPolicy() {
    let builtIn = MicrophoneInput(id: "built-in", name: "Built-In", kind: .builtIn)
    let airPods = MicrophoneInput(id: "airpods", name: "AirPods", kind: .wireless)

    let resolved = MicrophoneInputSelectionPolicy.resolvedInput(
      for: .input(id: "disconnected"),
      availableInputs: [builtIn, airPods],
      currentInputID: builtIn.id
    )

    #expect(resolved == airPods)
  }

  @Test func automaticSelectionUsesBuiltInWhenCurrentRouteDisappears() {
    let external = MicrophoneInput(id: "external", name: "External", kind: .other)
    let builtIn = MicrophoneInput(id: "built-in", name: "Built-In", kind: .builtIn)

    let resolved = MicrophoneInputSelectionPolicy.resolvedInput(
      for: .automatic,
      availableInputs: [external, builtIn],
      currentInputID: "disconnected"
    )

    #expect(resolved == builtIn)
  }

  @Test func routeConfirmationPolicyTransitions() {
    let policy = MicrophoneInputRouteConfirmationPolicy(maximumAttempts: 3)

    #expect(
      policy.decision(
        requestedInputID: "airpods",
        activeInputIDs: ["built-in", "airpods"],
        attemptIndex: 0
      ) == .confirmed
    )
    #expect(
      policy.decision(
        requestedInputID: "airpods",
        activeInputIDs: ["built-in"],
        attemptIndex: 1
      ) == .retry
    )
    #expect(
      policy.decision(
        requestedInputID: "airpods",
        activeInputIDs: ["built-in"],
        attemptIndex: 2
      ) == .timedOut
    )
  }

  @Test func channelModePolicyRespectsSupportedModes() {
    #expect(
      MicrophoneChannelModePolicy.effectiveMode(
        for: .stereoBack,
        supportedModes: [.mono, .stereoFront, .stereoBack]
      ) == .stereoBack
    )
    #expect(
      MicrophoneChannelModePolicy.effectiveMode(
        for: .stereoFront,
        supportedModes: [.mono]
      ) == .mono
    )
    #expect(MicrophoneChannelMode.mono.channelCount == 1)
    #expect(MicrophoneChannelMode.stereoFront.channelCount == 2)
    #expect(MicrophoneChannelMode.stereoBack.channelCount == 2)
  }

  @Test func formatSettingsAndExtensions() {
    #expect(MicrophoneFormat.wav.fileExtension == "wav")
    #expect(!MicrophoneFormat.wav.supportsStereo)
    #expect(MicrophoneFormat.aac().fileExtension == "m4a")
    #expect(MicrophoneFormat.aac().supportsStereo)
  }

  @Test func meterSampleNormalizesDecibels() {
    #expect(MicrophoneMeterSample.normalizedLevel(fromDecibels: 0) == 1)
    #expect(MicrophoneMeterSample.normalizedLevel(fromDecibels: -50) == 0)
    #expect(MicrophoneMeterSample.normalizedLevel(fromDecibels: -160) == 0)
    #expect(MicrophoneMeterSample.normalizedLevel(fromDecibels: -25) == 0.5)
    #expect(MicrophoneMeterSample.normalizedLevel(fromDecibels: .nan) == 0)
    #expect(MicrophoneMeterSample.normalizedLevel(fromDecibels: .infinity) == 0)
  }

}
