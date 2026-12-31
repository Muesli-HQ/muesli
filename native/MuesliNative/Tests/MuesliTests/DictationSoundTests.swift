import AppKit
import Foundation
import MuesliCore
import Testing
@testable import MuesliNativeApp

@Suite("DictationSound")
struct DictationSoundTests {

    @Test("sounds are listed None first, then Muesli's, then macOS's")
    func menuOrderAndSounds() {
        #expect(DictationSound.allCases.map(\.rawValue) == [
            "none", "quill-activate", "quill-release", "keycap-click",
            "basso", "blow", "bottle", "frog", "funk", "glass", "hero",
            "morse", "ping", "pop", "purr", "sosumi", "submarine", "tink",
        ])
        #expect(DictationSound.allCases.prefix(5).map(\.title) == [
            "None", "Quill activate", "Quill release", "Keycap click", "Basso",
        ])

        #expect(DictationSound.none.lifecycleSound == nil)
        #expect(DictationSound.quillActivate.lifecycleSound == .bundled("quill-activate"))
        #expect(DictationSound.quillRelease.lifecycleSound == .bundled("quill-release"))
        #expect(DictationSound.keycapClick.lifecycleSound == .bundled("keycap-click"))
        #expect(DictationSound.tink.lifecycleSound == .system("Tink"))
        #expect(DictationSound.purr.lifecycleSound == .system("Purr"))
        for sound in DictationSound.allCases.dropFirst(4) {
            #expect(sound.lifecycleSound == .system(sound.title))
        }
    }

    @Test("config defaults to Tink and Purr, ignores unknown sounds and round-trips")
    func configDefaultsAndRoundTrip() throws {
        let empty = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(empty.dictationStartSound == .tink)
        #expect(empty.dictationStopSound == .purr)

        let unknown = try JSONDecoder().decode(AppConfig.self, from: Data(
            #"{"dictation_start_sound":"nope","dictation_stop_sound":"Tink"}"#.utf8))
        #expect(unknown.dictationStartSound == .tink)
        #expect(unknown.dictationStopSound == .purr)

        var config = empty
        config.dictationStartSound = .none
        config.dictationStopSound = .quillRelease
        let encoded = try JSONEncoder().encode(config)
        let json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(json["dictation_start_sound"] as? String == "none")
        #expect(json["dictation_stop_sound"] as? String == "quill-release")
        let decoded = try JSONDecoder().decode(AppConfig.self, from: encoded)
        #expect(decoded.dictationStartSound == .none)
        #expect(decoded.dictationStopSound == .quillRelease)
    }

    @Test("start and stop sound settings apply, persist and reject unknown sounds")
    @MainActor
    func settingsApplyAndPersist() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DictationStore(databaseURL: directory.appendingPathComponent("muesli.db"))
        try store.migrateIfNeeded()
        let configStore = makeTestConfigStore(supportDirectory: directory)
        let controller = MuesliController(
            runtime: RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil),
            dictationStore: store, configStore: configStore)

        let definitions = controller.settingsDefinitions()
        let start = try #require(definitions.first { $0.id == "dictation_start_sound" })
        let stop = try #require(definitions.first { $0.id == "dictation_stop_sound" })
        #expect(start.label == "Dictation start sound")
        #expect(stop.label == "Dictation stop sound")
        let ids = DictationSound.allCases.map(\.rawValue)
        #expect(start.snapshot(config: controller.config).choices.map(\.id) == ids)
        #expect(stop.snapshot(config: controller.config).choices.map(\.id) == ids)

        try await controller.applySetting("dictation_start_sound", value: "none")
        try await controller.applySetting("dictation_stop_sound", value: "pop")
        #expect(controller.appState.config.dictationStartSound == .none)
        #expect(controller.appState.config.dictationStopSound == .pop)
        #expect(configStore.load().dictationStartSound == .none)
        #expect(configStore.load().dictationStopSound == .pop)

        await #expect(throws: (any Error).self) {
            try await controller.applySetting("dictation_stop_sound", value: "nope")
        }
        #expect(controller.appState.config.dictationStopSound == .pop)
        #expect(configStore.load().dictationStopSound == .pop)
    }

    @Test("start-cue ducking delay is zero for none and bounded by each selected sound's duration")
    @MainActor
    func startCueDuckingDelayMatchesSelectedSound() {
        #expect(SoundController.computeDuckingDelay(for: .none) == 0)
        #expect(SoundController.dictationStartCueDuckingDelay(for: .none) == 0)
        for sound in DictationSound.allCases where sound != .none {
            let delay = SoundController.computeDuckingDelay(for: sound)
            #expect(delay > 0 && delay <= DictationAudioSessionManager.maxStartCueDuckingDelay, "\(sound)")
        }
        let keycapDelay = SoundController.computeDuckingDelay(for: .keycapClick)
        #expect(keycapDelay > 0 && keycapDelay < DictationAudioSessionManager.maxStartCueDuckingDelay)
    }

    @Test("playDictationStart invokes playback callback with played state in sound-queue order")
    @MainActor
    func playDictationStartReportsPlaybackStateAfterPrewarm() async {
        let disabledPlayed: Bool = await withCheckedContinuation { continuation in
            SoundController.playDictationStart(enabled: false, sound: .tink) { played in
                continuation.resume(returning: played)
            }
        }
        #expect(!disabledPlayed)

        let nonePlayed: Bool = await withCheckedContinuation { continuation in
            SoundController.playDictationStart(enabled: true, sound: .none) { played in
                continuation.resume(returning: played)
            }
        }
        #expect(!nonePlayed)

        SoundController.prewarmLifecycleSounds()
        let (played, delay): (Bool, TimeInterval) = await withCheckedContinuation { continuation in
            SoundController.playDictationStart(enabled: true, sound: .keycapClick) { played in
                let delay = SoundController.dictationStartCueDuckingDelay(for: .keycapClick)
                continuation.resume(returning: (played, delay))
            }
        }
        #expect(played)
        #expect(delay > 0 && delay < DictationAudioSessionManager.maxStartCueDuckingDelay)
    }
}
