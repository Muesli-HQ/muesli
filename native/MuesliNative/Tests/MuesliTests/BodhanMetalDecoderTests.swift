import Foundation
import Testing
@testable import BodhanMetal
@testable import MuesliNativeApp

struct BodhanMetalDecoderTests {
    @Test func missingSafetensorsThrowsMissingWeights() throws {
        let missing = URL(fileURLWithPath: "/tmp/nonexistent-bodhan-metal-\(UUID().uuidString).safetensors")
        #expect(throws: BodhanMetalError.self) {
            _ = try BodhanMetalEngine(safetensorsURL: missing, isQuantizedInt8: true)
        }
    }

    @Test func corruptSafetensorsThrowsInvalidWeights() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("bodhan-corrupt-\(UUID().uuidString).safetensors")
        try Data([0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x7B]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        #expect(throws: BodhanMetalError.self) {
            _ = try BodhanMetalEngine(safetensorsURL: tmp, isQuantizedInt8: true)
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
        #expect(throws: BodhanMetalError.self) {
            _ = try BodhanMetalEngine(safetensorsURL: tmp, isQuantizedInt8: true)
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
        let audioDir = URL(fileURLWithPath: "/Users/pranavhari/Desktop/hacks/indicASR/bodhan-int8/audio")
        let files = try FileManager.default.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "f32" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let limit = Int(ProcessInfo.processInfo.environment["MUESLI_BODHAN_BENCH_LIMIT"] ?? "10") ?? 10
        let clips = Array(files.prefix(limit))
        #expect(!clips.isEmpty)

        func loadSamples(_ url: URL) throws -> [Float] {
            let data = try Data(contentsOf: url)
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        }

        // Load Metal runtime
        setenv("MUESLI_BODHAN_DECODER_RUNTIME", "metal", 1)
        let metalRT = try BodhanCoreML(root: modelRoot, model: .flexInt8)
        try metalRT.warmupEncoderShapes()
        // Warmup 1 decode
        let warmupSamples = try loadSamples(clips[0])
        _ = try metalRT.transcribe(samples: warmupSamples, language: "hi", outputMode: .mixed)

        var metalResults: [(name: String, text: String, encMs: Double, crossMs: Double, decMs: Double, tokens: Int)] = []
        for url in clips {
            let samples = try loadSamples(url)
            let r = try metalRT.transcribe(samples: samples, language: "hi", outputMode: .mixed)
            metalResults.append((url.lastPathComponent, r.text, r.encoderSeconds * 1000, r.crossSeconds * 1000, r.decodeSeconds * 1000, r.tokens))
        }

        // Load MLX runtime
        setenv("MUESLI_BODHAN_DECODER_RUNTIME", "mlx", 1)
        let mlxRT = try BodhanCoreML(root: modelRoot, model: .flexInt8)
        try mlxRT.warmupEncoderShapes()
        _ = try mlxRT.transcribe(samples: warmupSamples, language: "hi", outputMode: .mixed)

        var mlxResults: [(name: String, text: String, encMs: Double, crossMs: Double, decMs: Double, tokens: Int)] = []
        for url in clips {
            let samples = try loadSamples(url)
            let r = try mlxRT.transcribe(samples: samples, language: "hi", outputMode: .mixed)
            mlxResults.append((url.lastPathComponent, r.text, r.encoderSeconds * 1000, r.crossSeconds * 1000, r.decodeSeconds * 1000, r.tokens))
        }
        unsetenv("MUESLI_BODHAN_DECODER_RUNTIME")

        var exactMatches = 0
        var metalDecTotal = 0.0
        var mlxDecTotal = 0.0
        var metalCrossTotal = 0.0
        var mlxCrossTotal = 0.0
        var totalTokens = 0

        for i in clips.indices {
            let m = metalResults[i]
            let x = mlxResults[i]
            let same = (m.text == x.text)
            if same { exactMatches += 1 }
            metalDecTotal += m.decMs
            mlxDecTotal += x.decMs
            metalCrossTotal += m.crossMs
            mlxCrossTotal += x.crossMs
            totalTokens += m.tokens
            print(String(
                format: "[BENCH] %@ | tok=%3d | metal_dec=%6.1fms mlx_dec=%6.1fms (%.2fx) | metal_cross=%5.1fms mlx_cross=%5.1fms | exact=%@",
                m.name, m.tokens, m.decMs, x.decMs, x.decMs / max(m.decMs, 0.01), m.crossMs, x.crossMs, same ? "YES" : "NO"
            ))
            if !same {
                print("  METAL: \(m.text)")
                print("  MLX  : \(x.text)")
            }
        }
        print(String(
            format: "[SUMMARY] clips=%d exact=%d/%d | total_tokens=%d | metal_dec=%.1fms (%.2fms/tok) vs mlx_dec=%.1fms (%.2fms/tok) -> %.2fx faster | metal_cross=%.1fms vs mlx_cross=%.1fms",
            clips.count, exactMatches, clips.count, totalTokens,
            metalDecTotal, metalDecTotal / Double(max(totalTokens, 1)),
            mlxDecTotal, mlxDecTotal / Double(max(totalTokens, 1)),
            mlxDecTotal / max(metalDecTotal, 0.01),
            metalCrossTotal, mlxCrossTotal
        ))
        #expect(exactMatches == clips.count)
    }
}
