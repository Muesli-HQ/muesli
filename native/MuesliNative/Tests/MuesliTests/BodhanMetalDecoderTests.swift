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

    // MARK: - BodhanTokenLoopDetector

    @Test func loopDetectorThresholdsByPeriod() {
        // period 1: 9 returns nil, 10 detects
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: 42, count: 9)) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: 42, count: 10))
                == .init(loopStartIndex: 0, period: 1, repeats: 10))

        // period 2: 5 cycles (10 tokens) returns nil, 8 cycles (16 tokens) detects
        let p2 = [10, 11]
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p2, count: 5).flatMap { $0 }) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p2, count: 8).flatMap { $0 })
                == .init(loopStartIndex: 0, period: 2, repeats: 8))

        // period 3: 5 cycles (15 tokens) returns nil, 6 cycles (18 tokens) detects
        let p3 = [10, 11, 12]
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p3, count: 5).flatMap { $0 }) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p3, count: 6).flatMap { $0 })
                == .init(loopStartIndex: 0, period: 3, repeats: 6))

        // period 4: 5 cycles (20 tokens) returns nil, 6 cycles (24 tokens) detects
        let p4 = [10, 11, 12, 13]
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p4, count: 5).flatMap { $0 }) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p4, count: 6).flatMap { $0 })
                == .init(loopStartIndex: 0, period: 4, repeats: 6))

        // period 5: 3 cycles (15 tokens) returns nil, 4 cycles (20 tokens) detects
        let p5 = [10, 11, 12, 13, 14]
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p5, count: 3).flatMap { $0 }) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p5, count: 4).flatMap { $0 })
                == .init(loopStartIndex: 0, period: 5, repeats: 4))

        // period 24: 3 cycles (72 tokens) returns nil, 4 cycles (96 tokens) detects
        let p24 = Array(100..<124)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p24, count: 3).flatMap { $0 }) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: Array(repeating: p24, count: 4).flatMap { $0 })
                == .init(loopStartIndex: 0, period: 24, repeats: 4))
    }

    @Test func loopDetectorAllowsLegitimateReduplication() {
        #expect(BodhanTokenLoopDetector.detect(in: [10, 10]) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: [10, 11, 10, 11]) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: [10, 10, 10]) == nil)
        #expect(BodhanTokenLoopDetector.detect(in: [10, 11, 12, 10, 11, 12, 10, 11, 12]) == nil)
    }

    @Test func loopDetectorReportsExactLoopStartIndexWithPrefix() {
        let prefix = [100, 101, 102, 103, 104, 105, 106, 107, 108]
        let loop = Array(repeating: [20, 21, 22], count: 6).flatMap { $0 }
        let detected = BodhanTokenLoopDetector.detect(in: prefix + loop)
        #expect(detected == .init(loopStartIndex: prefix.count, period: 3, repeats: 6))
    }

    @Test func loopDetectorExtendsLoopStartBackwardThroughPartialTrailingCycle() {
        let cycle = Array(0..<10)
        // 4 full cycles + 9 tokens of a 5th cycle = 49 tokens starting at index 0
        let incompleteFromZero = Array(repeating: cycle, count: 4).flatMap { $0 } + Array(cycle.prefix(9))
        #expect(incompleteFromZero.count == 49)
        let detectedAtZero = BodhanTokenLoopDetector.detect(in: incompleteFromZero)
        #expect(detectedAtZero == .init(loopStartIndex: 0, period: 10, repeats: 4))
        #expect(detectedAtZero.flatMap { BodhanTokenLoopDetector.salvageablePrefix(from: incompleteFromZero, detection: $0) } == nil)

        // 12 clean tokens followed by the same 4.9-cycle loop
        let cleanPrefix = Array(100..<112)
        let withPrefix = cleanPrefix + incompleteFromZero
        let detectedWithPrefix = BodhanTokenLoopDetector.detect(in: withPrefix)
        #expect(detectedWithPrefix == .init(loopStartIndex: 12, period: 10, repeats: 4))
        #expect(detectedWithPrefix.flatMap { BodhanTokenLoopDetector.salvageablePrefix(from: withPrefix, detection: $0) } == cleanPrefix)
    }

    @Test func detectFirstCatchesLoopEmbeddedBeforeTrailingBatchTokens() {
        // 10 consecutive repeats of 55 trigger at length 10, followed by stray tokens simulating EOS/drift in the same batch
        let batch = Array(repeating: 55, count: 10) + [77, 88, 99]
        let hit = BodhanTokenLoopDetector.detectFirst(in: batch, startingAtLength: 1)
        #expect(hit?.prefixLength == 10)
        #expect(hit?.detection == .init(loopStartIndex: 0, period: 1, repeats: 10))

        // Clean sequence returns nil
        let clean = Array(100..<130)
        #expect(BodhanTokenLoopDetector.detectFirst(in: clean, startingAtLength: 1) == nil)

        // Starting past the loop trigger (e.g., already-clean previous batch ends at 12) returns nil when tail breaks the loop
        #expect(BodhanTokenLoopDetector.detectFirst(in: batch, startingAtLength: 12) == nil)

        // Arbitrary ArraySlice detection respects slice startIndex
        let slice = ([1, 2, 3, 4] + batch.prefix(10))[4...]
        #expect(BodhanTokenLoopDetector.detect(in: slice) == .init(loopStartIndex: 0, period: 1, repeats: 10))
    }

    @Test func salvageablePrefixRespectsMinimumLength() {
        let loop = Array(repeating: 55, count: 10)
        let atZero = BodhanTokenLoopDetector.Detection(loopStartIndex: 0, period: 1, repeats: 10)
        #expect(BodhanTokenLoopDetector.salvageablePrefix(from: loop, detection: atZero) == nil)

        let shortPrefix = Array(100..<107) // 7 tokens
        let shortDetection = BodhanTokenLoopDetector.Detection(loopStartIndex: shortPrefix.count, period: 1, repeats: 10)
        #expect(BodhanTokenLoopDetector.salvageablePrefix(from: shortPrefix + loop, detection: shortDetection) == nil)

        let validPrefix = Array(100..<108) // 8 tokens
        let validDetection = BodhanTokenLoopDetector.Detection(loopStartIndex: validPrefix.count, period: 1, repeats: 10)
        #expect(BodhanTokenLoopDetector.salvageablePrefix(from: validPrefix + loop, detection: validDetection) == validPrefix)

        let longerPrefix = Array(200..<215)
        let longerDetection = BodhanTokenLoopDetector.Detection(loopStartIndex: longerPrefix.count, period: 1, repeats: 10)
        #expect(BodhanTokenLoopDetector.salvageablePrefix(from: longerPrefix + loop, detection: longerDetection) == longerPrefix)
    }

    @Test func bannedNextTokensBlocksFourthRepeatAndThirdCycle() {
        // Period 1: 2 identical allowed, 3 identical bans token
        #expect(BodhanTokenLoopDetector.bannedNextTokens(for: [50, 50]).isEmpty)
        #expect(BodhanTokenLoopDetector.bannedNextTokens(for: [50, 50, 50]) == [50])

        // Periods 2...8: 2 complete cycles do not ban; 2 cycles + (p - 1) bans the p-th token
        for period in 2...8 {
            let cycle = Array(10..<(10 + period))
            let twoCycles = cycle + cycle
            #expect(!BodhanTokenLoopDetector.bannedNextTokens(for: twoCycles).contains(cycle.last!))

            let almostThirdCycle = twoCycles + Array(cycle.dropLast())
            #expect(BodhanTokenLoopDetector.bannedNextTokens(for: almostThirdCycle).contains(cycle.last!))
        }
    }

    @Test func selectGuardedNextTokenSkipsBannedAppliesPenaltyAndExemptsEOS() {
        let eosID = 3
        let vocab = 32

        // Skips banned token (10 appears 3 times consecutively) and picks next highest logit (11)
        var logits = [Float](repeating: -10.0, count: vocab)
        logits[10] = 9.0
        logits[11] = 4.0
        #expect(BodhanTokenLoopDetector.selectGuardedNextToken(
            logits: logits, generatedTokens: [10, 10, 10], eosID: eosID, specialCount: 8
        ) == 11)

        // Never bans or penalizes EOS even with 4 occurrences and 3 trailing EOS tokens
        var eosLogits = [Float](repeating: -10.0, count: vocab)
        eosLogits[eosID] = 5.0
        eosLogits[11] = 4.5
        #expect(BodhanTokenLoopDetector.selectGuardedNextToken(
            logits: eosLogits, generatedTokens: [eosID, eosID, eosID, eosID], eosID: eosID, specialCount: 8
        ) == eosID)

        // Positive logit penalty (1.25): 5.0 / 1.25 = 4.0 < 4.5 -> picks 11
        let repeatedHistory = [10, 20, 10, 21, 10, 22, 10, 23]
        var posLogits = [Float](repeating: -10.0, count: vocab)
        posLogits[10] = 5.0
        posLogits[11] = 4.5
        #expect(BodhanTokenLoopDetector.selectGuardedNextToken(
            logits: posLogits, generatedTokens: repeatedHistory, eosID: eosID, specialCount: 8
        ) == 11)

        // Negative logit penalty (1.25): -4.0 * 1.25 = -5.0 < -4.5 -> picks 11
        var negLogits = [Float](repeating: -10.0, count: vocab)
        negLogits[10] = -4.0
        negLogits[11] = -4.5
        #expect(BodhanTokenLoopDetector.selectGuardedNextToken(
            logits: negLogits, generatedTokens: repeatedHistory, eosID: eosID, specialCount: 8
        ) == 11)

        // UnsafePointer<Float> overload
        let floatPtrChoice = posLogits.withUnsafeBufferPointer { buffer in
            BodhanTokenLoopDetector.selectGuardedNextToken(
                logits: buffer.baseAddress!, count: buffer.count,
                generatedTokens: repeatedHistory, eosID: eosID, specialCount: 8
            )
        }
        #expect(floatPtrChoice == 11)

        // UnsafePointer<Float16> overload (both positive penalty and EOS exemption)
        let f16Pos = posLogits.map { Float16($0) }
        let f16Choice = f16Pos.withUnsafeBufferPointer { buffer in
            BodhanTokenLoopDetector.selectGuardedNextToken(
                logits: buffer.baseAddress!, count: buffer.count,
                generatedTokens: repeatedHistory, eosID: eosID, specialCount: 8
            )
        }
        #expect(f16Choice == 11)

        let f16EOS = eosLogits.map { Float16($0) }
        let f16EOSChoice = f16EOS.withUnsafeBufferPointer { buffer in
            BodhanTokenLoopDetector.selectGuardedNextToken(
                logits: buffer.baseAddress!, count: buffer.count,
                generatedTokens: [eosID, eosID, eosID, eosID], eosID: eosID, specialCount: 8
            )
        }
        #expect(f16EOSChoice == eosID)
    }
}
