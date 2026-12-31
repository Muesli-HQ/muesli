import AppKit
import AudioToolbox
import AVFAudio
import os

/// Plays subtle sounds for dictation and Quill lifecycle events.
/// Sounds are skipped when `soundEnabled` is false.
@MainActor
enum SoundController {
    /// Every lifecycle sound loaded at launch, so changing a dictation sound never
    /// delays the first cue.
    static let prewarmedSounds: [LifecycleSound] = {
        var seen = Set<LifecycleSound>()
        let all = DictationSound.allCases.compactMap(\.lifecycleSound)
            + [.system("Glass"), .bundled("quill-activate"), .bundled("quill-release")]
        return all.filter { seen.insert($0).inserted }
    }()

    private nonisolated static let cachedDuckingDelays = OSAllocatedUnfairLock<[DictationSound: TimeInterval]>(initialState: [:])

    static func prewarmLifecycleSounds() {
        var systemNames: [String] = []
        var bundledNames: [String] = []
        for sound in prewarmedSounds {
            switch sound {
            case .system(let name): systemNames.append(name)
            case .bundled(let name): bundledNames.append(name)
            }
        }
        SystemSoundPlayer.prewarm(names: systemNames)
        SystemSoundPlayer.prewarmBundled(names: bundledNames)
        SystemSoundPlayer.prewarmDurations(for: DictationSound.allCases) { sound in
            let delay = computeDuckingDelay(for: sound)
            cachedDuckingDelays.withLock { $0[sound] = delay }
        }
    }

    static func playDictationStart(
        enabled: Bool,
        sound: DictationSound,
        onPlaybackStarted: (@Sendable (_ played: Bool) -> Void)? = nil
    ) {
        guard enabled, let lifecycleSound = sound.lifecycleSound else {
            onPlaybackStarted?(false)
            return
        }
        play(lifecycleSound, onPlaybackStarted: onPlaybackStarted)
    }

    /// How long system audio stays unmuted after `sound` starts, so the cue is heard.
    /// Reads prewarmed durations without blocking the main actor on disk I/O.
    nonisolated static func dictationStartCueDuckingDelay(for sound: DictationSound) -> TimeInterval {
        guard sound.lifecycleSound != nil else { return 0 }
        if let cached = cachedDuckingDelays.withLock({ $0[sound] }) {
            return cached
        }
        return DictationAudioSessionManager.maxStartCueDuckingDelay
    }

    nonisolated static func computeDuckingDelay(for sound: DictationSound) -> TimeInterval {
        guard let lifecycleSound = sound.lifecycleSound else { return 0 }
        let duration: TimeInterval?
        if let url = soundURL(for: lifecycleSound),
           let audioFile = try? AVAudioFile(forReading: url),
           audioFile.processingFormat.sampleRate > 0 {
            duration = Double(audioFile.length) / audioFile.processingFormat.sampleRate
        } else {
            duration = nil
        }
        return DictationAudioSessionManager.duckingDelay(forStartCueDuration: duration)
    }

    static func playDictationInsert(enabled: Bool, sound: DictationSound) {
        guard enabled, let lifecycleSound = sound.lifecycleSound else { return }
        play(lifecycleSound)
    }

    /// Settings plays this when the person asks for a preview, so it skips the
    /// sound-effects and headphone checks that gate dictation cues.
    static func previewDictationSound(_ sound: DictationSound) {
        guard let lifecycleSound = sound.lifecycleSound else { return }
        play(lifecycleSound)
    }

    nonisolated static func soundURL(for sound: LifecycleSound) -> URL? {
        switch sound {
        case .system(let name):
            let url = SystemSoundPlayer.systemSoundURL(named: name)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .bundled(let name):
            return bundledLifecycleSoundURL(named: name)
        }
    }

    static func play(
        _ sound: LifecycleSound,
        onPlaybackStarted: (@Sendable (_ played: Bool) -> Void)? = nil
    ) {
        switch sound {
        case .system(let name):
            SystemSoundPlayer.play(named: name, onPlaybackStarted: onPlaybackStarted)
        case .bundled(let name):
            SystemSoundPlayer.playBundled(named: name, onPlaybackStarted: onPlaybackStarted)
        }
    }

    static func playQuillStart(enabled: Bool) {
        guard enabled, let url = bundledLifecycleSoundURL(named: "quill-activate") else { return }
        SystemSoundPlayer.playBundled(named: "quill-activate", url: url)
    }

    static func playQuillRelease(enabled: Bool) {
        guard enabled, let url = bundledLifecycleSoundURL(named: "quill-release") else { return }
        SystemSoundPlayer.playBundled(named: "quill-release", url: url)
    }

    static func playModelReady(enabled: Bool) {
        guard enabled else { return }
        SystemSoundPlayer.play(named: "Glass")
    }

    // MARK: - Marauder's Map

    /// Bundled preset clips (shipped with the app).
    static let maraudersMapPresets: [(id: String, label: String)] = [
        ("bbc_world_news", "BBC World News"),
        ("ndtv", "NDTV"),
    ]

    /// ID used in config when the user has loaded a custom file.
    static let customClipID = "custom"

    /// All dropdown options: presets + custom.
    static var maraudersMapClipLabels: [String] {
        maraudersMapPresets.map(\.label) + ["Custom\u{2026}"]
    }

    /// Resolve a clip ID to a display label.
    static func labelForClip(id: String, customPath: String?) -> String {
        if id == customClipID {
            if let path = customPath {
                return URL(fileURLWithPath: path).lastPathComponent
            }
            return "Custom\u{2026}"
        }
        return maraudersMapPresets.first(where: { $0.id == id })?.label ?? "BBC World News"
    }

    private static var currentClipSound: NSSound?
    private static var soundDelegate: ClipSoundDelegate?

    static var isClipPlaying: Bool {
        currentClipSound?.isPlaying ?? false
    }

    static func playMaraudersMapClip(id: String, customPath: String?, onFinished: (() -> Void)? = nil) {
        stopMaraudersMapClip()

        let url: URL?
        if id == customClipID, let path = customPath {
            url = URL(fileURLWithPath: path)
        } else {
            url = resolvePresetURL(id: id)
        }

        guard let url, FileManager.default.fileExists(atPath: url.path) else {
            fputs("[muesli-native] Marauder's Map audio clip not found: \(id)\n", stderr)
            return
        }

        let sound = NSSound(contentsOf: url, byReference: true)
        if let onFinished {
            let delegate = ClipSoundDelegate(onFinished: onFinished)
            sound?.delegate = delegate
            soundDelegate = delegate
        }
        sound?.play()
        currentClipSound = sound
    }

    static func stopMaraudersMapClip() {
        currentClipSound?.stop()
        currentClipSound = nil
        soundDelegate = nil
    }

    static func playMaraudersMapUnlock() {
        SystemSoundPlayer.play(named: "Glass")
    }

    /// Copy a user-selected file into the app's support directory and return the destination path.
    @concurrent static func importCustomClip(from sourceURL: URL, supportDir: URL, currentPath: String?) async throws -> String {
        guard ["mp3", "m4a", "wav", "aif", "aiff"].contains(sourceURL.pathExtension.lowercased()),
              try sourceURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MuesliSettings.Failure.rejected("Choose a supported audio file in Appearance.")
        }
        let audioDir = supportDir.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        // Stage into the inactive slot so a cancelled import or a save failure
        // cannot change the bytes at the currently selected path.
        let ext = sourceURL.pathExtension.lowercased()
        let primary = audioDir.appendingPathComponent("custom.\(ext)")
        let dest = currentPath?.caseInsensitiveCompare(primary.path) == .orderedSame
            ? audioDir.appendingPathComponent("custom-alternate.\(ext)") : primary
        // Atomic replacement: copy to temp, then move
        let tmp = audioDir.appendingPathComponent("custom_import_\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.copyItem(at: sourceURL, to: tmp)
        guard let audio = try? AVAudioFile(forReading: tmp), audio.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1024) else {
            throw MuesliSettings.Failure.rejected("Choose a playable audio file for the countdown.")
        }
        try audio.read(into: buffer)
        guard buffer.frameLength > 0 else {
            throw MuesliSettings.Failure.rejected("Choose a playable audio file for the countdown.")
        }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: dest)
        }
        return dest.path
    }

    private static func resolvePresetURL(id: String) -> URL? {
        for ext in ["mp3", "m4a", "wav"] {
            if let url = Bundle.main.url(forResource: id, withExtension: ext, subdirectory: "audio") {
                return url
            }
        }
        return nil
    }

    nonisolated static func bundledLifecycleSoundURL(named name: String) -> URL? {
        for ext in ["wav", "aiff", "mp3"] {
            if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "audio") {
                return url
            }
        }

        // Source-tree fallback keeps focused SwiftPM tests independent of app staging.
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            for ext in ["wav", "aiff", "mp3"] {
                let candidate = directory.appendingPathComponent("assets/audio/\(name).\(ext)")
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }
}

private enum SystemSoundPlayer {
    private static let queue = DispatchQueue(label: "com.muesli.system-sound-player", qos: .userInitiated)
    private static var soundIDs: [String: SystemSoundID] = [:]
    private static var cleanupRegistered = false

    static func prewarm(names: [String]) {
        queue.async {
            registerCleanupIfNeeded()
            for name in names {
                _ = loadSystemSoundID(named: name)
            }
        }
    }

    /// Bundled sounds are found on this queue too, so a dictation cue never waits on a
    /// bundle or file lookup on the main actor.
    static func prewarmBundled(names: [String]) {
        queue.async {
            registerCleanupIfNeeded()
            for name in names {
                _ = loadBundledSoundID(named: name)
            }
        }
    }

    static func prewarmDurations(
        for sounds: [DictationSound],
        load: @escaping @Sendable (DictationSound) -> Void
    ) {
        queue.async {
            for sound in sounds {
                load(sound)
            }
        }
    }

    static func play(
        named name: String,
        onPlaybackStarted: (@Sendable (_ played: Bool) -> Void)? = nil
    ) {
        queue.async {
            registerCleanupIfNeeded()
            guard let soundID = loadSystemSoundID(named: name) else {
                onPlaybackStarted?(false)
                return
            }
            AudioServicesPlaySystemSound(soundID)
            onPlaybackStarted?(true)
        }
    }

    static func playBundled(
        named name: String,
        onPlaybackStarted: (@Sendable (_ played: Bool) -> Void)? = nil
    ) {
        queue.async {
            registerCleanupIfNeeded()
            guard let soundID = loadBundledSoundID(named: name) else {
                onPlaybackStarted?(false)
                return
            }
            AudioServicesPlaySystemSound(soundID)
            onPlaybackStarted?(true)
        }
    }

    static func playBundled(named name: String, url: URL) {
        queue.async {
            registerCleanupIfNeeded()
            guard let soundID = loadSoundID(at: url, cacheKey: "bundled:\(name)") else { return }
            AudioServicesPlaySystemSound(soundID)
        }
    }

    private static func registerCleanupIfNeeded() {
        guard !cleanupRegistered else { return }
        cleanupRegistered = true
        atexit {
            SystemSoundPlayer.disposeCachedSoundsBestEffort()
        }
    }

    private static func disposeCachedSoundsBestEffort() {
        queue.sync {
            for soundID in soundIDs.values {
                AudioServicesDisposeSystemSoundID(soundID)
            }
            soundIDs.removeAll()
        }
    }

    static func systemSoundURL(named name: String) -> URL {
        URL(fileURLWithPath: "/System/Library/Sounds/\(name).aiff")
    }

    private static func loadBundledSoundID(named name: String) -> SystemSoundID? {
        let cacheKey = "bundled:\(name)"
        if let soundID = soundIDs[cacheKey] { return soundID }
        guard let url = SoundController.bundledLifecycleSoundURL(named: name) else { return nil }
        return loadSoundID(at: url, cacheKey: cacheKey)
    }

    private static func loadSystemSoundID(named name: String) -> SystemSoundID? {
        loadSoundID(at: systemSoundURL(named: name), cacheKey: "system:\(name)")
    }

    private static func loadSoundID(at url: URL, cacheKey: String) -> SystemSoundID? {
        if let soundID = soundIDs[cacheKey] {
            return soundID
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var soundID: SystemSoundID = 0
        let status = AudioServicesCreateSystemSoundID(url as CFURL, &soundID)
        guard status == kAudioServicesNoError else {
            fputs("[muesli-native] failed to load sound \(url.lastPathComponent): \(status)\n", stderr)
            return nil
        }
        soundIDs[cacheKey] = soundID
        return soundID
    }
}

private class ClipSoundDelegate: NSObject, NSSoundDelegate {
    let onFinished: () -> Void
    init(onFinished: @escaping () -> Void) { self.onFinished = onFinished }

    func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        Task { @MainActor in self.onFinished() }
    }
}
