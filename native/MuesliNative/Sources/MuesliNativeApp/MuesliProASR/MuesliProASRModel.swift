import Foundation
import MuesliCore

enum MuesliProASRModel: String, CaseIterable {
    case pro = "Muesli-HQ/muesli-pro-asr-v1-mlx-8bit"
    case lite = "Muesli-HQ/muesli-lite-asr-v1-mlx-4bit"

    static let backendID = "muesli-pro-asr"

    var option: BackendOption {
        switch self {
        case .pro:
            return BackendOption(
                backend: Self.backendID,
                model: rawValue,
                label: "Muesli Pro ASR",
                sizeLabel: "~2.1 GB",
                description: "Muesli Pro ASR (8-bit). Transcribes and cleans up English dictation in one pass with maximum accuracy.",
                recommended: false
            )
        case .lite:
            return BackendOption(
                backend: Self.backendID,
                model: rawValue,
                label: "Muesli Lite",
                sizeLabel: "~1.2 GB",
                description: "Muesli Lite (4-bit). Fast, lightweight one-pass English dictation and cleanup.",
                recommended: false
            )
        }
    }

    var tierLabel: String {
        switch self {
        case .pro: return "Muesli Pro (q8)"
        case .lite: return "Muesli Lite (q4)"
        }
    }

    var cacheFolderName: String {
        switch self {
        case .pro: return "muesli-pro-asr-v1-mlx-8bit"
        case .lite: return "muesli-lite-asr-v1-mlx-4bit"
        }
    }

    var revision: String {
        switch self {
        case .pro: return "1335c569d0b8f3f8d192db7c571709e772c4e494"
        case .lite: return "21cc4eb248ce7110ccf324e261dd225853787064"
        }
    }

    func decoderPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = ["config.json", "model.safetensors", "tokenizer.json", "LICENSE"]
        return ManagedASRModelPlan(
            modelID: cacheFolderName,
            repository: rawValue,
            revision: revision,
            cacheDirectory: modelsRoot.appendingPathComponent(cacheFolderName),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: files.map { [$0] }
        )
    }

    static func encoderPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
        let files = [
            "coreml/AudioEncoder-fp16.mlmodelc",
            "assets/config.json",
        ]
        let required = [
            "coreml/AudioEncoder-fp16.mlmodelc/coremldata.bin",
            "coreml/AudioEncoder-fp16.mlmodelc/metadata.json",
            "coreml/AudioEncoder-fp16.mlmodelc/model.mil",
            "coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin",
            "assets/config.json",
        ]
        return ManagedASRModelPlan(
            modelID: "muesli-pro-asr-encoder",
            repository: "FluidInference/lfm3-audio-2b-coreml",
            revision: "f2679c4cc5f854ab5901f6af70d163c4a95ab65c",
            cacheDirectory: modelsRoot.appendingPathComponent("muesli-pro-asr-encoder"),
            selections: [.init(includedPaths: Set(files))],
            requiredArtifactAlternatives: required.map { [$0] }
        )
    }

    /// Reuse the existing full `lfm3-audio-2b-coreml` cache if already present so users do not re-download the 232 MB encoder.
    static func resolvedEncoderDirectory(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> URL? {
        let candidates = [
            encoderPlan(modelsRoot: modelsRoot).cacheDirectory,
            modelsRoot.appendingPathComponent("lfm3-audio-2b-coreml"),
        ]
        for dir in candidates {
            let encoder = dir.appendingPathComponent("coreml/AudioEncoder-fp16.mlmodelc/weights/weight.bin")
            if fileManager.fileExists(atPath: encoder.path) {
                return dir
            }
        }
        return nil
    }

    func plans(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> [ManagedASRModelPlan] {
        if Self.resolvedEncoderDirectory(modelsRoot: modelsRoot, fileManager: fileManager) != nil {
            return [decoderPlan(modelsRoot: modelsRoot)]
        }
        return [decoderPlan(modelsRoot: modelsRoot), Self.encoderPlan(modelsRoot: modelsRoot)]
    }

    func isAvailableLocally(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) -> Bool {
        decoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
            && Self.resolvedEncoderDirectory(modelsRoot: modelsRoot, fileManager: fileManager) != nil
    }

    func deleteOwnedArtifacts(
        modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot(),
        fileManager: FileManager = .default
    ) throws {
        try decoderPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        // Remove the shared encoder only if no sibling Muesli Pro ASR variant remains installed.
        let anySiblingInstalled = Self.allCases.contains { sibling in
            sibling != self && sibling.decoderPlan(modelsRoot: modelsRoot).isAvailableLocally(fileManager: fileManager)
        }
        if !anySiblingInstalled {
            try? Self.encoderPlan(modelsRoot: modelsRoot).delete(fileManager: fileManager)
        }
    }

    static func downloadIDs(for option: BackendOption) -> [String] {
        guard let entry = MuesliProASRModel(rawValue: option.model) else { return [option.model] }
        return [entry.decoderPlan().modelID, encoderPlan().modelID]
    }
}
