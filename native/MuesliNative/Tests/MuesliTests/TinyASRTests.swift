import CryptoKit
import FluidAudio
import Foundation
import MuesliCore
import os
import Testing
import TinyASR
import zlib
@testable import MuesliNativeApp

struct TinyASRTests {
    @Test func libraryLinksAndReportsVersion10() {
        #expect(TinyASRRuntime.libraryVersion == 10)
    }

    @Test func catalogCoversAll38PacksWithUniqueIDsAndPinnedRevision() {
        let packs = TinyASRPackCatalog.allPacks
        #expect(packs.count == 38)
        #expect(Set(packs.map(\.id)).count == 38)
        #expect(TinyASRPackCatalog.revision.count == 40)
        #expect(TinyASRPackCatalog.allLanguageNames.count >= 70)
        for pack in packs {
            #expect(!pack.title.isEmpty)
            #expect(!pack.languageCodes.isEmpty)
            #expect(!pack.languageNames.isEmpty)
            #expect(pack.compressedFiles.contains("\(pack.id).tzf.gz"))
            #expect(pack.compressedFiles.contains(TinyASRPackCatalog.vadCompressedFileName))
            #expect(pack.compressedFiles.contains(TinyASRPackCatalog.lidCompressedFileName))
            #expect(pack.compressedFiles.contains(TinyASRPackCatalog.paraCompressedFileName))
            #expect(pack.installedFiles.contains("\(pack.id).tzf"))
            #expect(pack.installedFiles.contains(TinyASRPackCatalog.vadFileName))
            #expect(pack.installedFiles.contains(TinyASRPackCatalog.lidFileName))
            #expect(pack.installedFiles.contains(TinyASRPackCatalog.paraFileName))
        }
    }

    @Test func recommendedPackAndSearchMatchExpectedLanguages() {
        #expect(TinyASRPackCatalog.recommendedPack(for: ["en-US"]).id == "en-ru-uk")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["hi-IN", "en-US"]).id == "hi-mr-ur")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["ta-IN"]).id == "ta-te-kn-ml")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["es-ES"]).id == "en-es-it-pt")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["fr-FR"]).id == "fr-de")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["ja-JP"]).id == "ja")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["nb-NO"]).id == "nl-sv-no-da-is-af")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["yue-Hant-HK"]).id == "yue")
        #expect(TinyASRPackCatalog.recommendedPack(for: ["xx-ZZ"]).id == TinyASRPackCatalog.defaultPackID)

        let dravidian = TinyASRPackCatalog.pack(id: "ta-te-kn-ml")!
        #expect(dravidian.matches(query: "Tamil"))
        #expect(dravidian.matches(query: "malayalam"))
        #expect(dravidian.matches(query: "kn"))
        #expect(dravidian.matches(query: "ta-te"))
        #expect(!dravidian.matches(query: "Japanese"))
    }

    @Test func backendOptionPositioningAndMultilingualSearch() {
        let option = BackendOption.tinyASR
        #expect(BackendOption.all.contains(option))
        #expect(!BackendOption.onboarding.contains(option))
        #expect(option.supportsDictation)
        #expect(option.supportsMeetingTranscription)
        #expect(option.supportsBufferedLiveTranscription)
        #expect(option.speechEngine == "tinyasr")

        let index = ModelLanguageSearchIndex(options: [option])
        for query in ["Tamil", "Japanese", "Ukrainian", "Arabic", "Egyptian"] {
            #expect(!index.search(query).isEmpty, "Expected TinyASR to match \(query)")
        }
    }

    @Test func lidLanguageKeysPreferredSubtagsAndVariantOrdering() {
        #expect(TinyASRRuntime.distinctSpokenLanguageKeys(in: ["ku-Kurmanji", "ku-Sorani"]) == ["ku-kurmanji", "ku-sorani"])
        #expect(TinyASRRuntime.distinctSpokenLanguageKeys(in: ["zh-Hans", "zh-Hant"]) == ["zh"])
        #expect(TinyASRRuntime.distinctSpokenLanguageKeys(in: ["ar", "ar-EG", "ar-Gulf"]) == ["ar"])
        #expect(TinyASRRuntime.distinctSpokenLanguageKeys(in: ["hi", "hi-Deva", "mr", "mr-Deva", "ur"]) == ["hi", "mr", "ur"])

        #expect(TinyASRRuntime.preferredLanguage(from: ["zh-Hans", "zh-Hant"], preferredLocales: ["zh-Hant-TW"]) == "zh-Hant")
        #expect(TinyASRRuntime.preferredLanguage(from: ["bg", "sr", "sr_latn", "hr"], preferredLocales: ["sr-Latn-RS"]) == "sr_latn")
        #expect(TinyASRRuntime.preferredLanguage(from: ["ku-Kurmanji", "ku-Sorani"], preferredLocales: ["ckb-IQ"]) == "ku-Sorani")

        let nordic = ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"]
        #expect(TinyASRRuntime.orderedCandidates(nordic, preferredLocales: ["nn-NO"]) == ["nl", "sv", "no-Nynorsk", "no-Bokmål", "da", "is", "af"])
        let southSlavic = ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"]
        #expect(TinyASRRuntime.orderedCandidates(southSlavic, preferredLocales: ["sr-Latn-RS"]) == ["bg", "sr_latn", "sr", "hr", "bs", "sl", "mk"])
    }

    @Test func eventParsingFormattingAndSpeechWordBoundaries() {
        let json = """
        [
          {"type":"commit","words":[{"text":"Hello,","start":0.10,"end":0.40},{"text":"world.","start":0.45,"end":0.90},{"text":"\\n\\n","start":0.90,"end":0.90,"join":true},{"text":"Next","start":1.20,"end":1.50}]},
          {"type":"partial","open":[{"text":"你","start":2.00,"end":2.10},{"text":"好","start":2.10,"end":2.20,"join":true}],"tail":[{"text":"！","start":2.20,"end":2.30,"join":true}]},
          {"type":"eou","at":2.50,"p":0.94}
        ]
        """
        let events = TinyASRTextFormatting.parseEvents(json: json)
        #expect(events.count == 3)
        guard case .commit(let committed) = events[0],
              case .partial(let open, let tail) = events[1],
              case .eou(let at, let prob) = events[2] else {
            Issue.record("Unexpected event types: \(events)")
            return
        }
        #expect(TinyASRTextFormatting.format(committed) == "Hello, world.\n\nNext")
        #expect(TinyASRTextFormatting.format(open + tail) == "你好！")
        #expect(abs(at - 2.50) < 0.001)
        #expect(abs(prob - 0.94) < 0.001)

        let segments = TinyASRBackend.speechWordSegments(from: committed)
        #expect(segments.map(\.text) == ["Hello,", "world.", "Next"])
        #expect(segments.allSatisfy { $0.isCompleteWord })
        #expect(segments.map(\.text).joined(separator: " ") == "Hello, world. Next")

        let cjkSegments = TinyASRBackend.speechWordSegments(from: open + tail)
        #expect(cjkSegments.map(\.text) == ["你", "好！"])
        #expect(cjkSegments.allSatisfy { $0.isCompleteWord })
        #expect(cjkSegments.first?.joinsPrevious == false)
        #expect(cjkSegments.last?.joinsPrevious == true)
        let cjkTimed = MeetingRecordingTranscriber.timedWords(for: "你好！", in: cjkSegments, offset: 10.0)
        #expect(cjkTimed?.count == 2)
        #expect(cjkTimed?.first?.text == "你")
        #expect(cjkTimed?.first?.start == 12.0)
        #expect(cjkTimed?.last?.text == "好！")
        #expect(cjkTimed?.last?.start == 12.1)
        #expect(cjkTimed?.last?.end == 12.3)

        let meetingInput = SpeechTranscriptionResult(
            text: segments.map(\.text).joined(separator: " "),
            segments: segments,
            words: segments
        )
        let cleanedMeeting = FillerWordFilter.cleanMeetingWords(meetingInput)
        #expect(cleanedMeeting.segments.count == 3)
        #expect(cleanedMeeting.segments.allSatisfy { $0.isCompleteWord })
        let timed = MeetingRecordingTranscriber.timedWords(for: cleanedMeeting.text, in: cleanedMeeting.segments, offset: 10.0)
        #expect(timed?.count == 3)
        #expect(timed?.first?.start == 10.10)
        #expect(timed?.last?.end == 11.50)
    }

    @Test func englishIncludedInRegionalPacksWithoutChangingDefaultRecommendation() {
        for packID in ["en-es-it-pt", "uz", "en-km"] {
            let pack = TinyASRPackCatalog.pack(id: packID)
            #expect(pack != nil)
            #expect(pack?.languageCodes.contains("en") == true)
            #expect(pack?.languageNames.contains("English") == true)
            #expect(NativeFileTranscriptionModel.supportsTinyASRLanguage("en", inPack: packID))
        }
        #expect(TinyASRPackCatalog.recommendedPack(for: ["en-US"]).id == "en-ru-uk")
    }

    @Test func customWordRuntimeDictionaryPreservesDisabledState() {
        var disabled = CustomWord(word: "SkipMe", kind: .vocabulary)
        disabled.isEnabled = false
        let enabled = CustomWord(word: "KeepMe", kind: .vocabulary)

        let disabledDict = disabled.runtimeDictionary
        let enabledDict = enabled.runtimeDictionary
        #expect((disabledDict["is_enabled"] as? Bool) == false)
        #expect((enabledDict["is_enabled"] as? Bool) == true)
    }

    @Test func gzipDecompressRespectsTaskCancellation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-gzip-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let src = tempDir.appendingPathComponent("sample.gz")
        let dst = tempDir.appendingPathComponent("sample.bin")
        try gzipCompress(Data(repeating: 0x41, count: 4_096)).write(to: src)

        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try TinyASRGzip.decompressFile(at: src, to: dst)
        }
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError from cancelled decompressFile")
        } catch is CancellationError {
            #expect(!FileManager.default.fileExists(atPath: dst.path))
        }
    }

    @MainActor
    @Test func tinyASRSettingsDeclareActivationAndValidateLanguageAgainstPack() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let database = DictationStore(databaseURL: root.appendingPathComponent("test.db"))
        try database.migrateIfNeeded()
        let config = makeTestConfigStore(supportDirectory: root)
        config.save(AppConfig())
        let runtime = RuntimePaths(repoRoot: root, menuIcon: nil, appIcon: nil, bundlePath: nil)
        let controller = MuesliController(
            runtime: runtime,
            dictationStore: database,
            configStore: config
        )

        let definitions = controller.settingsDefinitions()
        let packSetting = try #require(definitions.first { $0.id == "tinyasr_pack" })
        let languageSetting = try #require(definitions.first { $0.id == "tinyasr_language" })

        #expect(packSetting.activation != nil)
        #expect(languageSetting.activation != nil)
        #expect(packSetting.activation?.compatibleChoices("zh") == [BackendOption.tinyASR.backend + ":" + BackendOption.tinyASR.model])

        controller.selectTinyASRPack(TinyASRPackCatalog.pack(id: "zh")!)
        let snapshot = languageSetting.snapshot(config: controller.config, source: .manualUI)
        #expect(snapshot.unavailable["auto"] == nil)
        #expect(snapshot.unavailable["zh-Hans"] == nil)
        #expect(snapshot.unavailable["ja"] != nil)
    }

    @Test func unpackArtifactsWritesVerifiedReceiptHandlesRecoveryAndDetectsCorruption() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-unpack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payloads: [(String, Data)] = [
            ("silero_vad.onnx", Data("ONNX-VAD-TEST-PAYLOAD".utf8)),
            ("tinylid.bin", Data("TINYLID-TEST-PAYLOAD".utf8)),
            ("tinypar.tpar", Data("TINYPAR-TEST-PAYLOAD".utf8)),
        ]
        for (name, plain) in payloads {
            let gz = try gzipCompress(plain)
            try gz.write(to: tempDir.appendingPathComponent(name + ".gz"))
        }

        let expected = payloads.map(\.0)
        #expect(!TinyASRBackend.isInstalled(in: tempDir, expectedFiles: expected))

        let manifest = try TinyASRBackend.unpackArtifacts(in: tempDir, expectedFiles: expected)
        #expect(manifest.files.count == 3)
        #expect(TinyASRBackend.isInstalled(in: tempDir, expectedFiles: expected))
        #expect(TinyASRBackend.verifyUnpackedIntegrity(in: tempDir, expectedFiles: expected))
        for (name, plain) in payloads {
            #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(name + ".gz").path))
            #expect(try Data(contentsOf: tempDir.appendingPathComponent(name)) == plain)
        }

        // Re-running unpack after .gz removal recovers cleanly.
        let recovered = try TinyASRBackend.unpackArtifacts(in: tempDir, expectedFiles: expected)
        #expect(recovered.files.count == 3)

        // Mutating bytes without changing size fails SHA-256 verification.
        var tampered = payloads[0].1
        tampered[0] ^= 0xFF
        try tampered.write(to: tempDir.appendingPathComponent(payloads[0].0))
        #expect(TinyASRBackend.isInstalled(in: tempDir, expectedFiles: expected))
        #expect(!TinyASRBackend.verifyUnpackedIntegrity(in: tempDir, expectedFiles: expected))

        // Duplicate receipt entries must be rejected instead of trapping.
        let duplicateReceipt = TinyASRBackend.UnpackedManifest(
            revision: TinyASRPackCatalog.revision,
            files: [manifest.files[0], manifest.files[0]]
        )
        let dupData = try JSONEncoder().encode(duplicateReceipt)
        try dupData.write(to: tempDir.appendingPathComponent(TinyASRBackend.unpackedReceiptName), options: .atomic)
        #expect(!TinyASRBackend.isInstalled(in: tempDir, expectedFiles: expected))
        #expect(!TinyASRBackend.verifyUnpackedIntegrity(in: tempDir, expectedFiles: expected))
    }

    @Test func normalizesSyntheticTrailingEllipsisOnFinalizedText() {
        #expect(TinyASRBackend.normalizeFinalEllipsis("The size is...", language: "en") == "The size is.")
        #expect(TinyASRBackend.normalizeFinalEllipsis("你好...", language: "zh-Hans") == "你好。")
        #expect(TinyASRBackend.normalizeFinalEllipsis("Hello...", language: "km") == "Hello")
        #expect(TinyASRBackend.normalizeFinalEllipsis("Hello?", language: "en") == "Hello?")
        #expect(TinyASRBackend.normalizeFinalEllipsis("Wait…", language: "en") == "Wait…")
        #expect(TinyASRBackend.normalizeFinalEllipsis("...", language: "en") == "...")
        #expect(TinyASRBackend.normalizeFinalEllipsis("foo....", language: "en") == "foo....")
    }

    @Test func availabilityContainsTinyASRWhenAnyPackIsDownloaded() {
        let availability = SettingsModelAvailability(downloadedTinyASRPackIDs: ["zh"])
        #expect(availability.contains(.tinyASR))
        #expect(!SettingsModelAvailability().contains(.tinyASR))
    }

    @Test func nativeStreamingSessionHandlesEmptyFinishAndOverrunAndCancellation() async {
        let emptySession = TinyASRNativeStreamingSession(
            openSession: { throw TinyASRError.invalidState("should not open for empty audio") },
            onUpdate: { _ in },
            onFailure: { _ in }
        )
        let emptyResult = await emptySession.finishForReuse()
        #expect(emptyResult.canReuse)
        #expect(emptyResult.text.isEmpty)

        let failureSignal = AsyncStream<Void>.makeStream()
        let failedSession = TinyASRNativeStreamingSession(
            openSession: { throw TinyASRError.invalidState("boom") },
            onUpdate: { _ in },
            onFailure: { _ in
                failureSignal.continuation.yield(())
                failureSignal.continuation.finish()
            }
        )
        failedSession.enqueue([Float](repeating: 0, count: TinyASRNativeStreamingSession.chunkSamples))
        let failedResult = await failedSession.finishForReuse()
        #expect(!failedResult.canReuse)
        #expect(failedResult.fallbackReason == .transcriptionFailed)
        var sawFailure = false
        for await _ in failureSignal.stream {
            sawFailure = true
            break
        }
        #expect(sawFailure)

        let cancelledSession = TinyASRNativeStreamingSession(
            openSession: { throw TinyASRError.invalidState("should cancel before opening") },
            onUpdate: { _ in },
            onFailure: { _ in }
        )
        cancelledSession.cancel()
        let cancelledResult = await cancelledSession.finishForReuse()
        #expect(!cancelledResult.canReuse)
        #expect(cancelledResult.fallbackReason == .cancelled)
    }

    @Test func rejectsCorruptModelFilesWithoutCrashing() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-invalid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let badASR = tempDir.appendingPathComponent("bad.tzf")
        let badVAD = tempDir.appendingPathComponent("silero_vad.onnx")
        try Data("not a model".utf8).write(to: badASR)
        try Data("not a vad".utf8).write(to: badVAD)

        #expect(throws: TinyASRError.self) {
            _ = try TinyASRRuntime(asrURL: badASR, vadURL: badVAD)
        }
    }

    @Test func contextBiasingIncludesEnabledVocabularyOnly() {
        var disabled = CustomWord(word: "DisabledTerm", kind: .vocabulary)
        disabled.isEnabled = false
        let words = [
            CustomWord(word: "Muesli", kind: .vocabulary),
            disabled,
            CustomWord(word: "my email", replacement: "a@b.com", kind: .shortcut),
        ]
        let ctx = TinyASRContextBuilder.context(from: words, enabled: true)
        #expect(ctx?.title == "Muesli")
        #expect(TinyASRContextBuilder.context(from: words, enabled: false) == nil)
    }

    @Test func appConfigDecodesPackLanguageAndMigratesLegacyPR923IDs() throws {
        let modern = Data(#"{"tinyasr_pack":"hi-mr-ur","tinyasr_language":"hi-Deva","stt_backend":"tinyasr","stt_model":"tinyasr"}"#.utf8)
        let decoded = try JSONDecoder().decode(AppConfig.self, from: modern)
        #expect(decoded.resolvedTinyASRPack.id == "hi-mr-ur")
        #expect(decoded.resolvedTinyASRLanguage == "hi-Deva")

        let invalid = Data(#"{"tinyasr_pack":"nonexistent","tinyasr_language":"ja"}"#.utf8)
        let fallback = try JSONDecoder().decode(AppConfig.self, from: invalid)
        #expect(fallback.resolvedTinyASRPack.id == TinyASRPackCatalog.defaultPackID)
        #expect(fallback.resolvedTinyASRLanguage == nil)

        let legacy = Data(#"{"stt_backend":"tinyasr","stt_model":"tinyasr-ru","meeting_transcription_backend":"tinyasr","meeting_transcription_model":"tinyasr-ru"}"#.utf8)
        let migrated = try JSONDecoder().decode(AppConfig.self, from: legacy)
        #expect(migrated.sttModel == BackendOption.tinyASR.model)
        #expect(migrated.meetingTranscriptionModel == BackendOption.tinyASR.model)
        #expect(migrated.resolvedTinyASRLanguage == "ru")

        #expect(NativeFileTranscriptionModel.supportsTinyASRPack("fr-de"))
        #expect(!NativeFileTranscriptionModel.supportsTinyASRPack("does-not-exist"))
        #expect(NativeFileTranscriptionModel.supportsTinyASRLanguage("zh-Hant", inPack: "zh"))
        #expect(!NativeFileTranscriptionModel.supportsTinyASRLanguage("ja", inPack: "zh"))
        #expect(NativeFileTranscriptionModel.supportsTinyASRLanguage("auto", inPack: "zh"))
    }

    @Test func progressiveOpenWordPromotionIsSmoothMonotonicAndHoldsBackEllipsis() async {
        let fake = FakeTinyASRIncrementalSession(
            isLanguageLocked: true,
            pushes: [
                TinyASRStreamingUpdate(
                    text: "Hello world...",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Hello", start: 0.0, end: 0.25),
                        TinyASRWord(text: "world...", start: 0.28, end: 0.52),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "Hello world today",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Hello", start: 0.0, end: 0.25),
                        TinyASRWord(text: "world", start: 0.28, end: 0.52),
                        TinyASRWord(text: "today", start: 0.56, end: 0.80),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "Hello world today is",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Hello", start: 0.0, end: 0.25),
                        TinyASRWord(text: "world", start: 0.28, end: 0.52),
                        TinyASRWord(text: "today", start: 0.56, end: 0.80),
                        TinyASRWord(text: "is", start: 0.84, end: 0.96),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "Hello world today is Okay,",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Hello", start: 0.0, end: 0.25),
                        TinyASRWord(text: "world", start: 0.28, end: 0.52),
                        TinyASRWord(text: "today", start: 0.56, end: 0.80),
                        TinyASRWord(text: "is", start: 0.84, end: 0.96),
                        TinyASRWord(text: "Okay,", start: 1.00, end: 1.24),
                    ],
                    tailWords: [TinyASRWord(text: "fine", start: 1.28, end: 1.44)],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "Hello world today is Okay fine",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Hello", start: 0.0, end: 0.25),
                        TinyASRWord(text: "world", start: 0.28, end: 0.52),
                        TinyASRWord(text: "today", start: 0.56, end: 0.80),
                        TinyASRWord(text: "is", start: 0.84, end: 0.96),
                        TinyASRWord(text: "Okay", start: 1.00, end: 1.24),
                        TinyASRWord(text: "fine", start: 1.28, end: 1.44),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
            ],
            final: TinyASRTranscription(
                text: "Hello world today is Okay fine.",
                words: [
                    TinyASRWord(text: "Hello", start: 0.0, end: 0.25),
                    TinyASRWord(text: "world", start: 0.28, end: 0.52),
                    TinyASRWord(text: "today", start: 0.56, end: 0.80),
                    TinyASRWord(text: "is", start: 0.84, end: 0.96),
                    TinyASRWord(text: "Okay", start: 1.00, end: 1.24),
                    TinyASRWord(text: "fine.", start: 1.28, end: 1.44),
                ],
                language: "en"
            )
        )

        let updatesBox = OSAllocatedUnfairLock(initialState: [BufferedTranscriptionUpdate]())
        let session = TinyASRNativeStreamingSession(
            openSession: { fake },
            onUpdate: { update in
                updatesBox.withLock { $0.append(update) }
            },
            onFailure: { _ in }
        )

        let chunk = [Float](repeating: 0, count: TinyASRNativeStreamingSession.chunkSamples)
        for i in 1...5 {
            session.enqueue(chunk)
            await fake.waitForPushCount(i)
        }
        let result = await session.finishForReuse()
        #expect(result.canReuse)
        #expect(result.text == "Hello world today is Okay fine.")

        let captured = updatesBox.withLock { $0 }

        // Committed prefix must be strictly monotonic across every emitted update.
        var previousCommitted = ""
        for update in captured {
            #expect(update.committedText.hasPrefix(previousCommitted))
            #expect(!update.committedText.contains("..."))
            previousCommitted = update.committedText
        }
        // First agreement promotes "Hello" before any sentence boundary occurs.
        #expect(captured.contains(where: { $0.committedText == "Hello" }))
        // Later pushes advance progressively through the open sentence.
        #expect(captured.contains(where: { $0.committedText == "Hello world today" }))
        // No duplicate words anywhere in committed + tail.
        for update in captured {
            #expect(!update.text.contains("Hello Hello"))
            #expect(!update.text.contains("Okay, Okay"))
        }
    }

    @Test func sentenceFreezeTransitionAndTinyParReplacePreserveReuseWithoutDuplication() async {
        let fake = FakeTinyASRIncrementalSession(
            isLanguageLocked: true,
            pushes: [
                TinyASRStreamingUpdate(
                    text: "First sentence.",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "First", start: 0.0, end: 0.2),
                        TinyASRWord(text: "sentence.", start: 0.25, end: 0.5),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "First sentence. Second",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "First", start: 0.0, end: 0.2),
                        TinyASRWord(text: "sentence.", start: 0.25, end: 0.5),
                        TinyASRWord(text: "Second", start: 0.6, end: 0.8),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "First sentence. Second line.",
                    committedWords: [
                        TinyASRWord(text: "First", start: 0.0, end: 0.2),
                        TinyASRWord(text: "sentence.", start: 0.25, end: 0.5),
                    ],
                    openWords: [
                        TinyASRWord(text: "Second", start: 0.6, end: 0.8),
                        TinyASRWord(text: "line.", start: 0.85, end: 1.1),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
            ],
            // Simulate tinypar inserting a paragraph break into previously committed text.
            final: TinyASRTranscription(
                text: "First sentence.\n\nSecond line.",
                words: [
                    TinyASRWord(text: "First", start: 0.0, end: 0.2),
                    TinyASRWord(text: "sentence.", start: 0.25, end: 0.5),
                    TinyASRWord(text: "\n\n", start: 0.5, end: 0.5, join: true),
                    TinyASRWord(text: "Second", start: 0.6, end: 0.8),
                    TinyASRWord(text: "line.", start: 0.85, end: 1.1),
                ],
                language: "en"
            )
        )

        let updatesBox = OSAllocatedUnfairLock(initialState: [BufferedTranscriptionUpdate]())
        let session = TinyASRNativeStreamingSession(
            openSession: { fake },
            onUpdate: { update in
                updatesBox.withLock { $0.append(update) }
            },
            onFailure: { _ in }
        )

        let chunk = [Float](repeating: 0, count: TinyASRNativeStreamingSession.chunkSamples)
        for i in 1...3 {
            session.enqueue(chunk)
            await fake.waitForPushCount(i)
        }
        let result = await session.finishForReuse()
        #expect(result.canReuse)
        #expect(result.fallbackReason == nil)
        #expect(result.diagnostics.qualityConcern == .committedTranscriptChanged)
        #expect(result.text == "First sentence.\n\nSecond line.")

        let captured = updatesBox.withLock { $0 }

        for update in captured {
            #expect(!update.text.contains("First sentence. First sentence."))
            #expect(!update.text.contains("First sentence.First sentence."))
        }
        #expect(captured.last?.committedText == "First sentence. Second")
    }

    @Test func autoDetectUnlockedGateSuppressesCommitsUntilLocked() async {
        let fake = FakeTinyASRIncrementalSession(
            isLanguageLocked: false,
            lockOnPushNumber: 3,
            pushes: [
                TinyASRStreamingUpdate(
                    text: "Bonjour tout",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Bonjour", start: 0.0, end: 0.25),
                        TinyASRWord(text: "tout", start: 0.30, end: 0.50),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "Bonjour tout le",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Bonjour", start: 0.0, end: 0.25),
                        TinyASRWord(text: "tout", start: 0.30, end: 0.50),
                        TinyASRWord(text: "le", start: 0.55, end: 0.65),
                    ],
                    tailWords: [],
                    events: [],
                    language: "en"
                ),
                TinyASRStreamingUpdate(
                    text: "Bonjour tout le monde",
                    committedWords: [],
                    openWords: [
                        TinyASRWord(text: "Bonjour", start: 0.0, end: 0.25),
                        TinyASRWord(text: "tout", start: 0.30, end: 0.50),
                        TinyASRWord(text: "le", start: 0.55, end: 0.65),
                        TinyASRWord(text: "monde", start: 0.70, end: 0.90),
                    ],
                    tailWords: [],
                    events: [],
                    language: "fr"
                ),
            ],
            final: TinyASRTranscription(
                text: "Bonjour tout le monde.",
                words: [
                    TinyASRWord(text: "Bonjour", start: 0.0, end: 0.25),
                    TinyASRWord(text: "tout", start: 0.30, end: 0.50),
                    TinyASRWord(text: "le", start: 0.55, end: 0.65),
                    TinyASRWord(text: "monde.", start: 0.70, end: 0.90),
                ],
                language: "fr"
            )
        )

        let updatesBox = OSAllocatedUnfairLock(initialState: [BufferedTranscriptionUpdate]())
        let session = TinyASRNativeStreamingSession(
            openSession: { fake },
            onUpdate: { update in
                updatesBox.withLock { $0.append(update) }
            },
            onFailure: { _ in }
        )

        let chunk = [Float](repeating: 0, count: TinyASRNativeStreamingSession.chunkSamples)
        for i in 1...3 {
            session.enqueue(chunk)
            await fake.waitForPushCount(i)
        }
        let result = await session.finishForReuse()
        #expect(result.canReuse)

        let captured = updatesBox.withLock { $0 }

        #expect(captured.count >= 3)
        #expect(captured[0].committedText.isEmpty)
        #expect(captured[1].committedText.isEmpty)
        #expect(captured[2].committedText == "Bonjour tout le")
    }

    @Test func joinedCJKSegmentsPreserveSpacingBeyondEightCharsAndSplitAcrossSpeakers() throws {
        let chars = ["我", "今", "天", "早", "上", "去", "了", "公", "司", "开", "会", "议"]
        let words = chars.enumerated().map { idx, ch in
            TinyASRWord(text: ch, start: Double(idx) * 0.1, end: Double(idx) * 0.1 + 0.08, join: idx > 0)
        }
        let segments = TinyASRBackend.speechWordSegments(from: words)
        #expect(segments.count == 12)
        #expect(segments[0].isCompleteWord)
        #expect(!segments[0].joinsPrevious)
        #expect(segments.dropFirst().allSatisfy { $0.isCompleteWord && $0.joinsPrevious })

        let fullText = chars.joined()
        let timed = try #require(MeetingRecordingTranscriber.timedWords(for: fullText, in: segments, offset: 0))
        #expect(timed.count == 12)
        #expect(timed.dropFirst().allSatisfy { $0.joinsPrevious })

        // Same speaker across 12 chars (> old 8-char heuristic limit) must produce zero spaces.
        let sameSpeaker = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: timed,
            diarizationSegments: [TimedSpeakerSegment(speakerId: "a", embedding: [], startTimeSeconds: 0, endTimeSeconds: 5, qualityScore: 1.0)],
            meetingStart: .now,
            conservativeSpeakerAttribution: true
        )
        #expect(sameSpeaker.contains("Speaker 1: \(fullText)"))

        // Speaker change mid-run splits cleanly at the exact character boundary.
        let splitSpeaker = TranscriptFormatter.merge(
            micSegments: [],
            systemSegments: timed,
            diarizationSegments: [
                TimedSpeakerSegment(speakerId: "a", embedding: [], startTimeSeconds: 0, endTimeSeconds: 0.6, qualityScore: 1.0),
                TimedSpeakerSegment(speakerId: "b", embedding: [], startTimeSeconds: 0.6, endTimeSeconds: 5, qualityScore: 1.0),
            ],
            meetingStart: .now,
            conservativeSpeakerAttribution: true
        )
        #expect(splitSpeaker.contains("Speaker 1: 我今天早上去"))
        #expect(splitSpeaker.contains("Speaker 2: 了公司开会议"))

        // Mic and system turn normalizers retain per-unit timings.
        let result = SpeechTranscriptionResult(text: fullText, segments: segments, words: segments)
        let micNormalized = MicTurnNormalizer.normalize(result: result, startTime: 10, endTime: 12)
        let sysNormalized = SystemTurnNormalizer.normalize(result: result, startTime: 10, endTime: 12)
        #expect(micNormalized.count == 12)
        #expect(sysNormalized.count == 12)
        #expect(micNormalized.dropFirst().allSatisfy { $0.joinsPrevious })
        #expect(sysNormalized.dropFirst().allSatisfy { $0.joinsPrevious })
    }

    @Test func openingLIDEvaluatesSilenceWithoutPrematurelyLocking() {
        let silentBuffer = [Float](repeating: 0.0, count: 25_600)
        let silentAction = TinyASRStreamingSession.evaluateOpeningLID(
            buffered: silentBuffer,
            detection: TinyASRLanguageDetection(code: "en", probability: 0.0, didDetectSpeech: false),
            currentLanguage: "en",
            threshold: 0.72,
            forceLock: false
        )
        #expect(silentAction == .trimSilenceTail([Float](repeating: 0.0, count: TinyASRStreamingSession.lidSilenceTailSamples)))

        let speechLow = TinyASRStreamingSession.evaluateOpeningLID(
            buffered: silentBuffer,
            detection: TinyASRLanguageDetection(code: "fr", probability: 0.55, didDetectSpeech: true),
            currentLanguage: "en",
            threshold: 0.72,
            forceLock: false
        )
        #expect(speechLow == .keepListening)

        let speechHighSwitch = TinyASRStreamingSession.evaluateOpeningLID(
            buffered: silentBuffer,
            detection: TinyASRLanguageDetection(code: "fr", probability: 0.85, didDetectSpeech: true),
            currentLanguage: "en",
            threshold: 0.72,
            forceLock: false
        )
        #expect(speechHighSwitch == .lock(shouldSwitch: true))

        let speechForced = TinyASRStreamingSession.evaluateOpeningLID(
            buffered: silentBuffer,
            detection: TinyASRLanguageDetection(code: "fr", probability: 0.55, didDetectSpeech: true),
            currentLanguage: "en",
            threshold: 0.72,
            forceLock: true
        )
        #expect(speechForced == .lock(shouldSwitch: false))
    }

    @Test func changedOpenWordsAfterStaticHoldDoNotCommitPrematurely() async {
        let staticSnapshot = TinyASRStreamingUpdate(
            text: "Hello",
            committedWords: [],
            openWords: [TinyASRWord(text: "Hello", start: 0.0, end: 0.25)],
            tailWords: [],
            events: [],
            language: "en"
        )
        let changedSnapshot = TinyASRStreamingUpdate(
            text: "Jello there",
            committedWords: [],
            openWords: [
                TinyASRWord(text: "Jello", start: 0.0, end: 0.25),
                TinyASRWord(text: "there", start: 0.30, end: 0.45),
            ],
            tailWords: [],
            events: [],
            language: "en"
        )
        let fake = FakeTinyASRIncrementalSession(
            isLanguageLocked: true,
            pushes: [staticSnapshot, staticSnapshot, staticSnapshot, changedSnapshot],
            final: TinyASRTranscription(
                text: "Jello there.",
                words: [
                    TinyASRWord(text: "Jello", start: 0.0, end: 0.25),
                    TinyASRWord(text: "there.", start: 0.30, end: 0.45),
                ],
                language: "en"
            )
        )

        let updatesBox = OSAllocatedUnfairLock(initialState: [BufferedTranscriptionUpdate]())
        let session = TinyASRNativeStreamingSession(
            openSession: { fake },
            onUpdate: { update in
                updatesBox.withLock { $0.append(update) }
            },
            onFailure: { _ in }
        )

        let chunk = [Float](repeating: 0, count: TinyASRNativeStreamingSession.chunkSamples)
        for i in 1...4 {
            session.enqueue(chunk)
            await fake.waitForPushCount(i)
        }
        // Push 4 changed "Hello" -> "Jello" after the previous snapshot sat for 0.96 s.
        // Without requiring !openChanged on maturity, "Jello" would commit immediately.
        let beforeFinish = updatesBox.withLock { $0 }
        #expect(beforeFinish.allSatisfy { $0.committedText.isEmpty })

        let result = await session.finishForReuse()
        #expect(result.canReuse)
        #expect(result.text == "Jello there.")
    }

    @Test func fileLIDTrimsLeadingSilenceWithoutLockingUntilSpeechArrives() {
        let silent32s = [Float](repeating: 0.0, count: TinyASRRuntime.sampleRate * 32)
        let trim = TinyASRRuntime.evaluateFileLID(
            buffered: silent32s,
            detection: TinyASRLanguageDetection(code: "en", probability: 0.0, didDetectSpeech: false)
        )
        #expect(trim == .trimSilence(
            droppedCount: TinyASRRuntime.sampleRate * 30,
            retained: [Float](repeating: 0.0, count: TinyASRRuntime.fileLIDSilenceTailSamples)
        ))

        let speech3s = [Float](repeating: 0.1, count: TinyASRRuntime.sampleRate * 3)
        #expect(TinyASRRuntime.evaluateFileLID(
            buffered: speech3s,
            detection: TinyASRLanguageDetection(code: "fr", probability: 0.55, didDetectSpeech: true)
        ) == .keepBuffering)

        #expect(TinyASRRuntime.evaluateFileLID(
            buffered: speech3s,
            detection: TinyASRLanguageDetection(code: "fr", probability: 0.82, didDetectSpeech: true)
        ) == .resolve("fr"))

        let speech30s = [Float](repeating: 0.1, count: TinyASRRuntime.sampleRate * 30)
        #expect(TinyASRRuntime.evaluateFileLID(
            buffered: speech30s,
            detection: TinyASRLanguageDetection(code: "fr", probability: 0.55, didDetectSpeech: true)
        ) == .resolve("fr"))
    }

    private func gzipCompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw TinyASRError.gzipFailed("deflateInit2 failed") }
        defer { deflateEnd(&stream) }

        var output = Data()
        let bufferSize = 16_384
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        try data.withUnsafeBytes { rawIn in
            if let base = rawIn.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(rawIn.count)
            }
            var ret: Int32 = Z_OK
            repeat {
                ret = buffer.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else {
                        return Z_MEM_ERROR
                    }
                    stream.next_out = outBase
                    stream.avail_out = uInt(bufferSize)
                    return deflate(&stream, Z_FINISH)
                }
                let produced = bufferSize - Int(stream.avail_out)
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
            } while ret == Z_OK
            guard ret == Z_STREAM_END else {
                throw TinyASRError.gzipFailed("deflate failed with \(ret)")
            }
        }
        return output
    }
}

private final class FakeTinyASRIncrementalSession: TinyASRIncrementalSession, @unchecked Sendable {
    private struct State {
        var locked: Bool
        var pushIndex = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state: OSAllocatedUnfairLock<State>
    private let lockOnPushNumber: Int?
    private let pushes: [TinyASRStreamingUpdate]
    private let finalResult: TinyASRTranscription

    init(
        isLanguageLocked: Bool,
        lockOnPushNumber: Int? = nil,
        pushes: [TinyASRStreamingUpdate],
        final: TinyASRTranscription
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(locked: isLanguageLocked))
        self.lockOnPushNumber = lockOnPushNumber
        self.pushes = pushes
        self.finalResult = final
    }

    var isLanguageLocked: Bool {
        state.withLock { $0.locked }
    }

    func waitForPushCount(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { s -> Bool in
                if s.pushIndex >= count { return true }
                s.waiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func push(_ samples: [Float]) -> TinyASRStreamingUpdate {
        let (current, readyWaiters) = state.withLock { s -> (Int, [CheckedContinuation<Void, Never>]) in
            let current = s.pushIndex
            s.pushIndex += 1
            if let lockOnPushNumber, s.pushIndex >= lockOnPushNumber {
                s.locked = true
            }
            let ready = s.waiters.filter { s.pushIndex >= $0.target }.map(\.continuation)
            s.waiters.removeAll { s.pushIndex >= $0.target }
            return (current, ready)
        }
        for waiter in readyWaiters {
            waiter.resume()
        }
        if current < pushes.count {
            return pushes[current]
        }
        return pushes.last ?? TinyASRStreamingUpdate(
            text: "",
            committedWords: [],
            openWords: [],
            tailWords: [],
            events: [],
            language: finalResult.language
        )
    }

    func finish() -> TinyASRTranscription {
        finalResult
    }
}
