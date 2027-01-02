import Foundation
import Testing
#if arch(arm64)
import CohereMetal
#endif

@Suite("CohereDFlash")
struct CohereDFlashTests {
    #if arch(arm64)
    private func sampleTargetConfig() throws -> CohereMetal.Model.Config {
        let json = """
        {
          "model": "cohere-transcribe-2.0-nano",
          "mel": {
            "n_fft": 512,
            "hop": 160,
            "win": 400,
            "bins": 128,
            "preemphasis": 0.97,
            "log_guard": 5.960464477539063e-08,
            "norm_eps": 1e-05,
            "max_clip_s": 35.0,
            "overlap_s": 2.0,
            "min_energy_window": 1600
          },
          "encoder": {
            "layers": 18,
            "dim": 768,
            "heads": 12,
            "ffn": 3072,
            "conv_kernel": 9,
            "eps": 1e-05,
            "rope_theta": 10000.0
          },
          "decoder": {
            "layers": 8,
            "dim": 1024,
            "heads": 8,
            "kv_heads": 4,
            "head_dim": 128,
            "ffn": 4096,
            "vocab": 16384,
            "max_positions": 1024,
            "eps": 1e-05,
            "rope_theta": 10000.0
          },
          "eos": 3,
          "max_length": 512,
          "prompts": {
            "en": { "clean": [13764, 7, 4, 5, 222, 62], "verbatim": [13764, 7, 4, 5, 221, 62] }
          }
        }
        """
        return try JSONDecoder().decode(CohereMetal.Model.Config.self, from: Data(json.utf8))
    }

    private func buildValidDraftIndex() -> (config: [String: Any], tensors: [String: [String: Any]], fileLength: Int) {
        let d = 1024
        let qkvRows = (8 + 2 * 4) * 128 // 2048
        let ffn = 4096
        let vocab = 16384
        let topK = 16
        let rank = 128
        let convProjRows = 4 * d / 16   // 256
        let numLayers = 2
        let ctxLayers = [0, 3, 7]

        var offset = 0
        var tensors: [String: [String: Any]] = [:]

        func align(_ n: Int, to a: Int) -> Int { (n + a - 1) & ~(a - 1) }
        func add(_ name: String, shape: [Int], dtype: String, byteCount: Int) {
            offset = align(offset, to: 256)
            tensors[name] = ["offset": offset, "shape": shape, "dtype": dtype]
            offset += byteCount
        }
        func addQ4(_ name: String, rows: Int, cols: Int) {
            add(name, shape: [rows, cols], dtype: "q4", byteCount: rows * (cols / 2))
            add(name + ".s", shape: [rows, cols / 32, 2], dtype: "f16", byteCount: rows * (cols / 32) * 4)
        }
        func addI8(_ name: String, rows: Int, cols: Int) {
            add(name, shape: [rows, cols], dtype: "i8", byteCount: rows * cols)
            add(name + ".s", shape: [rows], dtype: "f32", byteCount: rows * 4)
        }

        add("hidden_norm", shape: [d], dtype: "f32", byteCount: d * 4)
        add("mask_embed", shape: [d], dtype: "f32", byteCount: d * 4)
        add("final_norm", shape: [d], dtype: "f32", byteCount: d * 4)
        addI8("sel.gate.w", rows: rank, cols: d)
        addI8("sel.prev", rows: vocab, cols: rank)
        addI8("sel.next", rows: vocab, cols: rank)

        for i in 0..<ctxLayers.count {
            addQ4("fc.\(i).w", rows: d, cols: d)
        }

        for j in 0..<numLayers {
            addQ4("l.\(j).self.qkv.w", rows: qkvRows, cols: d)
            addQ4("l.\(j).self.o.w", rows: d, cols: d)
            add("l.\(j).self.qn", shape: [128], dtype: "f32", byteCount: 128 * 4)
            add("l.\(j).self.kn", shape: [128], dtype: "f32", byteCount: 128 * 4)
            addQ4("l.\(j).cross.q.w", rows: d, cols: d)
            addQ4("l.\(j).cross.o.w", rows: d, cols: d)
            add("l.\(j).cross.qn", shape: [128], dtype: "f32", byteCount: 128 * 4)
            addQ4("l.\(j).mlp.gu.w", rows: 2 * ffn, cols: d)
            addQ4("l.\(j).mlp.down.w", rows: d, cols: ffn)
            add("l.\(j).self.norm", shape: [d], dtype: "f32", byteCount: d * 4)
            add("l.\(j).cross.norm", shape: [d], dtype: "f32", byteCount: d * 4)
            add("l.\(j).ffn.norm", shape: [d], dtype: "f32", byteCount: d * 4)
            for sub in ["self", "cross", "ffn"] {
                add("l.\(j).\(sub).conv.base", shape: [2, 2, d], dtype: "f16", byteCount: 2 * 2 * d * 2)
                addI8("l.\(j).\(sub).conv.proj.w", rows: convProjRows, cols: d)
            }
        }

        let pageSize = Int(getpagesize())
        let fileLength = align(offset, to: pageSize)
        let config: [String: Any] = [
            "format_version": 2,
            "target_num_layers": 8,
            "target_layers": [2, 6],
            "context_layers": ctxLayers,
            "num_hidden_layers": numLayers,
            "num_proposals": 15,
            "hidden_size": d,
            "num_attention_heads": 8,
            "num_key_value_heads": 4,
            "head_dim": 128,
            "intermediate_size": ffn,
            "rms_norm_eps": 1e-5,
            "rope_theta": 10000.0,
            "vocab_size": vocab,
            "eos_token_id": 3,
            "conv_taps": 2,
            "conv_group": 16,
            "selector_top_k": topK,
            "selector_rank": rank,
        ]
        return (config, tensors, fileLength)
    }

    private func encodeIndex(config: [String: Any], tensors: [String: [String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["config": config, "tensors": tensors])
    }

    @Test("DFlash.validate accepts valid index and rejects incompatible config, bounds, dtype, and alignment")
    func validateRejectsMalformedDraftIndexes() throws {
        let targetConfig = try sampleTargetConfig()
        let base = buildValidDraftIndex()

        // Valid index passes.
        let validData = try encodeIndex(config: base.config, tensors: base.tensors)
        let parsed = try DFlash.validate(indexData: validData, targetConfig: targetConfig, fileLength: base.fileLength)
        #expect(parsed.num_hidden_layers == 2)
        #expect(parsed.num_proposals == 15)

        // Wrong format_version fails.
        var badVersion = base.config
        badVersion["format_version"] = 1
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: badVersion, tensors: base.tensors),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }

        // Mismatched target_num_layers fails.
        var badLayers = base.config
        badLayers["target_num_layers"] = 16
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: badLayers, tensors: base.tensors),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }

        // Out-of-range target_layers fails.
        var badTargetLayer = base.config
        badTargetLayer["target_layers"] = [2, 8]
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: badTargetLayer, tensors: base.tensors),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }

        // Truncated file length (tensor exceeds bounds) fails.
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: validData,
                targetConfig: targetConfig,
                fileLength: base.fileLength - Int(getpagesize())
            )
        }

        // Misaligned tensor offset fails.
        var badAlign = base.tensors
        var normEntry = try #require(badAlign["hidden_norm"])
        normEntry["offset"] = (normEntry["offset"] as? Int ?? 0) + 4
        badAlign["hidden_norm"] = normEntry
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: base.config, tensors: badAlign),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }

        // Wrong dtype on weight matrix fails.
        var badDtype = base.tensors
        var qkvEntry = try #require(badDtype["l.0.self.qkv.w"])
        qkvEntry["dtype"] = "f32"
        badDtype["l.0.self.qkv.w"] = qkvEntry
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: base.config, tensors: badDtype),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }

        // Selector embeddings must remain i8 (q4 rejected).
        var q4Selector = base.tensors
        var selPrevEntry = try #require(q4Selector["sel.prev"])
        selPrevEntry["dtype"] = "q4"
        q4Selector["sel.prev"] = selPrevEntry
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: base.config, tensors: q4Selector),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }

        // Missing required tensor fails.
        var missingTensor = base.tensors
        missingTensor.removeValue(forKey: "hidden_norm")
        #expect(throws: EngineError.self) {
            _ = try DFlash.validate(
                indexData: try encodeIndex(config: base.config, tensors: missingTensor),
                targetConfig: targetConfig,
                fileLength: base.fileLength
            )
        }
    }

    @Test("DFlash.sidecarPresent requires both draft_index.json and draft.bin")
    func sidecarDetectionRequiresBothFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dflash-sidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(!DFlash.sidecarPresent(in: dir))
        try Data("{}".utf8).write(to: dir.appendingPathComponent(DFlash.indexFilename))
        #expect(!DFlash.sidecarPresent(in: dir))
        try Data([0x00]).write(to: dir.appendingPathComponent(DFlash.weightsFilename))
        #expect(DFlash.sidecarPresent(in: dir))
        try FileManager.default.removeItem(at: dir.appendingPathComponent(DFlash.indexFilename))
        #expect(!DFlash.sidecarPresent(in: dir))
    }

    @Test("DFlash engine loads locally cached Nano bundle with fallback and greedy parity when available")
    func localNanoDFlashRuntimeSmoke() throws {
        guard #available(macOS 26, *) else { return }
        let fm = FileManager.default
        let baseDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FluidAudio/Models/cohere-transcribe-2.0-nano-metal-q8q4", isDirectory: true)
        guard fm.fileExists(atPath: baseDir.appendingPathComponent("weights.bin").path) else {
            return
        }

        // Auto-detected corrupt sidecar in folder must gracefully fall back to baseline (dflash == nil).
        let corruptDir = fm.temporaryDirectory.appendingPathComponent("dflash-corrupt-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: corruptDir) }
        for file in ["weights.bin", "index.json", "vocab.json", "alignment.json"] {
            try fm.createSymbolicLink(at: corruptDir.appendingPathComponent(file), withDestinationURL: baseDir.appendingPathComponent(file))
        }
        try Data("{\"broken\": true}".utf8).write(to: corruptDir.appendingPathComponent(DFlash.indexFilename))
        try Data(repeating: 0, count: Int(getpagesize())).write(to: corruptDir.appendingPathComponent(DFlash.weightsFilename))

        let fallbackEngine = try CohereMetal.Engine(folder: corruptDir)
        #expect(fallbackEngine.dflash == nil)
        // Explicit draftFolder must throw rather than silently ignore a broken sidecar.
        #expect(throws: Error.self) {
            _ = try CohereMetal.Engine(folder: baseDir, draftFolder: corruptDir)
        }

        // If a real Nano DFlash sidecar is available locally (live cache or export dir), verify GPU execution.
        let sidecarDir: URL? = [
            baseDir,
            URL(fileURLWithPath: "/tmp/dflash-export/nano-q4", isDirectory: true),
        ].first { DFlash.sidecarPresent(in: $0) }
        guard let sidecarDir else { return }

        let engine = try CohereMetal.Engine(folder: baseDir, draftFolder: sidecarDir)
        let df = try #require(engine.dflash)
        #expect(df.proposals == 15)
        try engine.keepWarm()

        // Silence produces empty text cleanly with DFlash enabled.
        let silence = [Float](repeating: 0, count: 16_000)
        engine.useDFlash = true
        let (silentText, _) = try engine.transcribe(silence, mode: .clean, language: "en")
        #expect(silentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // Compare DFlash vs baseline on a deterministic tone/chirp burst (must not crash and remain finite/consistent).
        var audio = [Float](repeating: 0, count: 24_000)
        for i in 0..<audio.count {
            audio[i] = 0.05 * sin(Float(i) * 0.12)
        }
        engine.useDFlash = false
        let (baseClean, _) = try engine.transcribe(audio, mode: .clean, language: "en")
        let (baseAuto, _) = try engine.transcribe(audio, mode: .clean, language: "auto")
        let baseTimed = try engine.transcribe(audio, mode: .verbatim, language: "en", timestamps: true)

        engine.useDFlash = true
        let (dfClean, _) = try engine.transcribe(audio, mode: .clean, language: "en")
        let (dfAuto, _) = try engine.transcribe(audio, mode: .clean, language: "auto")
        let dfTimed = try engine.transcribe(audio, mode: .verbatim, language: "en", timestamps: true)

        #expect(dfClean == baseClean)
        #expect(dfAuto == baseAuto)
        #expect(dfTimed.text == baseTimed.text)
    }
    #endif
}
