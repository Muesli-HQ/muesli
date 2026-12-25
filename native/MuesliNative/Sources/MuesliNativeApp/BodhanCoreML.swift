import Accelerate
import BodhanMetal
import CoreML
import Foundation
import Darwin

@available(macOS 15, *)
final class BodhanCoreML {
    static var weightPrecision: String {
        ProcessInfo.processInfo.environment["MUESLI_BODHAN_WEIGHT_PRECISION"]
            ?? UserDefaults.standard.string(forKey: "bodhanWeightPrecision") ?? "fp16"
    }
    static var decoderRuntime: String {
        ProcessInfo.processInfo.environment["MUESLI_BODHAN_DECODER_RUNTIME"]
            ?? UserDefaults.standard.string(forKey: "bodhanDecoderRuntime") ?? "coreml"
    }
    static var encoderShapePolicy: String {
        ProcessInfo.processInfo.environment["MUESLI_BODHAN_ENCODER_SHAPES"]
            ?? UserDefaults.standard.string(forKey: "bodhanEncoderShapePolicy") ?? "dynamic"
    }
    static var specializeEncoder: Bool {
        if let override = ProcessInfo.processInfo.environment["MUESLI_BODHAN_ENCODER_SPECIALIZE"] { return override == "1" }
        return UserDefaults.standard.bool(forKey: "bodhanEncoderSpecialize")
    }
    struct Tokenizer: Decodable {
        let pieces: [String]
        let special_count: Int
        let eos_id: Int
        let prompts: [String: [Int]]
        let mixed_prompts: [String: [Int]]?

        /// Both decoder runtimes share this vocabulary and prompt validation.
        /// The 512-position cache limit belongs to the CoreML export, not the MLX decoder.
        func validate(vocabularySize: Int = 7152) throws {
            func valid(_ prompt: [Int]) -> Bool {
                (4...256).contains(prompt.count) && prompt.allSatisfy { (0..<vocabularySize).contains($0) }
            }
            guard pieces.count == vocabularySize, (0..<vocabularySize).contains(eos_id),
                  (0...vocabularySize).contains(special_count), prompts["hi"] != nil,
                  prompts.values.allSatisfy(valid),
                  mixed_prompts.map({ Set($0.keys) == Set(prompts.keys) && $0.values.allSatisfy(valid) }) ?? true else {
                throw NSError(domain: "BodhanASR", code: 30, userInfo: [NSLocalizedDescriptionKey: "Invalid Bodhan tokenizer vocabulary or language prompts. Download the model again."])
            }
        }

        /// Derive the upstream mode tokens without changing pinned tokenizer assets.
        func prompt(language: String, mode: BodhanOutputMode) throws -> [Int] {
            guard var prompt = (mode == .mixed ? mixed_prompts : prompts)?[language] else {
                throw NSError(domain: "BodhanASR", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing language prompt."])
            }
            if mode == .romanized {
                guard prompt.count == 10, pieces.indices.contains(prompt[6]), pieces.indices.contains(prompt[7]),
                      pieces[prompt[6]] == "<|noitn|>", pieces[prompt[7]] == "<|noromanized|>",
                      let romanized = pieces.firstIndex(of: "<|romanized|>"), romanized < special_count else {
                    throw NSError(domain: "BodhanASR", code: 30, userInfo: [NSLocalizedDescriptionKey: "This tokenizer does not support romanized output."])
                }
                prompt[7] = romanized
            }
            return prompt
        }

        func automaticPrefix() throws -> [Int] {
            guard let prompt = prompts["hi"], prompt.count >= 4 else {
                throw NSError(domain: "BodhanASR", code: 30, userInfo: [NSLocalizedDescriptionKey: "Missing automatic language detection prompt."])
            }
            return Array(prompt.prefix(3))
        }

        func renderText(from tokens: [Int]) -> String {
            tokens.filter { $0 >= special_count }
                .map { pieces[$0] }
                .joined()
                .replacingOccurrences(of: "▁", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    struct Result: Codable {
        var decoderRuntime: String = "coreml"
        var encoderAsset: String = "coreml/encoder"
        var decoderWeightPrecision: String = "fp16"
        var encoderSpecialized: Bool = false
        var threadQoS: UInt32 = 0
        var thermalState: Int = 0
        var lowPowerMode: Bool = false
        var onMainThread: Bool = false
        var encoderInputFrames: Int = 0
        var encoderValidFrames: Int = 0
        var encoderShapePolicy: String = "dynamic"
        var transferSeconds: Double = 0
        var loopDetected: Bool = false
        var recoveryStage: String = BodhanRecoveryStage.none.rawValue
        var tokensBeforeAbort: Int = 0
        var lidTopCandidates: [String] = []
        var lidScores: [String: Float]? = nil
        let text: String
        let language: String
        let tokens: Int
        let endedWithEOS: Bool
        let frontendSeconds: Double
        let encoderSeconds: Double
        let crossSeconds: Double
        let decodeSeconds: Double
        let predictionSeconds: Double
        let selectionSeconds: Double
        let encoderPolicy: String

        enum CodingKeys: String, CodingKey {
            case decoderRuntime
            case encoderAsset
            case decoderWeightPrecision
            case encoderSpecialized
            case threadQoS
            case thermalState
            case lowPowerMode
            case onMainThread
            case encoderInputFrames
            case encoderValidFrames
            case encoderShapePolicy
            case transferSeconds
            case loopDetected
            case recoveryStage
            case tokensBeforeAbort
            case lidTopCandidates
            case text
            case language
            case tokens
            case endedWithEOS
            case frontendSeconds
            case encoderSeconds
            case crossSeconds
            case decodeSeconds
            case predictionSeconds
            case selectionSeconds
            case encoderPolicy
        }
    }
    private let root: URL
    private let weightPrecision: String
    private(set) var selectedDecoderRuntime: String
    let encoderPolicy: String
    let encoderAsset: String
    let shapePolicy: String
    let encoderSpecialized: Bool
    let encoder: MLModel
    let cross: MLModel!
    let decoder: MLModel!
    private(set) var mlx: BodhanMLXDecoder?
    private(set) var metal: BodhanMetalDecoder?
    let frontend: BodhanFrontend
    let tokenizer: Tokenizer
    private var logitsScratch: [Float] = []

    init(root: URL, model: BodhanModel? = nil, computeUnits: MLComputeUnits = .cpuAndGPU) throws {
        self.root = root
        tokenizer = try JSONDecoder().decode(Tokenizer.self, from: Data(contentsOf: root.appendingPathComponent("native-assets/tokenizer.json")))
        try tokenizer.validate()
        let precision = model.map { $0.isInt8 ? "int8" : "fp16" } ?? Self.weightPrecision
        self.weightPrecision = precision
        let envRuntime = ProcessInfo.processInfo.environment["MUESLI_BODHAN_DECODER_RUNTIME"]
        let requestedRuntime = envRuntime ?? (model == nil ? Self.decoderRuntime : "metal")
        guard ["fp16", "int8"].contains(precision),
              precision != "int8" || requestedRuntime == "mlx" || requestedRuntime == "metal" else {
            throw NSError(domain: "BodhanASR", code: 13, userInfo: [NSLocalizedDescriptionKey: "Bodhan Lite requires the Metal or MLX decoder runtime."])
        }
        let selectedEncoderAsset = model.map { $0.isInt8 ? "variants/int8/encoder" : "coreml/encoder" } ?? ProcessInfo.processInfo.environment["MUESLI_BODHAN_ENCODER_ASSET"].map { "coreml/" + $0 }
            ?? (precision == "int8" ? "experiments/coreml-int8/encoder" : "coreml/encoder")
        encoderAsset = selectedEncoderAsset
        let policy = ProcessInfo.processInfo.environment["MUESLI_BODHAN_ENCODER_COMPUTE"] ?? "gpu"
        encoderPolicy = policy
        shapePolicy = model == nil ? Self.encoderShapePolicy : "buckets"
        let specialize = model == nil ? (Self.encoderShapePolicy == "buckets" && Self.specializeEncoder) : true
        encoderSpecialized = specialize
        func load(_ name: String) throws -> MLModel {
            let selectedConfig = MLModelConfiguration()
            if name == "encoder" && specialize {
                // Both bucket shapes are explicitly warmed before dictation.
                selectedConfig.optimizationHints.reshapeFrequency = .infrequent
            }
            selectedConfig.computeUnits = name == "encoder" ? (policy == "ane" ? .cpuAndNeuralEngine : policy == "all" ? .all : computeUnits) : computeUnits
            let asset = ProcessInfo.processInfo.environment["MUESLI_BODHAN_" + name.uppercased() + "_ASSET"] ?? name
            let assetPath = name == "encoder" ? selectedEncoderAsset : "coreml/\(asset)"
            let compiled = root.appendingPathComponent("\(assetPath).mlmodelc")
            if !FileManager.default.fileExists(atPath: compiled.path) {
                let temp = try MLModel.compileModel(at: root.appendingPathComponent("\(assetPath).mlpackage"))
                try FileManager.default.moveItem(at: temp, to: compiled)
            }
            return try MLModel(contentsOf: compiled, configuration: selectedConfig)
        }
        encoder = try load("encoder")
        if requestedRuntime == "metal" {
            do {
                metal = try BodhanMetalDecoder(root: root, weightPrecision: precision)
                mlx = nil; cross = nil; decoder = nil
                selectedDecoderRuntime = "metal"
            } catch {
                fputs("[bodhan] Metal decoder unavailable (\(error.localizedDescription)); falling back to MLX.\n", stderr)
                metal = nil
                mlx = try BodhanMLXDecoder(root: root, weightPrecision: precision)
                cross = nil; decoder = nil
                selectedDecoderRuntime = "mlx"
            }
        } else if requestedRuntime == "mlx" {
            metal = nil
            mlx = try BodhanMLXDecoder(root: root, weightPrecision: precision)
            cross = nil; decoder = nil
            selectedDecoderRuntime = "mlx"
        } else {
            metal = nil; mlx = nil
            cross = try load("cross")
            decoder = try load("decoder")
            selectedDecoderRuntime = requestedRuntime
        }
        frontend = try BodhanFrontend(constants: root.appendingPathComponent("native-assets/frontend.bin"))
    }

    static func validateDecoderWindow(tokenCount: Int, position: Int) throws {
        guard tokenCount > 0, tokenCount <= 512, position >= 0, position <= 512 - tokenCount else {
            throw NSError(domain: "BodhanASR", code: 31, userInfo: [NSLocalizedDescriptionKey: "Bodhan decoder context exceeds its 512-token capacity."])
        }
    }

    private func floats(_ values: [Float], _ shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float32)
        values.withUnsafeBufferPointer { source in
            array.dataPointer.assumingMemoryBound(to: Float.self).update(from: source.baseAddress!, count: source.count)
        }
        return array
    }
    private func ints(_ values: [Int], _ shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .int32)
        let pointer = array.dataPointer.assumingMemoryBound(to: Int32.self)
        for i in values.indices { pointer[i] = Int32(values[i]) }
        return array
    }
    private func predict(_ model: MLModel, _ inputs: [String: MLMultiArray], state: MLState? = nil) throws -> MLFeatureProvider {
        let features = try MLDictionaryFeatureProvider(dictionary: inputs.mapValues { MLFeatureValue(multiArray: $0) })
        if let state { return try model.prediction(from: features, using: state) }
        return try model.prediction(from: features)
    }
    private func array(_ output: MLFeatureProvider, _ name: String) throws -> MLMultiArray {
        guard let result = output.featureValue(for: name)?.multiArrayValue else {
            throw NSError(domain: "BodhanASR", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing model output \(name)."])
        }
        return result
    }
    private func argmaxLast(_ logits: MLMultiArray) -> Int {
        let last = logits.shape[1].intValue-1
        let base = last * logits.strides[1].intValue
        let stride = logits.strides[2].intValue
        if logits.dataType == .float16 && stride == 1 {
            if logitsScratch.count != tokenizer.pieces.count {
                logitsScratch = Array(repeating: 0, count: tokenizer.pieces.count)
            }
            return logitsScratch.withUnsafeMutableBufferPointer { buffer in
                var source = vImage_Buffer(data: logits.dataPointer.advanced(by: base * 2), height: 1,
                                           width: vImagePixelCount(buffer.count), rowBytes: buffer.count * 2)
                var target = vImage_Buffer(data: buffer.baseAddress!, height: 1,
                                           width: vImagePixelCount(buffer.count), rowBytes: buffer.count * 4)
                vImageConvert_Planar16FtoPlanarF(&source, &target, vImage_Flags(kvImageNoFlags))
                var value: Float = 0
                var index: vDSP_Length = 0
                vDSP_maxvi(buffer.baseAddress!, 1, &value, &index, vDSP_Length(buffer.count))
                return Int(index)
            }
        }
        if logits.dataType == .float32 && stride == 1 {
            var value: Float = 0
            var index: vDSP_Length = 0
            vDSP_maxvi(logits.dataPointer.assumingMemoryBound(to: Float.self) + base,
                       vDSP_Stride(stride), &value, &index, vDSP_Length(tokenizer.pieces.count))
            return Int(index)
        }
        var best = 0
        var score = -Float.infinity
        for token in 0..<tokenizer.pieces.count {
            let offset = base + token * stride
            let value: Float
            switch logits.dataType {
            case .float32: value = logits.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            case .float16: value = Float(logits.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
            default: value = logits[[0, NSNumber(value:last), NSNumber(value:token)]].floatValue
            }
            if value > score { best = token; score = value }
        }
        return best
    }

    private func selectGuardedLast(_ logits: MLMultiArray, generatedTokens: [Int]) -> Int {
        let last = logits.shape[1].intValue - 1
        let base = last * logits.strides[1].intValue
        let stride = logits.strides[2].intValue
        let count = tokenizer.pieces.count
        if logits.dataType == .float16 && stride == 1 {
            if logitsScratch.count != count {
                logitsScratch = Array(repeating: 0, count: count)
            }
            return logitsScratch.withUnsafeMutableBufferPointer { buffer in
                var source = vImage_Buffer(data: logits.dataPointer.advanced(by: base * 2), height: 1,
                                           width: vImagePixelCount(count), rowBytes: count * 2)
                var target = vImage_Buffer(data: buffer.baseAddress!, height: 1,
                                           width: vImagePixelCount(count), rowBytes: count * 4)
                vImageConvert_Planar16FtoPlanarF(&source, &target, vImage_Flags(kvImageNoFlags))
                return BodhanTokenLoopDetector.selectGuardedNextToken(
                    logits: buffer.baseAddress!,
                    count: count,
                    generatedTokens: generatedTokens,
                    eosID: tokenizer.eos_id,
                    specialCount: tokenizer.special_count
                )
            }
        }
        if logits.dataType == .float32 && stride == 1 {
            let pointer = logits.dataPointer.assumingMemoryBound(to: Float.self) + base
            return BodhanTokenLoopDetector.selectGuardedNextToken(
                logits: pointer,
                count: count,
                generatedTokens: generatedTokens,
                eosID: tokenizer.eos_id,
                specialCount: tokenizer.special_count
            )
        }
        if logitsScratch.count != count {
            logitsScratch = Array(repeating: 0, count: count)
        }
        for token in 0..<count {
            let offset = base + token * stride
            switch logits.dataType {
            case .float32: logitsScratch[token] = logits.dataPointer.assumingMemoryBound(to: Float.self)[offset]
            case .float16: logitsScratch[token] = Float(logits.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
            default: logitsScratch[token] = logits[[0, NSNumber(value: last), NSNumber(value: token)]].floatValue
            }
        }
        return BodhanTokenLoopDetector.selectGuardedNextToken(
            logits: logitsScratch,
            generatedTokens: generatedTokens,
            eosID: tokenizer.eos_id,
            specialCount: tokenizer.special_count
        )
    }

    /// Reuse just two input shapes across utterances; warm both before the first dictation.
    func warmupEncoderShapes() throws {
        guard shapePolicy == "buckets" else { return }
        for frames in [1501, 3001] {
            if Task<Never,Never>.isCancelled { throw CancellationError() }
            let output = try predict(encoder, [
                "features": floats(Array(repeating: 0, count: 128*frames), [1,128,frames]),
                "mask": ints((0..<frames).map { $0 < 101 ? 1 : 0 }, [1,frames])])
            // Materialize an output before reporting warmup complete.
            _ = try array(output, "encoder")[0].floatValue
        }
    }

    func transcribe(samples: [Float], language: String? = nil, outputMode: BodhanOutputMode = .native) throws -> Result {
        try transcribe(samples: samples, language: language, outputMode: outputMode, policy: .batch, languagePrior: nil)
    }

    func transcribe(samples: [Float], language: String? = nil, outputMode: BodhanOutputMode = .native, languagePrior: [String: Float]?) throws -> Result {
        try transcribe(samples: samples, language: language, outputMode: outputMode, policy: .batch, languagePrior: languagePrior)
    }

    func transcribePreview(samples: [Float], language: String?, outputMode: BodhanOutputMode) throws -> Result {
        try transcribe(samples: samples, language: language, outputMode: outputMode, policy: .preview, languagePrior: nil)
    }

    private func transcribe(samples: [Float], language: String?, outputMode: BodhanOutputMode,
                            policy: BodhanDecodingPolicy, languagePrior: [String: Float]?) throws -> Result {
        let trace = BodhanProfiling.begin("BodhanTranscription")
        defer { BodhanProfiling.end("BodhanTranscription", trace) }
        let entryQoS = qos_class_self().rawValue
        let entryThermal = ProcessInfo.processInfo.thermalState.rawValue
        let entryLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let entryMainThread = Thread.isMainThread
        guard !samples.isEmpty, samples.count <= 30*16000 else {
            throw NSError(domain: "BodhanASR", code: 4, userInfo: [NSLocalizedDescriptionKey: "The validation runtime accepts 0–30 seconds of 16 kHz audio."])
        }
        if let language, tokenizer.prompts[language] == nil {
            throw NSError(domain: "BodhanASR", code: 5, userInfo: [NSLocalizedDescriptionKey: "Unsupported language \(language)."])
        }
        let audioSeconds = Double(samples.count) / 16000.0
        let start = Date()
        let mel = BodhanProfiling.measure("Frontend") { frontend.compute(samples) }
        let frontendSeconds = Date().timeIntervalSince(start)
        let encodeStart = Date()
        let inputTrace = BodhanProfiling.begin("EncoderInputPreparation")
        let inputFrames = shapePolicy == "buckets" ? (mel.frames <= 1501 ? 1501 : 3001) : mel.frames
        var paddedFeatures = mel.features
        if inputFrames != mel.frames {
            paddedFeatures = [Float](repeating: 0, count: 128*inputFrames)
            paddedFeatures.withUnsafeMutableBufferPointer { destination in
                mel.features.withUnsafeBufferPointer { source in
                    for band in 0..<128 {
                        (destination.baseAddress! + band*inputFrames).update(from: source.baseAddress! + band*mel.frames, count: mel.frames)
                    }
                }
            }
        }
        let inputs = try ["features":floats(paddedFeatures,[1,128,inputFrames]),
                          "mask":ints((0..<inputFrames).map { $0 < mel.frames ? 1 : 0 },[1,inputFrames])]
        BodhanProfiling.end("EncoderInputPreparation", inputTrace)
        let encoded = try BodhanProfiling.measure("CoreMLEncoderPrediction") { try predict(encoder, inputs) }
        let acoustic = try array(encoded,"encoder")
        let length = try array(encoded,"lengths")[0].intValue
        let encoderSeconds = Date().timeIntervalSince(encodeStart)
        if let activeMetal = metal {
            do {
                var result = try activeMetal.generate(acoustic: acoustic, length: length, tokenizer: tokenizer, language: language,
                                                      outputMode: outputMode, policy: policy, audioSeconds: audioSeconds,
                                                      languagePrior: languagePrior, frontendSeconds: frontendSeconds,
                                                      encoderSeconds: encoderSeconds, encoderPolicy: encoderPolicy)
                result.decoderRuntime = selectedDecoderRuntime
                result.encoderAsset = encoderAsset
                result.encoderSpecialized = encoderSpecialized
                result.threadQoS = entryQoS
                result.thermalState = entryThermal
                result.lowPowerMode = entryLowPower
                result.onMainThread = entryMainThread
                result.encoderInputFrames = inputFrames
                result.encoderValidFrames = mel.frames
                result.encoderShapePolicy = shapePolicy
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch let metalError as BodhanMetalError {
                fputs("[bodhan] Metal decoder failed at runtime (\(metalError.localizedDescription)); falling back to MLX.\n", stderr)
                let fallback = try BodhanMLXDecoder(root: root, weightPrecision: weightPrecision)
                mlx = fallback
                metal = nil
                selectedDecoderRuntime = "mlx"
            }
        }
        if let mlx {
            var result = try mlx.generate(acoustic: acoustic, length: length, tokenizer: tokenizer, language: language,
                                          outputMode: outputMode, policy: policy, audioSeconds: audioSeconds,
                                          languagePrior: languagePrior, frontendSeconds: frontendSeconds,
                                          encoderSeconds: encoderSeconds, encoderPolicy: encoderPolicy)
            result.decoderRuntime = selectedDecoderRuntime
            result.encoderAsset = encoderAsset
            result.encoderSpecialized = encoderSpecialized
            result.threadQoS = entryQoS
            result.thermalState = entryThermal
            result.lowPowerMode = entryLowPower
            result.onMainThread = entryMainThread
            result.encoderInputFrames = inputFrames
            result.encoderValidFrames = mel.frames
            result.encoderShapePolicy = shapePolicy
            return result
        }
        let crossStart = Date()
        let kv = try array(predict(cross,["encoder":acoustic]),"cross_kv")
        let crossSeconds = Date().timeIntervalSince(crossStart)
        let t = acoustic.shape[1].intValue
        let crossMask = try floats((0..<t).map { $0 < length ? 0 : -10000 },[1,1,1,t])
        var predictionSeconds = 0.0
        var selectionSeconds = 0.0
        func decode(_ ids: [Int], position: Int, state: MLState) throws -> MLMultiArray {
            try Self.validateDecoderWindow(tokenCount: ids.count, position: position)
            var mask = [Float](repeating: -10000, count: ids.count*512)
            for q in ids.indices { for k in 0...position+q { mask[q*512+k] = 0 } }
            let predictionStart = Date()
            defer { predictionSeconds += Date().timeIntervalSince(predictionStart) }
            return try array(predict(decoder,["ids":ints(ids,[1,ids.count]),
                              "position":ints([position],[1]),"self_mask":floats(mask,[1,1,ids.count,512]),
                              "cross_kv":kv,"cross_mask":crossMask],state:state),"logits")
        }
        let decodeStart = Date()
        let lidScores: [String: Float]?
        let ranked: [String]
        if let language {
            lidScores = nil
            ranked = [language]
        } else {
            let prefix = try tokenizer.automaticPrefix()
            let logits = try decode(prefix, position: 0, state: decoder.makeState())
            var map: [String: Float] = [:]
            map.reserveCapacity(tokenizer.prompts.count)
            for (code, promptTokens) in tokenizer.prompts {
                map[code] = logits[[0, 2, NSNumber(value: promptTokens[3])]].floatValue
            }
            lidScores = map
            ranked = BodhanLanguageRanking.rankedCandidates(scores: map, prior: languagePrior)
        }
        let maxTokens = policy.tokenLimit(outputMode: outputMode, audioSeconds: audioSeconds)
        let resolved = try BodhanLoopRecoveryRunner.run(
            policy: policy,
            explicitLanguage: language,
            rankedLIDCandidates: ranked,
            decodeGreedy: { code in
                var ids = try tokenizer.prompt(language: code, mode: outputMode)
                let state = decoder.makeState()
                var position = 0
                var tokens: [Int] = []
                var ended = false
                let stepLimit = min(maxTokens, 512 - ids.count)
                for _ in 0..<stepLimit {
                    if Task<Never, Never>.isCancelled { throw CancellationError() }
                    let logits = try decode(ids, position: position, state: state)
                    let selectionStart = Date()
                    let next = argmaxLast(logits)
                    selectionSeconds += Date().timeIntervalSince(selectionStart)
                    position += ids.count
                    if next == tokenizer.eos_id { ended = true; break }
                    tokens.append(next)
                    ids = [next]
                    if policy == .batch, let loop = BodhanTokenLoopDetector.detect(in: tokens) {
                        return .init(tokens: tokens, endedWithEOS: false, loopDetection: loop)
                    }
                }
                return .init(
                    tokens: tokens,
                    endedWithEOS: ended,
                    loopDetection: (!ended && policy == .batch) ? BodhanTokenLoopDetector.detect(in: tokens) : nil
                )
            },
            decodeGuarded: { code in
                var ids = try tokenizer.prompt(language: code, mode: outputMode)
                let state = decoder.makeState()
                var position = 0
                var tokens: [Int] = []
                var ended = false
                let stepLimit = min(maxTokens, 512 - ids.count)
                for _ in 0..<stepLimit {
                    if Task<Never, Never>.isCancelled { throw CancellationError() }
                    let logits = try decode(ids, position: position, state: state)
                    let selectionStart = Date()
                    let next = selectGuardedLast(logits, generatedTokens: tokens)
                    selectionSeconds += Date().timeIntervalSince(selectionStart)
                    position += ids.count
                    if next == tokenizer.eos_id { ended = true; break }
                    tokens.append(next)
                    ids = [next]
                    if let loop = BodhanTokenLoopDetector.detect(in: tokens) {
                        return .init(tokens: tokens, endedWithEOS: false, loopDetection: loop)
                    }
                }
                return .init(
                    tokens: tokens,
                    endedWithEOS: ended,
                    loopDetection: !ended ? BodhanTokenLoopDetector.detect(in: tokens) : nil
                )
            },
            hasNonEmptyText: { !tokenizer.renderText(from: $0).isEmpty }
        )
        let text = tokenizer.renderText(from: resolved.tokens)
        var result = Result(
            loopDetected: resolved.loopDetected,
            recoveryStage: resolved.recoveryStage.rawValue,
            tokensBeforeAbort: resolved.tokensBeforeAbort,
            lidTopCandidates: Array(ranked.prefix(2)),
            lidScores: lidScores,
            text: text,
            language: resolved.language,
            tokens: resolved.tokens.count,
            endedWithEOS: resolved.endedWithEOS,
            frontendSeconds: frontendSeconds,
            encoderSeconds: encoderSeconds,
            crossSeconds: crossSeconds,
            decodeSeconds: Date().timeIntervalSince(decodeStart),
            predictionSeconds: predictionSeconds,
            selectionSeconds: selectionSeconds,
            encoderPolicy: encoderPolicy
        )
        result.decoderRuntime = selectedDecoderRuntime
        result.encoderAsset = encoderAsset
        result.encoderSpecialized = encoderSpecialized
        result.threadQoS = entryQoS
        result.thermalState = entryThermal
        result.lowPowerMode = entryLowPower
        result.onMainThread = entryMainThread
        result.encoderInputFrames = inputFrames
        result.encoderValidFrames = mel.frames
        result.encoderShapePolicy = shapePolicy
        return result
    }
}
