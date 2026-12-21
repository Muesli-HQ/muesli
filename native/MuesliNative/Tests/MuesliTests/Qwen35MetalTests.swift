import Darwin
import Foundation
import Testing
@testable import MuesliNativeApp
@testable import PromptLookupDecoding
@testable import Qwen35Metal

private func currentPhysFootprintMB() -> Double {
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

struct Qwen35MetalTests {
    @Test func missingSafetensorsThrowsMissingWeights() throws {
        let missing = URL(fileURLWithPath: "/tmp/nonexistent-qwen35-\(UUID().uuidString).safetensors")
        do {
            _ = try SafetensorsLoader.parseHeader(url: missing)
            Issue.record("Expected missingWeights error")
        } catch Qwen35MetalError.missingWeights {
            // Expected
        }
    }

    @Test func corruptAndOverflowingHeadersThrowInvalidWeights() throws {
        for rawLen: UInt64 in [0xFFFFFFFF_FFFFFFFF, UInt64(Int.max), 0x00000000_FFFFFFFF] {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("qwen35-corrupt-\(UUID().uuidString).safetensors")
            var data = Data()
            var le = rawLen.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            data.append(0x7B)
            try data.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            do {
                _ = try SafetensorsLoader.parseHeader(url: tmp)
                Issue.record("Expected invalidWeights error")
            } catch Qwen35MetalError.invalidWeights {
                // Expected
            }
        }
    }

    @Test func unsupportedQuantizationConfigThrowsUnsupportedConfig() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("qwen35-badcfg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let layers = (0..<24).map { ($0 % 4 == 3) ? "\"full_attention\"" : "\"linear_attention\"" }.joined(separator: ",")
        let cfg = """
        {
          "hidden_size": 1024, "intermediate_size": 3584, "num_hidden_layers": 24,
          "num_attention_heads": 8, "num_key_value_heads": 2, "head_dim": 256,
          "linear_num_key_heads": 16, "linear_num_value_heads": 16,
          "linear_key_head_dim": 128, "linear_value_head_dim": 128,
          "linear_conv_kernel_dim": 4, "vocab_size": 248320, "eos_token_id": 248044,
          "rms_norm_eps": 1e-6, "tie_word_embeddings": true,
          "layer_types": [\(layers)],
          "quantization": { "bits": 4, "group_size": 64, "mode": "affine" }
        }
        """
        try cfg.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        do {
            _ = try Qwen35MetalEngine(directory: dir)
            Issue.record("Expected unsupportedConfig error")
        } catch Qwen35MetalError.unsupportedConfig(let msg) {
            #expect(msg.contains("8-bit"))
        }
    }

    static let sampleInputs: [(label: String, text: String, context: String?)] = [
        ("short", "um hey can we move the standup to like 3 pm today actually make that 3 30 pm", "Slack"),
        ("medium", "so i was looking at the metal kernel benchmarks and um basically the decode latency dropped from 24 milliseconds per token down to 6 milliseconds per token which is roughly a 4x speedup without changing any model weights", "Notes"),
        ("list", "we need three things before shipping first run the full native test suite second verify the release build on apple silicon and third update the sparkle appcast", "Linear"),
        ("technical", "in swift pm make sure we pass scratch path under library caches muesli spm and do not use git reset hard on the worktree", "Cursor"),
        ("long", "okay so let me summarize the whole architecture for the cleanup pipeline right now we have qwen 3.5 0.8b for cleanup lite and qwen 3.5 2b for pro cleanup both of them use the exact same hybrid gated deltanet and full attention architecture with 24 layers and 8 bit affine quantization so if we build one pure swift metal engine that reads the existing model dot safetensors file directly from disk we get faster prefill faster decode and dramatically lower ram usage across both tiers without forcing users to redownload anything", "Mail"),
    ]

    @Test func benchmarkMetalOnlyWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_QWEN35_METAL_BENCH"] == "metal" else { return }
        let variant = ProcessInfo.processInfo.environment["MUESLI_QWEN35_VARIANT"] ?? "0.8b"
        let (dirPath, modelKind, slotID): (String, CleanupMLXEvaluation.Model, String) = variant == "2b"
            ? (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/muesli/models/postproc-qwen35-2b-cleanup-v12").path, .qwen, CleanupModelSlot.proQwenID)
            : (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/muesli/models/postproc-qwen35-postproc-v4").path, .qwen08, CleanupModelSlot.liteID)
        let dir = URL(fileURLWithPath: dirPath)
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path))
        let slot = try #require(CleanupModelSlot.slot(id: slotID))
        let release = CleanupModelInstallation.installedRelease(for: slot, in: dir) ?? slot.bundled

        let memBefore = currentPhysFootprintMB()
        let loadStart = Date()
        let eval = try await CleanupMetalEvaluation(directory: dir, descriptor: release.artifact, model: modelKind)
        let loadMs = Date().timeIntervalSince(loadStart) * 1000
        let memAfterLoad = currentPhysFootprintMB()

        // Warmup
        _ = try await eval.process("Hello.", context: nil, maxTokens: 16)
        let memAfterWarmup = currentPhysFootprintMB()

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
            let m = currentPhysFootprintMB()
            peakMem = max(peakMem, m)
            totalPrefillMs += r.prefillSeconds * 1000
            totalDecodeMs += r.decodeSeconds * 1000
            totalWallMs += r.seconds * 1000
            totalInTok += r.inputTokens
            totalOutTok += r.outputTokens
            print(String(
                format: "[METAL-%@] %-9@ | in=%3d out=%3d | prefill=%6.1fms decode=%6.1fms (%.2fms/tok) total=%6.1fms | stop=%@ | out_hash=%d",
                variant, sample.label, r.inputTokens, r.outputTokens,
                r.prefillSeconds * 1000, r.decodeSeconds * 1000,
                (r.decodeSeconds * 1000) / Double(max(r.outputTokens, 1)),
                r.seconds * 1000, r.stopReason, r.output.hashValue
            ))
            print("  TEXT[\(sample.label)]: \(r.output)")
        }
        print(String(
            format: "[METAL-%@ SUMMARY] load=%.1fms | mem: before=%.1fMB after_load=%.1fMB peak=%.1fMB (delta=+%.1fMB) | prefill=%.1fms (%d tok) | decode=%.1fms (%d tok, %.2fms/tok, %.1f tok/s) | total=%.1fms",
            variant, loadMs, memBefore, memAfterLoad, peakMem, peakMem - memBefore,
            totalPrefillMs, totalInTok,
            totalDecodeMs, totalOutTok, totalDecodeMs / Double(max(totalOutTok, 1)),
            Double(totalOutTok) / max(totalDecodeMs / 1000.0, 0.0001),
            totalWallMs
        ))
        // Verify cached-prefix output matches an uncached fresh engine on the same input.
        let freshEval = try await CleanupMetalEvaluation(directory: dir, descriptor: release.artifact, model: modelKind)
        let uncached = try await freshEval.process(Self.sampleInputs[0].text, context: Self.sampleInputs[0].context)
        let cached = try await eval.process(Self.sampleInputs[0].text, context: Self.sampleInputs[0].context)
        #expect(cached.output == uncached.output)
    }

    @Test func benchmarkMLXOnlyWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_QWEN35_METAL_BENCH"] == "mlx" else { return }
        let variant = ProcessInfo.processInfo.environment["MUESLI_QWEN35_VARIANT"] ?? "0.8b"
        let (dirPath, modelKind, slotID): (String, CleanupMLXEvaluation.Model, String) = variant == "2b"
            ? (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/muesli/models/postproc-qwen35-2b-cleanup-v12").path, .qwen, CleanupModelSlot.proQwenID)
            : (FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/muesli/models/postproc-qwen35-postproc-v4").path, .qwen08, CleanupModelSlot.liteID)
        let dir = URL(fileURLWithPath: dirPath)
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path))
        let slot = try #require(CleanupModelSlot.slot(id: slotID))
        let release = CleanupModelInstallation.installedRelease(for: slot, in: dir) ?? slot.bundled

        let memBefore = currentPhysFootprintMB()
        let loadStart = Date()
        let eval = try await CleanupMLXEvaluation(directory: dir, descriptor: release.artifact, model: modelKind)
        let loadMs = Date().timeIntervalSince(loadStart) * 1000
        let memAfterLoad = currentPhysFootprintMB()

        // Warmup
        _ = try await eval.process("Hello.", context: nil, maxTokens: 16)
        let memAfterWarmup = currentPhysFootprintMB()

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
            let m = currentPhysFootprintMB()
            peakMem = max(peakMem, m)
            totalPrefillMs += r.prefillSeconds * 1000
            totalDecodeMs += r.decodeSeconds * 1000
            totalWallMs += r.seconds * 1000
            totalInTok += r.inputTokens
            totalOutTok += r.outputTokens
            print(String(
                format: "[MLX-%@]   %-9@ | in=%3d out=%3d | prefill=%6.1fms decode=%6.1fms (%.2fms/tok) total=%6.1fms | stop=%@ | out_hash=%d",
                variant, sample.label, r.inputTokens, r.outputTokens,
                r.prefillSeconds * 1000, r.decodeSeconds * 1000,
                (r.decodeSeconds * 1000) / Double(max(r.outputTokens, 1)),
                r.seconds * 1000, r.stopReason, r.output.hashValue
            ))
            print("  TEXT[\(sample.label)]: \(r.output)")
        }
        print(String(
            format: "[MLX-%@ SUMMARY]   load=%.1fms | mem: before=%.1fMB after_load=%.1fMB peak=%.1fMB (delta=+%.1fMB) | prefill=%.1fms (%d tok) | decode=%.1fms (%d tok, %.2fms/tok, %.1f tok/s) | total=%.1fms",
            variant, loadMs, memBefore, memAfterLoad, peakMem, peakMem - memBefore,
            totalPrefillMs, totalInTok,
            totalDecodeMs, totalOutTok, totalDecodeMs / Double(max(totalOutTok, 1)),
            Double(totalOutTok) / max(totalDecodeMs / 1000.0, 0.0001),
            totalWallMs
        ))
    }

    @Test func benchmarkPLDParityWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MUESLI_RUN_QWEN35_METAL_BENCH"] == "pld" else { return }
        let variant = ProcessInfo.processInfo.environment["MUESLI_QWEN35_VARIANT"] ?? "0.8b"
        let defaultPath = variant == "2b"
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/muesli/models/postproc-qwen35-2b-cleanup-v12").path
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/muesli/models/postproc-qwen35-postproc-v4").path
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MUESLI_QWEN35_MODEL_DIR"] ?? defaultPath)
        try #require(FileManager.default.fileExists(atPath: dir.appendingPathComponent("model.safetensors").path))

        let modelKind: CleanupMLXEvaluation.Model = variant == "2b" ? .qwen : .qwen08
        let tokenizer = try await CleanupHFTokenizerLoader().load(from: dir)
        let engine = try Qwen35MetalEngine(directory: dir)
        var stops: [Int] = []
        if let stopID = tokenizer.convertTokenToId(modelKind.stop) { stops.append(stopID) }
        if !stops.contains(engine.eosTokenID) { stops.append(engine.eosTokenID) }

        let pA = tokenizer.encode(text: modelKind.prompt("A", context: nil), addSpecialTokens: false)
        let pB = tokenizer.encode(text: modelKind.prompt("B", context: "Slack"), addSpecialTokens: false)
        var staticPrefix = 0
        while staticPrefix < pA.count && staticPrefix < pB.count && pA[staticPrefix] == pB[staticPrefix] {
            staticPrefix += 1
        }

        // Warmup (fills prefix cache)
        let warmIds = tokenizer.encode(text: modelKind.prompt("Hello.", context: nil), addSpecialTokens: false)
        _ = try engine.generate(promptTokens: warmIds, stopTokenIDs: stops, maxTokens: 16, cachePrefixLength: staticPrefix)
        let memBaseline = currentPhysFootprintMB()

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
            let promptIds = tokenizer.encode(text: modelKind.prompt(sample.text, context: sample.context), addSpecialTokens: false)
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
            #expect(pld.tokens == base.tokens, "Qwen3.5 \(variant) PLD token mismatch on '\(sample.label)': base='\(baseText)' vs pld='\(pldText)'")
            #expect(pld.stopReason == base.stopReason)

            peakMem = max(peakMem, currentPhysFootprintMB())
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
                format: "[PLD-qwen35-%@] %-9@ | out=%3d | base=%6.1fms pld=%6.1fms (%.2fx) | tok/pass=%.2f acc=%.0f%% | exact=%@",
                variant, sample.label, pld.tokens.count,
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
            format: "[PLD-qwen35-%@ SUMMARY] exact=%d/%d | tokens=%d | base=%.1fms (%.1f tok/s) -> pld=%.1fms (%.1f tok/s, %.2fx) | tok/pass=%.2f acc=%.1f%% | mem: base=%.1fMB peak=%.1fMB (+%.1fMB)",
            variant, exactMatches, pldSamples.count, totalTokens,
            baseDecodeMs, baseTokS, pldDecodeMs, pldTokS, overallSpeedup,
            Double(totalTokens) / Double(max(totalPasses, 1)),
            Double(totalAccepted) / Double(max(totalProposed, 1)) * 100.0,
            memBaseline, peakMem, peakMem - memBaseline
        ))
    }
}
