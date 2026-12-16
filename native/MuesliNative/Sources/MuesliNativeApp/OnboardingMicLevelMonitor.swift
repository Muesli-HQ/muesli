import AVFoundation
import AppKit
import AudioGraphExceptionBridge
import CoreAudio
import Observation
import SwiftUI

/// Lightweight live microphone level monitor for the onboarding dictation test.
/// Uses a passive `AVAudioEngine` input tap while idle and switches seamlessly to
/// polling the active dictation recorder's power while a test dictation is running.
@MainActor
@Observable
final class OnboardingMicLevelMonitor {
    private(set) var level: CGFloat = 0
    private(set) var peakLevel: CGFloat = 0
    private(set) var hasDetectedSignal = false
    private(set) var isMonitoring = false
    private(set) var startupFailed = false

    private var ambientNoiseFloorDB: Float = -52
    private var hasSampledAmbientFloor = false

    private let engineQueue = DispatchQueue(label: "com.muesli.onboarding-mic-monitor", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var passiveSessionToken: UUID?
    private(set) var activePassiveDeviceID: AudioObjectID?
    private var recordingPollTimer: Timer?
    private var isUsingActiveDictationPower = false
    private var activePowerProvider: (() -> Float)?

    func startPassivePreview(deviceID: AudioObjectID? = nil) {
        guard !isUsingActiveDictationPower else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            isMonitoring = false
            startupFailed = false
            return
        }
        guard engine == nil else { return }

        let audioEngine = AVAudioEngine()
        let token = UUID()
        engine = audioEngine
        passiveSessionToken = token
        activePassiveDeviceID = deviceID
        startupFailed = false
        isMonitoring = true

        engineQueue.async { [weak self, audioEngine, deviceID, token] in
            if let deviceID, let error = MuesliAudioGraphSetInputDevice(audioEngine, deviceID) {
                fputs("[onboarding-mic-monitor] set input device failed: \(error.localizedDescription)\n", stderr)
                Task { @MainActor [weak self] in
                    self?.handlePassiveStartFailure(token: token)
                }
                return
            }
            let inputState = MuesliAudioGraphReadInputState(audioEngine)
            guard inputState.error == nil,
                  let inputFormat = inputState.outputFormat,
                  inputFormat.channelCount > 0,
                  inputFormat.sampleRate > 0 else {
                Task { @MainActor [weak self] in
                    self?.handlePassiveStartFailure(token: token)
                }
                return
            }

            // Passing `format: nil` matches the hardware bus format directly and avoids
            // format-mismatch exceptions when switching external microphones.
            let tapError = MuesliAudioGraphInstallInputTap(audioEngine, 0, 1024, nil) { [weak self] buffer, _ in
                let decibels = Self.rmsDecibels(from: buffer)
                Task { @MainActor [weak self] in
                    guard let self,
                          !self.isUsingActiveDictationPower,
                          self.passiveSessionToken == token else { return }
                    self.applyDecibels(decibels)
                }
            }
            if tapError != nil {
                Task { @MainActor [weak self] in
                    self?.handlePassiveStartFailure(token: token)
                }
                return
            }

            if MuesliAudioGraphPrepareEngine(audioEngine) != nil
                || MuesliAudioGraphStartEngine(audioEngine) != nil {
                _ = MuesliAudioGraphStopEngine(audioEngine)
                _ = MuesliAudioGraphRemoveInputTap(audioEngine, 0)
                Task { @MainActor [weak self] in
                    self?.handlePassiveStartFailure(token: token)
                }
            }
        }
    }

    /// Restarts only the passive idle preview (never interrupts an active dictation meter).
    func restartPassivePreview(deviceID: AudioObjectID? = nil) {
        guard !isUsingActiveDictationPower else { return }
        stopPassiveEngineOnly()
        level = 0
        peakLevel = 0
        ambientNoiseFloorDB = -52
        hasSampledAmbientFloor = false
        startPassivePreview(deviceID: deviceID)
    }

    func switchToActiveDictation(powerProvider: @escaping () -> Float) {
        stopPassiveEngineOnly()
        isUsingActiveDictationPower = true
        activePowerProvider = powerProvider
        startupFailed = false
        isMonitoring = true

        recordingPollTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isUsingActiveDictationPower, let provider = self.activePowerProvider else { return }
                self.applyDecibels(provider())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingPollTimer = timer
    }

    func switchToPassivePreview(deviceID: AudioObjectID? = nil) {
        recordingPollTimer?.invalidate()
        recordingPollTimer = nil
        isUsingActiveDictationPower = false
        activePowerProvider = nil
        startPassivePreview(deviceID: deviceID)
    }

    func stop() {
        recordingPollTimer?.invalidate()
        recordingPollTimer = nil
        isUsingActiveDictationPower = false
        activePowerProvider = nil
        stopPassiveEngineOnly()
        level = 0
        peakLevel = 0
        ambientNoiseFloorDB = -52
        hasSampledAmbientFloor = false
        isMonitoring = false
        startupFailed = false
    }

    @discardableResult
    func beginPassiveSessionForTesting(deviceID: AudioObjectID? = nil) -> UUID {
        let token = UUID()
        passiveSessionToken = token
        activePassiveDeviceID = deviceID
        startupFailed = false
        isMonitoring = true
        return token
    }

    func handlePassiveStartFailure(token: UUID) {
        guard passiveSessionToken == token else { return }
        passiveSessionToken = nil
        engine = nil
        activePassiveDeviceID = nil
        level = 0
        peakLevel = 0
        isMonitoring = false
        startupFailed = true
    }

    private func stopPassiveEngineOnly() {
        passiveSessionToken = nil
        activePassiveDeviceID = nil
        guard let audioEngine = engine else { return }
        engine = nil
        engineQueue.async {
            _ = MuesliAudioGraphStopEngine(audioEngine)
            _ = MuesliAudioGraphRemoveInputTap(audioEngine, 0)
        }
    }

    private func applyDecibels(_ decibels: Float) {
        if decibels.isFinite, decibels > -120 {
            if !hasSampledAmbientFloor {
                // Seed ambient floor from the initial quiet reading, capped so speaking
                // right on appearance doesn't raise the floor above normal voice levels.
                ambientNoiseFloorDB = min(max(decibels, -62), -44)
                hasSampledAmbientFloor = true
            } else if decibels < ambientNoiseFloorDB {
                ambientNoiseFloorDB = 0.25 * decibels + 0.75 * ambientNoiseFloorDB
            } else if decibels <= ambientNoiseFloorDB + 4.5 {
                // Gently track steady room hum / fan noise without chasing speech.
                ambientNoiseFloorDB = min(-38, 0.04 * decibels + 0.96 * ambientNoiseFloorDB)
            }
        }

        let amplitude = Self.speechLevel(decibels: decibels, ambientNoiseFloorDB: ambientNoiseFloorDB)
        // Rise quickly on speech and decay smoothly back to zero on silence.
        let smoothed = amplitude >= level
            ? (0.55 * amplitude + 0.45 * level)
            : (0.28 * amplitude + 0.72 * level)
        level = smoothed < 0.02 ? 0 : smoothed
        if level >= peakLevel {
            peakLevel = level
        } else {
            peakLevel = max(level, peakLevel - 0.035)
        }
        if level >= 0.22 {
            hasDetectedSignal = true
        }
    }

    /// Maps raw input dB to a 0...1 speech meter level strictly above the ambient
    /// noise floor so silence / room hum stays at 0 (zero bars lit).
    nonisolated static func speechLevel(decibels: Float, ambientNoiseFloorDB: Float = -52) -> CGFloat {
        guard decibels.isFinite else { return 0 }
        let clampedFloor = min(max(ambientNoiseFloorDB, -62), -38)
        let speechGateDB = max(-45, clampedFloor + 6)
        let ceilingDB: Float = -14
        guard decibels > speechGateDB else { return 0 }
        let span = max(12, ceilingDB - speechGateDB)
        let normalized = min(1, max(0, CGFloat((decibels - speechGateDB) / span)))
        return pow(normalized, 1.15)
    }

    nonisolated static func rmsDecibels(from buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameLength > 0, channelCount > 0, let channelData = buffer.floatChannelData else { return -160 }
        var maxRMS: Float = 0
        for ch in 0..<channelCount {
            let samples = channelData[ch]
            var sumOfSquares: Float = 0
            for i in 0..<frameLength {
                let s = samples[i]
                sumOfSquares += s * s
            }
            let rms = sqrt(sumOfSquares / Float(frameLength))
            if rms > maxRMS { maxRMS = rms }
        }
        guard maxRMS > 0.000001 else { return -160 }
        return max(-160, 20 * log10(maxRMS))
    }
}

/// Dedicated live audible volume meter placed to the left of the onboarding
/// dictation test editor. Kept separate from the microphone picker `Menu` so
/// macOS never flattens or freezes the live volume bars.
struct OnboardingMicReceptionIndicator: View {
    let level: CGFloat
    let peakLevel: CGFloat
    let hasDetectedSignal: Bool
    let isRecording: Bool
    let startupFailed: Bool
    let activeDeviceName: String

    init(
        level: CGFloat,
        peakLevel: CGFloat,
        hasDetectedSignal: Bool,
        isRecording: Bool,
        startupFailed: Bool = false,
        activeDeviceName: String
    ) {
        self.level = level
        self.peakLevel = peakLevel
        self.hasDetectedSignal = hasDetectedSignal
        self.isRecording = isRecording
        self.startupFailed = startupFailed
        self.activeDeviceName = activeDeviceName
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let segmentCount = 10

    private var statusLabel: String {
        if isRecording { return "Live" }
        if startupFailed { return "Off" }
        if level >= 0.12 { return "Audible" }
        if hasDetectedSignal { return "Ready" }
        return "Mic"
    }

    private var accessibilityStatus: String {
        if isRecording { return "Listening" }
        if startupFailed { return "Microphone preview unavailable" }
        if level >= 0.12 { return "Voice detected" }
        if hasDetectedSignal { return "Microphone working" }
        return "Speak to test microphone volume"
    }

    var body: some View {
        VStack(spacing: 6) {
            VStack(spacing: 2.5) {
                ForEach((0..<segmentCount).reversed(), id: \.self) { index in
                    let threshold = CGFloat(index + 1) / CGFloat(segmentCount)
                    let isLit = level >= threshold
                    let isPeak = !isLit && peakLevel >= threshold && peakLevel < (threshold + 0.1) && peakLevel >= 0.15
                    Capsule()
                        .fill(barColor(isLit: isLit, isPeak: isPeak, index: index))
                        .frame(width: 24, height: 3.5)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.07), value: level)

            HStack(spacing: 3) {
                Image(systemName: startupFailed && !isRecording ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(
                        isRecording
                            ? MuesliTheme.recording
                            : (startupFailed
                                ? MuesliTheme.warningText
                                : (hasDetectedSignal ? MuesliTheme.successText : MuesliTheme.textSecondary))
                    )
                Text(statusLabel)
                    .font(MuesliTheme.metadata())
                    .foregroundStyle(
                        isRecording
                            ? MuesliTheme.recording
                            : (startupFailed
                                ? MuesliTheme.warningText
                                : (hasDetectedSignal ? MuesliTheme.successText : MuesliTheme.textTertiary))
                    )
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 6)
        .frame(width: 64, height: 92)
        .background(MuesliTheme.backgroundRaised)
        .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
        .overlay(
            RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                .strokeBorder(
                    isRecording
                        ? MuesliTheme.recording.opacity(0.6)
                        : (level >= 0.12 ? MuesliTheme.success.opacity(0.65) : MuesliTheme.surfaceBorder),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        )
        .help("Microphone input: \(activeDeviceName) · \(accessibilityStatus)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone volume meter, \(activeDeviceName)")
        .accessibilityValue("\(Int((level * 100).rounded())) percent, \(accessibilityStatus)")
    }

    private func barColor(isLit: Bool, isPeak: Bool, index: Int) -> Color {
        if isLit {
            if index >= segmentCount - 2 {
                return isRecording ? MuesliTheme.recording : MuesliTheme.warningText
            }
            if index >= segmentCount - 5 {
                return MuesliTheme.success
            }
            return MuesliTheme.accent
        }
        if isPeak {
            return MuesliTheme.success.opacity(0.45)
        }
        return MuesliTheme.surfaceBorder
    }
}

/// Separate compact microphone selector shown beneath the dictation test so the
/// user can switch inputs without wrapping or obscuring the live volume meter.
struct OnboardingMicDeviceSelector: View {
    let devices: [AudioInputDeviceInfo]
    let selectedDeviceUID: String?
    let onSelectDevice: (String?) -> Void

    private var activeDeviceName: String {
        if let selectedDeviceUID,
           let matched = devices.first(where: { $0.uid == selectedDeviceUID }) {
            return matched.name
        }
        return devices.first(where: \.isBuiltIn)?.name ?? devices.first?.name ?? "System Default"
    }

    var body: some View {
        if devices.count > 1 {
            Menu {
                Button {
                    onSelectDevice(nil)
                } label: {
                    if selectedDeviceUID == nil {
                        Label("System Default", systemImage: "checkmark")
                    } else {
                        Text("System Default")
                    }
                }
                Divider()
                ForEach(devices) { device in
                    Button {
                        onSelectDevice(device.uid)
                    } label: {
                        if selectedDeviceUID == device.uid {
                            Label(device.name, systemImage: "checkmark")
                        } else {
                            Text(device.name)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "mic")
                        .font(.system(size: 10, weight: .medium))
                    Text(activeDeviceName)
                        .font(MuesliTheme.metadata())
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(MuesliTheme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Select microphone")
            .accessibilityValue(activeDeviceName)
        } else if !activeDeviceName.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "mic")
                    .font(.system(size: 10, weight: .medium))
                Text(activeDeviceName)
                    .font(MuesliTheme.metadata())
                    .lineLimit(1)
            }
            .foregroundStyle(MuesliTheme.textTertiary)
        }
    }
}
