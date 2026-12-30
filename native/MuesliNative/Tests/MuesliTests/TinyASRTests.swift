import CryptoKit
import Foundation
import MuesliCore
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
        #expect(segments.map(\.text) == ["Hello,", " world.", "Next"])
        #expect(segments.allSatisfy { $0.isCompleteWord })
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
