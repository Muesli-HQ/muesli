import Foundation
import Testing
@testable import BodhanMetal
@testable import MuesliNativeApp

struct BodhanMetalDecoderTests {
    @Test func missingSafetensorsThrowsMissingWeights() throws {
        let missing = URL(fileURLWithPath: "/tmp/nonexistent-bodhan-metal-\(UUID().uuidString).safetensors")
        do {
            _ = try SafetensorsFile(url: missing)
            Issue.record("Expected missingWeights error")
        } catch BodhanMetalError.missingWeights {
            // Expected
        }
    }

    @Test func corruptAndOverflowingSafetensorsHeadersThrowInvalidWeights() throws {
        for rawLen: UInt64 in [0xFFFFFFFF_FFFFFFFF, UInt64(Int.max), 0x00000000_FFFFFFFF] {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("bodhan-corrupt-\(UUID().uuidString).safetensors")
            var data = Data()
            var le = rawLen.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            data.append(0x7B)
            try data.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                _ = try SafetensorsFile(url: tmp)
                Issue.record("Expected invalidWeights error for headerLen=\(rawLen)")
            } catch BodhanMetalError.invalidWeights {
                // Expected
            }
        }
    }

    @Test func emptySafetensorsHeaderThrowsInvalidWeights() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("bodhan-empty-\(UUID().uuidString).safetensors")
        var data = Data()
        var len = UInt64(2).littleEndian
        withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
        data.append(contentsOf: "{}".utf8)
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            _ = try BodhanMetalEngine(safetensorsURL: tmp, isQuantizedInt8: true)
            Issue.record("Expected invalidWeights tensor-count error")
        } catch BodhanMetalError.invalidWeights(let message) {
            #expect(message.contains("Expected 1114 tensors"))
        }
    }

    @Test @available(macOS 15, *)
    func benchmarkAndParityAgainstMLXWhenEnabled() throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_BODHAN_METAL_BENCH"] == "1" else { return }
        let modelRoot = BodhanModel.flexInt8.directory
        guard FileManager.default.fileExists(atPath: modelRoot.path) else {
            Issue.record("Bodhan Flex Lite not cached at \(modelRoot.path)")
            return
        }
        let audioDirPath = ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_AUDIO_DIR"]
            ?? "/Users/pranavhari/Desktop/hacks/indicASR/bodhan-int8/audio"
        let audioDir = URL(fileURLWithPath: audioDirPath)
        guard FileManager.default.fileExists(atPath: audioDir.path) else {
            Issue.record("Benchmark audio directory not found at \(audioDir.path) (set MUESLI_BODHAN_BENCH_AUDIO_DIR)")
            return
        }
        let files = try FileManager.default.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "f32" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let rawLimit = Int(ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_LIMIT"] ?? "10") ?? 10
        let limit = try #require(rawLimit > 0 ? rawLimit : nil, "MUESLI_BODHAN_BENCH_LIMIT must be positive")
        let clips = Array(files.prefix(limit))
        try #require(!clips.isEmpty, "No .f32 benchmark clips found in \(audioDir.path)")

        func loadSamples(_ url: URL) throws -> [Float] {
            let data = try Data(contentsOf: url)
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }

        let previousRuntime = ProcessInfo.processInfo.environment["MUESLI_BODHAN_DECODER_RUNTIME"]
        defer {
            if let previousRuntime {
                setenv("MUESLI_BODHAN_DECODER_RUNTIME", previousRuntime, 1)
            } else {
                unsetenv("MUESLI_BODHAN_DECODER_RUNTIME")
            }
        }

        // Load Metal runtime and assert it did not fall back to MLX
        setenv("MUESLI_BODHAN_DECODER_RUNTIME", "metal", 1)
        let metalRT = try BodhanCoreML(root: modelRoot, model: .flexInt8)
        try #require(metalRT.selectedDecoderRuntime == "metal", "Expected Metal decoder runtime, got \(metalRT.selectedDecoderRuntime)")
        try metalRT.warmupEncoderShapes()
        let warmupSamples = try loadSamples(clips[0])
        _ = try metalRT.transcribe(samples: warmupSamples, language: "hi", outputMode: .mixed)

        var metalResults: [(name: String, text: String, encMs: Double, crossMs: Double, decMs: Double, tokens: Int)] = []
        for url in clips {
            let samples = try loadSamples(url)
            let r = try metalRT.transcribe(samples: samples, language: "hi", outputMode: .mixed)
            try #require(r.decoderRuntime == "metal", "Metal benchmark clip fell back to \(r.decoderRuntime)")
            metalResults.append((url.lastPathComponent, r.text, r.encoderSeconds * 1000, r.crossSeconds * 1000, r.decodeSeconds * 1000, r.tokens))
        }

        // Load MLX runtime
        setenv("MUESLI_BODHAN_DECODER_RUNTIME", "mlx", 1)
        let mlxRT = try BodhanCoreML(root: modelRoot, model: .flexInt8)
        try #require(mlxRT.selectedDecoderRuntime == "mlx", "Expected MLX decoder runtime, got \(mlxRT.selectedDecoderRuntime)")
        try mlxRT.warmupEncoderShapes()
        _ = try mlxRT.transcribe(samples: warmupSamples, language: "hi", outputMode: .mixed)

        var mlxResults: [(name: String, text: String, encMs: Double, crossMs: Double, decMs: Double, tokens: Int)] = []
        for url in clips {
            let samples = try loadSamples(url)
            let r = try mlxRT.transcribe(samples: samples, language: "hi", outputMode: .mixed)
            try #require(r.decoderRuntime == "mlx", "MLX benchmark clip used unexpected runtime \(r.decoderRuntime)")
            mlxResults.append((url.lastPathComponent, r.text, r.encoderSeconds * 1000, r.crossSeconds * 1000, r.decodeSeconds * 1000, r.tokens))
        }

        var exactMatches = 0
        var metalDecTotal = 0.0
        var mlxDecTotal = 0.0
        var metalCrossTotal = 0.0
        var mlxCrossTotal = 0.0
        var metalTotalTokens = 0
        var mlxTotalTokens = 0

        for i in clips.indices {
            let m = metalResults[i]
            let x = mlxResults[i]
            let same = (m.text == x.text)
            if same { exactMatches += 1 }
            metalDecTotal += m.decMs
            mlxDecTotal += x.decMs
            metalCrossTotal += m.crossMs
            mlxCrossTotal += x.crossMs
            metalTotalTokens += m.tokens
            mlxTotalTokens += x.tokens
            print(String(
                format: "[BENCH] clip#%02d | tok=%3d/%3d | metal_dec=%6.1fms mlx_dec=%6.1fms (%.2fx) | metal_cross=%5.1fms mlx_cross=%5.1fms | exact=%@",
                i, m.tokens, x.tokens, m.decMs, x.decMs, x.decMs / max(m.decMs, 0.01), m.crossMs, x.crossMs, same ? "YES" : "NO"
            ))
        }
        print(String(
            format: "[SUMMARY] clips=%d exact=%d/%d | tokens=%d/%d | metal_dec=%.1fms (%.2fms/tok) vs mlx_dec=%.1fms (%.2fms/tok) -> %.2fx faster | metal_cross=%.1fms vs mlx_cross=%.1fms",
            clips.count, exactMatches, clips.count, metalTotalTokens, mlxTotalTokens,
            metalDecTotal, metalDecTotal / Double(max(metalTotalTokens, 1)),
            mlxDecTotal, mlxDecTotal / Double(max(mlxTotalTokens, 1)),
            mlxDecTotal / max(metalDecTotal, 0.01),
            metalCrossTotal, mlxCrossTotal
        ))
        #expect(exactMatches == clips.count)
    }
}
