import Darwin
import Foundation
import MLX
import Testing
@testable import MuesliNativeApp

@Suite("MuesliProASR Performance", .serialized)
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("muesli-bpe-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let tok = try MuesliProASRTokenizer(url: url)
        let ids = tok.encode("abc<|im_end|>ab")
        #expect(ids == [Int32(nextId + 1), Int32(nextId + 2), Int32(nextId)])
        #expect(tok.decode(ids, skipSpecial: true) == "abcab")
        #expect(tok.decode(ids, skipSpecial: false) == "abc<|im_end|>ab")
    }
    #endif

    private static func currentFootprintMB() -> (physMB: Double, peakMB: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (-1, -1) }
        return (Double(info.phys_footprint) / (1024 * 1024), Double(info.ledger_phys_footprint_peak) / (1024 * 1024))
    }

    @Test(
        "Benchmark Muesli Pro ASR latency and RAM",
        .enabled(if: ProcessInfo.processInfo.environment["MUESLI_PRO_ASR_BENCH"] == "1")
    )
    func benchmarkProASR() async throws {
        #if arch(arm64)
        guard #available(macOS 15, *) else { return }
        if let path = ProcessInfo.processInfo.environment["MUESLI_MLX_EVAL_METALLIB"] {
            GPU.metallib = URL(fileURLWithPath: path)
        }
        let clips: [(String, String)] = [
            ("short_3.84s", "/Users/pranavhari/Desktop/hacks/asr-finetune/on-device-dictation/dictation-corpus/eleven-v4-benchmark/audio/af41f43e490a4d53a671.wav"),
            ("med_12.00s", "/Users/pranavhari/Desktop/hacks/asr-finetune/on-device-dictation/dictation-corpus/eleven-v4-benchmark/audio/aace6e0c300e7eb5a61c.wav"),
            ("long_30.40s", "/Users/pranavhari/Desktop/hacks/asr-finetune/on-device-dictation/dictation-corpus/eleven-v4-benchmark/audio/f6f593cca89e9f9bf2fe.wav"),
        ]
        let model: MuesliProASRModel = .pro
        guard model.isAvailableLocally() else {
            Issue.record("Model not downloaded locally")
            return
        }

        let beforeLoad = Self.currentFootprintMB()
        let loadStart = CFAbsoluteTimeGetCurrent()
        try await MuesliProASR.prepare(model: model)
        let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000
        let afterLoad = Self.currentFootprintMB()
        print(String(
            format: "[BENCH] load=%.0fms phys=%.1fMB->%.1fMB peak=%.1fMB mlxActive=%.1fMB mlxCache=%.1fMB",
            loadMs, beforeLoad.physMB, afterLoad.physMB, afterLoad.peakMB,
            Double(Memory.activeMemory) / (1024 * 1024),
            Double(Memory.cacheMemory) / (1024 * 1024)
        ))

        // Warmup
        _ = try await MuesliProASR.transcribe(url: URL(fileURLWithPath: clips[0].1), model: model, cleanup: true)

        for (label, path) in clips {
            let url = URL(fileURLWithPath: path)
            var times: [Double] = []
            var lastText = ""
            for _ in 0..<2 {
                let t0 = CFAbsoluteTimeGetCurrent()
                lastText = try await MuesliProASR.transcribe(
                    url: url,
                    model: model,
                    cleanup: true,
                    appContext: "App: Antigravity",
                    keyTerms: ["Muesli", "Mandaveli", "CoreML", "MLX"]
                )
                times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            }
            let fp = Self.currentFootprintMB()
            print(String(
                format: "[BENCH] clip=%@ run1=%.0fms run2=%.0fms phys=%.1fMB peak=%.1fMB mlxActive=%.1fMB mlxCache=%.1fMB mlxPeak=%.1fMB text=%@",
                label, times[0], times[1], fp.physMB, fp.peakMB,
                Double(Memory.activeMemory) / (1024 * 1024),
                Double(Memory.cacheMemory) / (1024 * 1024),
                Double(Memory.peakMemory) / (1024 * 1024),
                lastText
            ))
        }
        await MuesliProASR.unload()
        let afterUnload = Self.currentFootprintMB()
        print(String(
            format: "[BENCH] after_unload phys=%.1fMB peak=%.1fMB mlxActive=%.1fMB mlxCache=%.1fMB",
            afterUnload.physMB, afterUnload.peakMB,
            Double(Memory.activeMemory) / (1024 * 1024),
            Double(Memory.cacheMemory) / (1024 * 1024)
        ))
        #endif
    }
}
