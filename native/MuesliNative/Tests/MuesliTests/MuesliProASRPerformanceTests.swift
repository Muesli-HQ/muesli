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
}
