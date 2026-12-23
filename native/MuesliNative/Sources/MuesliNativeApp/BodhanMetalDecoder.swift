import Accelerate
import CoreML
import Foundation
import BodhanMetal

/// Pure-Swift Metal decoder adapter. Owned and called serially by BodhanTranscriber.
@available(macOS 15, *)
final class BodhanMetalDecoder {
    let weightPrecision: String
    private let engine: BodhanMetalEngine
    private var fp16Scratch: [UInt16] = []

    init(root: URL, weightPrecision: String = "fp16") throws {
        self.weightPrecision = weightPrecision
        let quantized = weightPrecision == "int8"
        let suffix = quantized ? "mlx-decoder-int8" : "mlx-decoder"
        let candidates = ["variants/" + suffix, "experiments/" + suffix]
        guard let directory = candidates.map({ root.appendingPathComponent($0) }).first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("decoder.safetensors").path)
        }) else {
            throw NSError(domain: "BodhanASR", code: 8, userInfo: [NSLocalizedDescriptionKey: "The decoder weights are missing."])
        }
        if quantized {
            let config = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as? [String: Any]
            let q = config?["quantization"] as? [String: Any]
            guard q?["bits"] as? Int == 8, q?["group_size"] as? Int == 64,
                  q?["mode"] as? String == "affine" else {
                throw NSError(domain: "BodhanASR", code: 11, userInfo: [NSLocalizedDescriptionKey: "Unsupported Bodhan Lite quantization configuration."])
            }
        }
        let url = directory.appendingPathComponent("decoder.safetensors")
        self.engine = try BodhanMetalEngine(safetensorsURL: url, isQuantizedInt8: quantized)
    }

    func generate(
        acoustic: MLMultiArray,
        length: Int,
        tokenizer: BodhanCoreML.Tokenizer,
        language: String?,
        outputMode: BodhanOutputMode,
        policy: BodhanDecodingPolicy = .batch,
        frontendSeconds: Double,
        encoderSeconds: Double,
        encoderPolicy: String
    ) throws -> BodhanCoreML.Result {
        try tokenizer.validate()
        let transferStart = Date()
        guard length > 0, acoustic.shape.count == 3, acoustic.shape[2].intValue == 1024,
              length <= acoustic.shape[1].intValue else {
            throw NSError(domain: "BodhanASR", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid encoder output dimensions."])
        }

        let transferTrace = BodhanProfiling.begin("EncoderOutputToMetal")
        let count = length * 1024
        let contiguous = acoustic.strides[2].intValue == 1 && acoustic.strides[1].intValue == 1024
        let transferSeconds: Double
        let crossSeconds: Double

        if contiguous && acoustic.dataType == .float16 {
            BodhanProfiling.end("EncoderOutputToMetal", transferTrace)
            transferSeconds = Date().timeIntervalSince(transferStart)
            let crossStart = Date()
            let crossTrace = BodhanProfiling.begin("MetalCrossProjection")
            try engine.prepareCrossKV(fp16EncoderData: acoustic.dataPointer, encLen: length)
            BodhanProfiling.end("MetalCrossProjection", crossTrace)
            crossSeconds = Date().timeIntervalSince(crossStart)
        } else {
            if fp16Scratch.count < count {
                fp16Scratch = [UInt16](repeating: 0, count: count)
            }
            if contiguous && acoustic.dataType == .float32 {
                fp16Scratch.withUnsafeMutableBufferPointer { dst in
                    var src = vImage_Buffer(data: acoustic.dataPointer, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
                    var out = vImage_Buffer(data: dst.baseAddress!, height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
                    vImageConvert_PlanarFtoPlanar16F(&src, &out, vImage_Flags(kvImageNoFlags))
                }
            } else {
                var floats = [Float](repeating: 0, count: count)
                for t in 0..<length {
                    for d in 0..<1024 {
                        floats[t * 1024 + d] = acoustic[[0, NSNumber(value: t), NSNumber(value: d)]].floatValue
                    }
                }
                floats.withUnsafeMutableBufferPointer { srcBuf in
                    fp16Scratch.withUnsafeMutableBufferPointer { dst in
                        var src = vImage_Buffer(data: srcBuf.baseAddress!, height: 1, width: vImagePixelCount(count), rowBytes: count * 4)
                        var out = vImage_Buffer(data: dst.baseAddress!, height: 1, width: vImagePixelCount(count), rowBytes: count * 2)
                        vImageConvert_PlanarFtoPlanar16F(&src, &out, vImage_Flags(kvImageNoFlags))
                    }
                }
            }
            BodhanProfiling.end("EncoderOutputToMetal", transferTrace)
            transferSeconds = Date().timeIntervalSince(transferStart)
            let crossStart = Date()
            let crossTrace = BodhanProfiling.begin("MetalCrossProjection")
            try fp16Scratch.withUnsafeBytes { raw in
                try engine.prepareCrossKV(fp16EncoderData: raw.baseAddress!, encLen: length)
            }
            BodhanProfiling.end("MetalCrossProjection", crossTrace)
            crossSeconds = Date().timeIntervalSince(crossStart)
        }

        let decodeStart = Date()
        let decodeTrace = BodhanProfiling.begin("MetalDecode")
        defer { BodhanProfiling.end("MetalDecode", decodeTrace) }

        var chosen = language
        if chosen == nil {
            let prefix = try tokenizer.automaticPrefix()
            let scores = try engine.prefixLogits(prefix: prefix, encLen: length)
            chosen = tokenizer.prompts.keys.sorted().max {
                scores[tokenizer.prompts[$0]![3]] < scores[tokenizer.prompts[$1]![3]]
            }
        }
        guard let chosen else {
            throw NSError(domain: "BodhanASR", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing language prompt."])
        }

        let prompt = try tokenizer.prompt(language: chosen, mode: outputMode)
        let maxTokens = policy.tokenLimit(outputMode: outputMode)
        let (tokens, ended) = try engine.decode(prompt: prompt, encLen: length, eosID: tokenizer.eos_id, maxTokens: maxTokens)
        try policy.validateCompletion(endedWithEOS: ended, language: chosen)

        let seconds = Date().timeIntervalSince(decodeStart)
        let text = tokens
            .filter { $0 >= tokenizer.special_count }
            .map { tokenizer.pieces[$0] }
            .joined()
            .replacingOccurrences(of: "▁", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var result = BodhanCoreML.Result(
            text: text,
            language: chosen,
            tokens: tokens.count,
            endedWithEOS: ended,
            frontendSeconds: frontendSeconds,
            encoderSeconds: encoderSeconds,
            crossSeconds: crossSeconds,
            decodeSeconds: seconds,
            predictionSeconds: seconds,
            selectionSeconds: 0,
            encoderPolicy: encoderPolicy
        )
        result.decoderWeightPrecision = weightPrecision
        result.transferSeconds = transferSeconds
        return result
    }
}
