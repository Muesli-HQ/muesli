import Foundation
import Testing
@testable import MuesliNativeApp

@Suite("MuesliProASR Performance")
struct MuesliProASRPerformanceTests {
    #if arch(arm64)
    @Test("Encoder config uses single n96 function and causal planner covers arbitrary lengths")
    func singleN96CausalPlanner() {
        #expect(MuesliProASRConfig.offlineEncoderTokens == [96])
        let frames = 1200 // 12 seconds -> 150 tokens across 2 n96 calls
        var data = [Float](repeating: 0, count: LFM3AudioMelBuffer.mels * frames)
        for m in 0..<LFM3AudioMelBuffer.mels {
            for t in 0..<frames {
                data[m * frames + t] = Float(m * 10_000 + t)
            }
        }
        let mel = LFM3AudioMelBuffer(data: data, frames: frames)
        let slice = mel.columns(10, 20)
        #expect(slice.frames == 10)
        #expect(slice.data[0] == Float(10))
        #expect(slice.data[10 + 5] == Float(10_015))

        var combined = LFM3AudioMelBuffer()
        combined.append(mel.columns(0, 5))
        combined.append(mel.columns(5, 12))
        #expect(combined.frames == 12)
        #expect(combined.data[11] == Float(11))
        #expect(combined.data[12 + 7] == Float(10_007))

        var planner = LFM3AudioEncoderPlanner(tokensPerCall: 96)
        let calls = planner.push(mel, isFinal: true)
        #expect(calls.count == 2)
        #expect(calls[0].outputRows == 96)
        #expect(calls[1].outputRows == 54)
        #expect(planner.tokens == 150)
    }

    @Test("Packed UInt64 BPE tokenizer encodes, merges, and decodes accurately")
    func packedBPETokenizerRoundTrip() throws {
        // Minimal byte-level BPE tokenizer covering 'a', 'b', 'c', 'ab', 'abc', and an added special token.
        var vocab: [String: Int] = [:]
        var bytes: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var chars = bytes
        var extra = 0
        for b in 0..<256 where !bytes.contains(b) {
            bytes.append(b)
            chars.append(256 + extra)
            extra += 1
        }
        for (idx, c) in chars.enumerated() {
            let s = String(Unicode.Scalar(UInt32(c))!)
            vocab[s] = idx
        }
        let nextId = vocab.count
        vocab["ab"] = nextId
        vocab["abc"] = nextId + 1
        let json: [String: Any] = [
            "model": [
                "type": "BPE",
                "ignore_merges": false,
                "vocab": vocab,
                "merges": [["a", "b"], ["ab", "c"]],
            ],
            "added_tokens": [
                ["id": nextId + 2, "content": "<|im_end|>", "special": true],
            ],
        ]
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-bpe-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let url = tmpDir.appendingPathComponent("tokenizer.json")
        let cacheDir = tmpDir.appendingPathComponent("cache", isDirectory: true)
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let tok = try MuesliProASRTokenizer(url: url, cacheDirectory: cacheDir)
        let ids = tok.encode("abc<|im_end|>ab")
        #expect(ids == [Int32(nextId + 1), Int32(nextId + 2), Int32(nextId)])
        #expect(tok.decode(ids, skipSpecial: true) == "abcab")
        #expect(tok.decode(ids, skipSpecial: false) == "abc<|im_end|>ab")

        // Verify the binary cache file was atomically materialized on cold start (no leftover tmp files).
        let cacheFiles = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        let binFiles = cacheFiles.filter { $0.lastPathComponent.hasPrefix("lfm3-tok-") && $0.lastPathComponent.hasSuffix(".bin") }
        #expect(binFiles.count == 1)
        #expect(cacheFiles.count == 1)

        // Second load hits the OS-invariant binary cache and must produce identical tokens.
        let tokCached = try MuesliProASRTokenizer(url: url, cacheDirectory: cacheDir)
        #expect(tokCached.encode("abc<|im_end|>ab") == ids)
        #expect(tokCached.decode(ids, skipSpecial: true) == "abcab")
        #expect(tokCached.decode(ids, skipSpecial: false) == "abc<|im_end|>ab")

        // Corrupting the binary cache must fall back cleanly to JSON and heal the cache.
        try Data("corrupt-cache".utf8).write(to: binFiles[0])
        let tokHealed = try MuesliProASRTokenizer(url: url, cacheDirectory: cacheDir)
        #expect(tokHealed.encode("abc<|im_end|>ab") == ids)
    }

    @Test("MuesliProASRModel bifurcates Metal 4 vs MLX plans and preserves MLX fallback")
    func metalAndMLXPlanBifurcation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("muesli-pro-metal-plan-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Verify pinned v2 repos while preserving v1 cache folder names
        #expect(MuesliProASRModel.pro.metalRepository == "Muesli-HQ/muesli-pro-asr-v2-metal-q8")
        #expect(MuesliProASRModel.lite.metalRepository == "Muesli-HQ/muesli-lite-asr-v2-metal-q4")
        #expect(MuesliProASRModel.pro.metalCacheFolderName == "muesli-pro-asr-v1-metal-q8")
        #expect(MuesliProASRModel.lite.metalCacheFolderName == "muesli-lite-asr-v1-metal-q4")
        #expect(MuesliProASRModel.pro.metalRevision.count == 40)
        #expect(MuesliProASRModel.lite.metalRevision.count == 40)

        let encPlan = MuesliProASRModel.encoderPlan(modelsRoot: root)
        for rel in [
            "coreml/AudioEncoder-fp16.mlmodelc/coremldata.bin",
            "coreml/AudioEncoder-fp16.mlmodelc/metadata.json",
            "coreml/AudioEncoder-fp16.mlmodelc/model.mil",
            "coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin",
            "assets/config.json",
        ] {
            let fileURL = encPlan.cacheDirectory.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([0x01]).write(to: fileURL)
        }

        // Fresh install selects the platform-preferred decoder plan (Metal 4 on macOS 26+, MLX on macOS 15).
        #expect(MuesliProASRModel.pro.plans(modelsRoot: root).map(\.modelID) == [MuesliProASRModel.pro.decoderPlan(modelsRoot: root).modelID])

        // Populate only the legacy MLX Pro bundle: must be detected as locally available on all macOS versions,
        // and plans() must keep using the installed MLX bundle instead of forcing a surprise Metal download.
        let mlxPro = MuesliProASRModel.pro.mlxDecoderPlan(modelsRoot: root)
        try FileManager.default.createDirectory(at: mlxPro.cacheDirectory, withIntermediateDirectories: true)
        for f in ["config.json", "model.safetensors", "tokenizer.json", "LICENSE"] {
            try Data([0x01]).write(to: mlxPro.cacheDirectory.appendingPathComponent(f))
        }
        #expect(MuesliProASRModel.pro.isAvailableLocally(modelsRoot: root))
        #expect(MuesliProASRModel.pro.resolvedDecoderDirectory(modelsRoot: root)?.standardizedFileURL.path == mlxPro.cacheDirectory.standardizedFileURL.path)
        #expect(MuesliProASRModel.pro.plans(modelsRoot: root).map(\.modelID) == [mlxPro.modelID])
        #expect(!MuesliProASRModel.isMetalBundle(at: mlxPro.cacheDirectory))

        // Populate Metal Pro bundle too: on macOS 26+ (when prefersMetal4Runtime is true), Metal takes precedence.
        let metalPro = MuesliProASRModel.pro.metalDecoderPlan(modelsRoot: root)
        try FileManager.default.createDirectory(at: metalPro.cacheDirectory, withIntermediateDirectories: true)
        for f in ["weights.bin", "index.json", "tokenizer.json", "LICENSE"] {
            try Data([0x01]).write(to: metalPro.cacheDirectory.appendingPathComponent(f))
        }
        #expect(MuesliProASRModel.isMetalBundle(at: metalPro.cacheDirectory))
        if MuesliProASRModel.prefersMetal4Runtime {
            #expect(MuesliProASRModel.pro.resolvedDecoderDirectory(modelsRoot: root)?.standardizedFileURL.path == metalPro.cacheDirectory.standardizedFileURL.path)
            #expect(MuesliProASRModel.pro.decoderPlan(modelsRoot: root).modelID == metalPro.modelID)
            #expect(MuesliProASRModel.pro.plans(modelsRoot: root).map(\.modelID) == [metalPro.modelID])
        } else {
            #expect(MuesliProASRModel.pro.resolvedDecoderDirectory(modelsRoot: root)?.standardizedFileURL.path == mlxPro.cacheDirectory.standardizedFileURL.path)
            #expect(MuesliProASRModel.pro.decoderPlan(modelsRoot: root).modelID == mlxPro.modelID)
            #expect(MuesliProASRModel.pro.plans(modelsRoot: root).map(\.modelID) == [mlxPro.modelID])
        }

        // Install a sibling Metal Lite bundle: deleting Pro must preserve the shared encoder.
        let metalLite = MuesliProASRModel.lite.metalDecoderPlan(modelsRoot: root)
        try FileManager.default.createDirectory(at: metalLite.cacheDirectory, withIntermediateDirectories: true)
        for f in ["weights.bin", "index.json", "tokenizer.json", "LICENSE"] {
            try Data([0x01]).write(to: metalLite.cacheDirectory.appendingPathComponent(f))
        }
        try MuesliProASRModel.pro.deleteOwnedArtifacts(modelsRoot: root)
        #expect(!MuesliProASRModel.pro.isAvailableLocally(modelsRoot: root))
        #expect(!FileManager.default.fileExists(atPath: metalPro.cacheDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: mlxPro.cacheDirectory.path))
        #expect(FileManager.default.fileExists(atPath: encPlan.cacheDirectory.path))

        // Deleting the last sibling (Lite) removes the shared encoder too.
        try MuesliProASRModel.lite.deleteOwnedArtifacts(modelsRoot: root)
        #expect(!FileManager.default.fileExists(atPath: metalLite.cacheDirectory.path))
        #expect(!FileManager.default.fileExists(atPath: encPlan.cacheDirectory.path))
    }
    #endif
}
