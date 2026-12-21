import Darwin
import Foundation
import MLX
import Testing
@testable import LFM3Metal
@testable import MuesliNativeApp
@testable import PromptLookupDecoding

private func lfm3CurrentPhysFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
    let kr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return -1 }
    return Double(info.phys_footprint) / (1024.0 * 1024.0)
}

struct LFM3MetalTests {
    @Test func missingSafetensorsThrowsMissingWeights() throws {
        let missing = URL(fileURLWithPath: "/tmp/nonexistent-lfm3-\(UUID().uuidString).safetensors")
        do {
            _ = try SafetensorsLoader.parseHeader(url: missing)
            Issue.record("Expected missingWeights error")
        } catch LFM3MetalError.missingWeights {
            // Expected
        }
    }

    @Test func corruptAndOverflowingHeadersThrowInvalidWeights() throws {
        for rawLen: UInt64 in [0xFFFFFFFF_FFFFFFFF, UInt64(Int.max), 0x00000000_FFFFFFFF] {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("lfm3-corrupt-\(UUID().uuidString).safetensors")
            var data = Data()
            var le = rawLen.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            data.append(0x7B)
            try data.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                _ = try SafetensorsLoader.parseHeader(url: tmp)
                Issue.record("Expected invalidWeights error")
            } catch LFM3MetalError.invalidWeights {
                // Expected
            }
        }
    }

    @Test func unsupportedQuantizationConfigThrowsUnsupportedConfig() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfm3-badcfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let layers = (0..<24).map { _ in "\"conv\"" }.joined(separator: ",")
        let cfg = """
        {
          "model_type": "lfm3",
          "hidden_size": 2048, "intermediate_size": 7680, "num_hidden_layers": 24,
          "num_attention_heads": 16, "num_key_value_heads": 4, "head_dim": 128,
          "vocab_size": 128000, "eos_token_id": 124900, "norm_eps": 1e-5,
          "conv_L_cache": 7, "conv_bias": false, "sliding_window": 256,
          "use_sandwich_norm": true, "tie_word_embeddings": true,
          "layer_types": [\(layers)],
          "quantization": { "bits": 4, "group_size": 64, "mode": "affine" }
        }
        """
        try cfg.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        do {
            _ = try LFM3MetalEngine(directory: dir)
            Issue.record("Expected unsupportedConfig error")
        } catch LFM3MetalError.unsupportedConfig(let msg) {
            #expect(msg.contains("8-bit"))
        }
    }

    @Test func overlappingSafetensorsRangesThrowInvalidWeights() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("lfm3-overlap-\(UUID().uuidString).safetensors")
        let header = #"{"a":{"dtype":"BF16","shape":[1],"data_offsets":[0,2]},"b":{"dtype":"BF16","shape":[1],"data_offsets":[0,2]}}"#
        let headerBytes = Data(header.utf8)
        var data = Data()
        var le = UInt64(headerBytes.count).littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        data.append(headerBytes)
        data.append(Data(count: 4))
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            _ = try SafetensorsLoader.parseHeader(url: tmp)
            Issue.record("Expected invalidWeights for overlapping tensor ranges")
        } catch LFM3MetalError.invalidWeights {
            // Expected
        }
    }

    @Test func cleanupMetalEvaluationRecognizesLFM3AndErrors() {
        #expect(CleanupMetalEvaluation.supports(.lfm3))
        #expect(CleanupMetalEvaluation.supports(.qwen08))
        #expect(CleanupMetalEvaluation.supports(.qwen))
        #expect(!CleanupMetalEvaluation.supports(.gemma))

        let capErr = LFM3MetalError.exceedsCapacity(promptTokens: 3500, maxTokens: 1024, capacity: 4096)
        let details = CleanupMetalEvaluation.capacityErrorDetails(capErr)
        #expect(details?.promptTokens == 3500)
        #expect(details?.maxTokens == 1024)
        #expect(details?.capacity == 4096)
        #expect(CleanupMetalEvaluation.isRuntimeError(capErr))
        #expect(CleanupMetalEvaluation.isRuntimeError(LFM3MetalError.commandBufferFailed("test")))
    }

    static let sampleInputs: [(label: String, text: String, context: String?)] = [
        ("short", "um hey can we move the standup to like 3 pm today actually make that 3 30 pm", "Slack"),
        ("medium", "so i was looking at the metal kernel benchmarks and um basically the decode latency dropped from 24 milliseconds per token down to 6 milliseconds per token which is roughly a 4x speedup without changing any model weights", "Notes"),
        ("list", "we need three things before shipping first run the full native test suite second verify the release build on apple silicon and third update the sparkle appcast", "Linear"),
        ("technical", "in swift pm make sure we pass scratch path under library caches muesli spm and do not use git reset hard on the worktree", "Cursor"),
        ("long", "okay so let me summarize the whole architecture for the cleanup pipeline right now we have qwen 3.5 0.8b for cleanup lite and qwen 3.5 2b for pro cleanup both of them use the exact same hybrid gated deltanet and full attention architecture with 24 layers and 8 bit affine quantization so if we build one pure swift metal engine that reads the existing model dot safetensors file directly from disk we get faster prefill faster decode and dramatically lower ram usage across both tiers without forcing users to redownload anything", "Mail"),
        ("sliding", "alright let me dictate a longer multi paragraph update so we cross well past the 256 token sliding window boundary and verify that the ring buffer cache produces identical output to mlx first up on the engineering side we finished porting the bodhan decoder and both qwen 3.5 cleanup models to direct metal kernels that mmap the existing safetensors weights without copying them into anonymous memory second we verified zero copy memory footprint and exact prefix state caching for the system prompt which cut short dictation cleanup latency down to around 250 milliseconds third we are now validating lfm3 1.7b pro cleanup with its 13 short convolution layers 6 full attention layers using proportional rope and 5 sliding window attention layers using a 256 token window please send this summary to the team after reviewing", "Mail"),
    ]

    /// Reference MLX outputs captured from `CleanupMLXEvaluation` on `lfm3-1.7b-muesli-cleanup-v15-mlx-8bit`
    /// so `benchmarkMetalOnlyWhenEnabled` asserts exact/expected parity against MLX in a separate process.
    static let expectedMLXOutputs: [String: String] = [
        "short": "Hey, can we move the standup to 3:30 PM today?",
        "medium": "So I was looking at the Metal kernel benchmarks and basically the decode latency dropped from 24 milliseconds per token down to 6 milliseconds per token, which is roughly a 4x speedup without changing any model weights.",
        "list": "We need three things before shipping:\n1. Run the full native test suite.\n2. Verify the release build on Apple Silicon.\n3. Update the Sparkle appcast.",
        "long": "Okay so let me summarize the whole architecture for the cleanup pipeline. Right now we have Qwen 3.5 0.8B for cleanup lite and Qwen 3.5 2B for pro cleanup. Both of them use the exact same hybrid gated DeltatNet and full attention architecture with 24 layers and 8-bit affine quantization. So if we build one pure Swift Metal engine that reads the existing model.safetensors file directly from disk, we get faster prefill, faster decode, and dramatically lower RAM usage across both tiers without forcing users to redownload anything.",
        "sliding": "Let me dictate a longer multi-paragraph update.\n\nWe cross well past the 256 token sliding window boundary and verify that the ring buffer cache produces identical output to MLX first up. On the engineering side, we finished porting the Bodhan decoder and both Qwen 3.5 cleanup models to DirectML kernels that mmap the existing Safetensors weights without copying them into anonymous memory. Second, we verified zero-copy memory footprint and exact prefix-state caching for the system prompt, which cut short dictation cleanup latency down to around 250 milliseconds. Third, we are now validating LFM3 1.7B Pro cleanup with its 13 short convolution layers, 6 full attention layers using Proton rope, and 5 sliding window attention layers using a 256 token window. Please send this summary to the team after reviewing.",
    ]

    @Test func benchmarkMetalOnlyWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_LFM3_METAL_BENCH"] == "metal" else { return }
        let dir = ProcessInfo.processInfo.environment["MUESLI_LFM3_MODEL_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".cache/muesli/models/postproc-lfm25-cleanup-v12")
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path))
        let slot = try #require(CleanupModelSlot.slot(id: CleanupModelSlot.proLFMID))
        let release = CleanupModelInstallation.installedRelease(for: slot, in: dir) ?? slot.bundled

        let memBefore = lfm3CurrentPhysFootprintMB()
        let loadStart = Date()
        let eval = try await CleanupMetalEvaluation(directory: dir, descriptor: release.artifact, model: .lfm3)
        let loadMs = Date().timeIntervalSince(loadStart) * 1000
        let memAfterLoad = lfm3CurrentPhysFootprintMB()
        #expect(await eval.isZeroCopyMmap)

        // Warmup
        _ = try await eval.process("Hello.", context: nil, maxTokens: 16)
        let memAfterWarmup = lfm3CurrentPhysFootprintMB()

        var totalPrefillMs = 0.0
        var totalDecodeMs = 0.0
        var totalWallMs = 0.0
        var totalInTok = 0
        var totalOutTok = 0
        var peakMem = memAfterWarmup

        for sample in Self.sampleInputs {
            let r = try await eval.process(sample.text, context: sample.context)
            #expect(!r.output.isEmpty)
            #expect(r.stopReason == "stop")
            #expect(!r.didFallback)
            if let expected = Self.expectedMLXOutputs[sample.label] {
                #expect(r.output == expected)
            }
            let m = lfm3CurrentPhysFootprintMB()
            peakMem = max(peakMem, m)
            totalPrefillMs += r.prefillSeconds * 1000
            totalDecodeMs += r.decodeSeconds * 1000
            totalWallMs += r.seconds * 1000
            totalInTok += r.inputTokens
            totalOutTok += r.outputTokens
            print(String(
                format: "[METAL-lfm3] %-9@ | in=%3d out=%3d | prefill=%6.1fms decode=%6.1fms (%.2fms/tok) total=%6.1fms | stop=%@",
                sample.label, r.inputTokens, r.outputTokens,
                r.prefillSeconds * 1000, r.decodeSeconds * 1000,
                (r.decodeSeconds * 1000) / Double(max(r.outputTokens, 1)),
                r.seconds * 1000, r.stopReason
            ))
            print("  TEXT[\(sample.label)]: \(r.output)")
        }
        print(String(
            format: "[METAL-lfm3 SUMMARY] load=%.1fms | mmap=%@ | mem: before=%.1fMB after_load=%.1fMB peak=%.1fMB (delta=+%.1fMB) | prefill=%.1fms (%d tok) | decode=%.1fms (%d tok, %.2fms/tok, %.1f tok/s) | total=%.1fms",
            loadMs, (await eval.isZeroCopyMmap) ? "true" : "false",
            memBefore, memAfterLoad, peakMem, peakMem - memBefore,
            totalPrefillMs, totalInTok,
            totalDecodeMs, totalOutTok, totalDecodeMs / Double(max(totalOutTok, 1)),
            Double(totalOutTok) / max(totalDecodeMs / 1000.0, 0.0001),
            totalWallMs
        ))

        // Verify cached-prefix output matches an uncached fresh engine on both short and >256-tok sliding inputs.
        let freshEval = try await CleanupMetalEvaluation(directory: dir, descriptor: release.artifact, model: .lfm3)
        let uncachedShort = try await freshEval.process(Self.sampleInputs[0].text, context: Self.sampleInputs[0].context)
        let cachedShort = try await eval.process(Self.sampleInputs[0].text, context: Self.sampleInputs[0].context)
        #expect(cachedShort.output == uncachedShort.output)

        let freshEval2 = try await CleanupMetalEvaluation(directory: dir, descriptor: release.artifact, model: .lfm3)
        let uncachedSliding = try await freshEval2.process(Self.sampleInputs[5].text, context: Self.sampleInputs[5].context)
        let cachedSliding = try await eval.process(Self.sampleInputs[5].text, context: Self.sampleInputs[5].context)
        #expect(cachedSliding.output == uncachedSliding.output)
    }

    @Test func benchmarkMLXOnlyWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_LFM3_METAL_BENCH"] == "mlx" else { return }
        if let path = ProcessInfo.processInfo.environment["MUESLI_MLX_EVAL_METALLIB"] {
            GPU.metallib = URL(fileURLWithPath: path)
        }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/muesli/models/postproc-lfm25-cleanup-v12")
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path))
        let slot = try #require(CleanupModelSlot.slot(id: CleanupModelSlot.proLFMID))
        let release = CleanupModelInstallation.installedRelease(for: slot, in: dir) ?? slot.bundled

        let memBefore = lfm3CurrentPhysFootprintMB()
        let loadStart = Date()
        let eval = try await CleanupMLXEvaluation(directory: dir, descriptor: release.artifact, model: .lfm3)
        let loadMs = Date().timeIntervalSince(loadStart) * 1000
        let memAfterLoad = lfm3CurrentPhysFootprintMB()

        // Warmup
        _ = try await eval.process("Hello.", context: nil, maxTokens: 16)
        let memAfterWarmup = lfm3CurrentPhysFootprintMB()

        var totalPrefillMs = 0.0
        var totalDecodeMs = 0.0
        var totalWallMs = 0.0
        var totalInTok = 0
        var totalOutTok = 0
        var peakMem = memAfterWarmup

        for sample in Self.sampleInputs {
            let r = try await eval.process(sample.text, context: sample.context)
            #expect(!r.output.isEmpty)
            #expect(r.stopReason == "stop")
            #expect(!r.didFallback)
            if let expected = Self.expectedMLXOutputs[sample.label] {
                #expect(r.output == expected)
            }
            let m = lfm3CurrentPhysFootprintMB()
            peakMem = max(peakMem, m)
            totalPrefillMs += r.prefillSeconds * 1000
            totalDecodeMs += r.decodeSeconds * 1000
            totalWallMs += r.seconds * 1000
            totalInTok += r.inputTokens
            totalOutTok += r.outputTokens
            print(String(
                format: "[MLX-lfm3]   %-9@ | in=%3d out=%3d | prefill=%6.1fms decode=%6.1fms (%.2fms/tok) total=%6.1fms | stop=%@",
                sample.label, r.inputTokens, r.outputTokens,
                r.prefillSeconds * 1000, r.decodeSeconds * 1000,
                (r.decodeSeconds * 1000) / Double(max(r.outputTokens, 1)),
                r.seconds * 1000, r.stopReason
            ))
            print("  TEXT[\(sample.label)]: \(r.output)")
        }
        print(String(
            format: "[MLX-lfm3 SUMMARY]   load=%.1fms | mem: before=%.1fMB after_load=%.1fMB peak=%.1fMB (delta=+%.1fMB) | prefill=%.1fms (%d tok) | decode=%.1fms (%d tok, %.2fms/tok, %.1f tok/s) | total=%.1fms",
            loadMs, memBefore, memAfterLoad, peakMem, peakMem - memBefore,
            totalPrefillMs, totalInTok,
            totalDecodeMs, totalOutTok, totalDecodeMs / Double(max(totalOutTok, 1)),
            Double(totalOutTok) / max(totalDecodeMs / 1000.0, 0.0001),
            totalWallMs
        ))
    }

    @Test func benchmarkPLDParityWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_LFM3_METAL_BENCH"] == "pld" else { return }
        let dir = ProcessInfo.processInfo.environment["MUESLI_LFM3_MODEL_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".cache/muesli/models/postproc-lfm25-cleanup-v12")
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path))

        let tokenizer = try await CleanupHFTokenizerLoader().load(from: dir)
        let engine = try LFM3MetalEngine(directory: dir)
        let model = CleanupMLXEvaluation.Model.lfm3
        var stops: [Int] = []
        if let stopID = tokenizer.convertTokenToId(model.stop) { stops.append(stopID) }
        if !stops.contains(engine.eosTokenID) { stops.append(engine.eosTokenID) }

        let pA = tokenizer.encode(text: model.prompt("A", context: nil), addSpecialTokens: false)
        let pB = tokenizer.encode(text: model.prompt("B", context: "Slack"), addSpecialTokens: false)
        var staticPrefix = 0
        while staticPrefix < pA.count && staticPrefix < pB.count && pA[staticPrefix] == pB[staticPrefix] {
            staticPrefix += 1
        }

        // Warmup (fills prefix cache)
        let warmIds = tokenizer.encode(text: model.prompt("Hello.", context: nil), addSpecialTokens: false)
        _ = try engine.generate(promptTokens: warmIds, stopTokenIDs: stops, maxTokens: 16, cachePrefixLength: staticPrefix)
        let memBaseline = lfm3CurrentPhysFootprintMB()

        var baseDecodeMs = 0.0
        var pldDecodeMs = 0.0
        var totalTokens = 0
        var totalPasses = 0
        var totalProposed = 0
        var totalAccepted = 0
        var peakMem = memBaseline
        var exactMatches = 0

        let disabledConfig = PromptLookupConfig(maxDraftTokens: 0)
        let activeConfig = CleanupMetalEvaluation.resolvedPLDConfig()
        let pldSamples = Self.sampleInputs + [
            ("asr_punct", "So basically I wanted to check if we can ship the Metal cleanup update tomorrow morning after the CI checks go green, and also let me know if we need to update the Sparkle appcast before cutting the preprod build.", "Slack"),
            ("asr_long", "Okay, so quick update on the voice pipeline work from today. We finished wiring the reusable Prompt Lookup Decoding module into both LFM3 1.7B and Qwen3.5 0.8B and 2B Metal engines, so every cleanup tier can speculate copied spans directly from the ASR transcript without loading any separate draft model. We also verified exact greedy parity across short, medium, technical, and long multi-paragraph dictations, and added adaptive throttling so non-copying tasks like Quill rewrites automatically fall back to single-token decode.", "Mail"),
        ]
        for sample in pldSamples {
            let promptIds = tokenizer.encode(text: model.prompt(sample.text, context: sample.context), addSpecialTokens: false)
            let draftIds = tokenizer.encode(text: sample.text, addSpecialTokens: false)

            let base = try engine.generate(
                promptTokens: promptIds,
                stopTokenIDs: stops,
                maxTokens: 1024,
                cachePrefixLength: staticPrefix,
                draftSourceTokens: [],
                pldConfig: disabledConfig
            )
            let pld = try engine.generate(
                promptTokens: promptIds,
                stopTokenIDs: stops,
                maxTokens: 1024,
                cachePrefixLength: staticPrefix,
                draftSourceTokens: draftIds,
                pldConfig: activeConfig
            )
            let baseText = tokenizer.decode(tokenIds: base.tokens, skipSpecialTokens: false)
            let pldText = tokenizer.decode(tokenIds: pld.tokens, skipSpecialTokens: false)
            let matched = (pld.tokens == base.tokens && pld.stopReason == base.stopReason)
            if matched { exactMatches += 1 }
            #expect(pld.tokens == base.tokens, "LFM3 PLD token mismatch on '\(sample.label)': base='\(baseText)' vs pld='\(pldText)'")
            #expect(pld.stopReason == base.stopReason)

            peakMem = max(peakMem, lfm3CurrentPhysFootprintMB())
            baseDecodeMs += base.decodeSeconds * 1000
            pldDecodeMs += pld.decodeSeconds * 1000
            totalTokens += pld.tokens.count
            if let st = pld.pldStats {
                totalPasses += st.verifyPasses
                totalProposed += st.proposedDraftTokens
                totalAccepted += st.acceptedDraftTokens
            }
            let speedup = base.decodeSeconds / max(pld.decodeSeconds, 1e-6)
            print(String(
                format: "[PLD-lfm3] %-9@ | out=%3d | base=%6.1fms pld=%6.1fms (%.2fx) | tok/pass=%.2f acc=%.0f%% | exact=%@",
                sample.label, pld.tokens.count,
                base.decodeSeconds * 1000, pld.decodeSeconds * 1000, speedup,
                pld.pldStats?.tokensPerPass ?? 1.0,
                (pld.pldStats?.acceptanceRate ?? 0.0) * 100.0,
                matched ? "YES" : "NO"
            ))
        }

        let overallSpeedup = baseDecodeMs / max(pldDecodeMs, 0.001)
        let baseTokS = Double(totalTokens) / max(baseDecodeMs / 1000.0, 1e-6)
        let pldTokS = Double(totalTokens) / max(pldDecodeMs / 1000.0, 1e-6)
        print(String(
            format: "[PLD-lfm3 SUMMARY] exact=%d/%d | tokens=%d | base=%.1fms (%.1f tok/s) -> pld=%.1fms (%.1f tok/s, %.2fx) | tok/pass=%.2f acc=%.1f%% | mem: base=%.1fMB peak=%.1fMB (+%.1fMB)",
            exactMatches, pldSamples.count, totalTokens,
            baseDecodeMs, baseTokS, pldDecodeMs, pldTokS, overallSpeedup,
            Double(totalTokens) / Double(max(totalPasses, 1)),
            Double(totalAccepted) / Double(max(totalProposed, 1)) * 100.0,
            memBaseline, peakMem, peakMem - memBaseline
        ))
    }
}
