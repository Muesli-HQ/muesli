import FluidAudio
import Foundation
import MuesliCore

enum FluidCatalogModel: String, CaseIterable {
  case speechPro = "FluidVoice-Labs/fluid-speech-pro-mlx"
  case unified = "FluidInference/nemotron-labs-unified-asr-0.6b-coreml"
  case lite = "FluidInference/nemotron-3.5-transcribe-lite-coreml"
  case barkClean = "FluidInference/bark-3.0-coreml/bark-3.0-clean"
  case canary = "FluidInference/canary-1b-v2-coreml"
  case lfm = "FluidInference/lfm3-audio-2b-coreml"

  var option: BackendOption {
    switch self {
    case .speechPro:
      return BackendOption(
        backend: "fluid-catalog", model: rawValue, label: "Fluid Speech Pro (Clean)", sizeLabel: "806 MB",
        description: "Dictate in 25 languages with fewer fillers and repeated words.", recommended: false)
    case .unified:
      return BackendOption(
        backend: "fluid-catalog", model: rawValue, label: "Nemotron Unified", sizeLabel: "626 MB",
        description: "Dictate in 25 European languages.", recommended: false)
    case .lite:
      return BackendOption(
        backend: "fluid-catalog", model: rawValue, label: "Nemotron 3.5 Transcribe Lite",
        sizeLabel: "1.57 GB", description: "Transcribe meetings and see who spoke when.",
        recommended: false)
    case .barkClean:
      return BackendOption(
        backend: "fluid-catalog", model: rawValue, label: "Bark 3.0 Clean", sizeLabel: "447 MB",
        description: "Write English dictation with fewer fillers and false starts.",
        recommended: false)
    case .canary:
      return BackendOption(
        backend: "fluid-catalog", model: rawValue, label: "Canary 1B v2", sizeLabel: "570 MB",
        description:
          "Translate spoken English into another language, or translate speech into English.",
        recommended: false)
    case .lfm:
      return BackendOption(
        backend: "fluid-catalog", model: rawValue, label: "LFM3 Audio 2B", sizeLabel: "2.62 GB",
        description: "Turn a recording into punctuated text on your Mac.", recommended: false)
    }
  }

  var logo: String {
    switch self {
    case .speechPro: return "fluidvoice-logo"
    case .barkClean: return "loyal-logo"
    case .lfm: return "liquid-logo"
    default: return "nvidia-logo"
    }
  }

  var plan: ManagedASRModelPlan {
    switch self {
    case .speechPro:
      let files = ["config.json", "model.8bit.safetensors", "clean-mode.safetensors", "LICENSE", "NOTICE"]
      return ManagedASRModelPlan(
        modelID: "fluid-speech-pro-mlx", repository: rawValue, revision: "aeb1d4e43487586b15d86c0a1dd4511e1cf6b7a0",
        cacheDirectory: ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent("fluid-speech-pro-mlx"),
        selections: [.init(includedPaths: Set(files))], requiredArtifactAlternatives: files.map { [$0] })
    case .unified:
      return Self.makePlan(
        repo: "nemotron-labs-unified-asr-0.6b-coreml",
        revision: "bd13ddde81d3134719c520845346b3252daf3175",
        folder: "nemotron-labs-unified-asr-0.6b-coreml", remote: "coreml",
        files: [
          "nemotron_unified_encoder_int8.mlmodelc", "nemotron_unified_decoder.mlmodelc",
          "nemotron_unified_joint_decision_single_step.mlmodelc", "vocab.json", "metadata.json",
        ])
    case .lite:
      return Self.makePlan(
        repo: "nemotron-3.5-transcribe-lite-coreml",
        revision: "31ecb73ab8a541001c0952802b478384cf9f0691",
        folder: "nemotron-3.5-transcribe-lite-coreml", remote: nil,
        files: [
          "coreml/lite_encoder_w48.mlmodelc", "coreml/lite_ctc_head_w48.mlmodelc",
          "assets/vocab.json", "assets/mel_filterbank.bin", "assets/mel_window.bin",
        ])
    case .barkClean:
      return Self.makePlan(
        repo: "bark-3.0-coreml", revision: "73b0c0da665d29ea0332e9f0d32da8e26a4cdb38",
        folder: "bark-3.0-clean", remote: "bark-3.0-clean",
        files: [
          "Encoder.mlmodelc", "Decoder.mlmodelc", "Preprocessor.mlmodelc",
          "JointDecisionv3.mlmodelc", "parakeet_vocab.json", "NOTICE",
        ])
    case .canary:
      return Self.makePlan(
        repo: "canary-1b-v2-coreml", revision: "224631d3724c8f34c2d4d99b92e7e26cd6d2f93b",
        folder: "canary-1b-v2-coreml", remote: nil,
        files: [
          "EncoderInt4.mlmodelc", "DecoderInt4.mlmodelc", "Preprocessor.mlmodelc",
          "Projection.mlmodelc", "vocab.json",
        ])
    case .lfm:
      return Self.makePlan(
        repo: "lfm3-audio-2b-coreml", revision: "f2679c4cc5f854ab5901f6af70d163c4a95ab65c",
        folder: "lfm3-audio-2b-coreml", remote: nil,
        files: [
          "coreml/LFM3-A-C4160-int8b32.mlmodelc", "coreml/LFM3-B-C4160-int8b32.mlmodelc",
          "coreml/LFM3-Head-int8b32.mlmodelc", "coreml/AudioEncoder-fp16.mlmodelc",
          "assets/config.json", "assets/tokenizer.json", "assets/embed_tokens.f16.bin",
        ])
    }
  }

  static let speakerPlan = ManagedASRModelPlan(
    modelID: "nemotron-lite-speakers", repository: "FluidInference/nemotron-3-diarization-coreml",
    revision: "25a90f97f254428d4b30374b76af9c74fdee8327",
    cacheDirectory: ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent(
      "muesli-nemotron-lite-speakers"),
    selections: [
      .init(
        remoteDirectory: "monolithic/v2", includedPaths: ["Nemotron3Diarizer_offline.mlmodelc"]),
      .init(includedPaths: ["learnable_sil_emb.bin"]),
    ],
    requiredArtifactAlternatives: [
      ["Nemotron3Diarizer_offline.mlmodelc/weights/weight.bin"], ["learnable_sil_emb.bin"],
    ])

  static func downloadIDs(for option: BackendOption) -> [String] {
    FluidCatalogModel(rawValue: option.model)?.plans.map(\.modelID) ?? [option.model]
  }

  // Silero belongs to the shared FluidAudio cache and must survive removal of Canary.
  var ownedPlans: [ManagedASRModelPlan] { self == .lite ? [plan, Self.speakerPlan] : [plan] }

  var plans: [ManagedASRModelPlan] { self == .canary ? ownedPlans + [Self.sileroPlan()] : ownedPlans }

  static func sileroPlan(modelsRoot: URL = ManagedASRModelPlans.fluidAudioModelsRoot()) -> ManagedASRModelPlan {
    let bundle = ModelNames.VAD.sileroVadFile
    return .init(
      modelID: Repo.vad.rawValue, repository: Repo.vad.rawValue,
      revision: "b419383c55c110e2c9271fa6ee0ea83d03c70d96",
      cacheDirectory: modelsRoot.appendingPathComponent(Repo.vad.folderName),
      selections: [.init(includedPaths: [bundle])],
      requiredArtifactAlternatives: ["coremldata.bin", "model.mil", "metadata.json", "weights/weight.bin"]
        .map { [bundle + "/" + $0] })
  }

  private static func makePlan(
    repo: String, revision: String, folder: String, remote: String?, files: [String]
  ) -> ManagedASRModelPlan {
    ManagedASRModelPlan(
      modelID: folder, repository: "FluidInference/" + repo, revision: revision,
      cacheDirectory: ManagedASRModelPlans.fluidAudioModelsRoot().appendingPathComponent(folder),
      selections: [.init(remoteDirectory: remote, includedPaths: Set(files))],
      requiredArtifactAlternatives: files.flatMap { path in
        path.hasSuffix(".mlmodelc")
          ? [[path + "/coremldata.bin"], [path + "/weights/weight.bin"]] : [[path]]
      })
  }
}
