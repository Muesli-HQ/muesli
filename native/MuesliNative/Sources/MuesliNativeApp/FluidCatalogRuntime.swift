import FluidAudio
import Foundation
import MuesliCore

enum CanaryLanguagePair {
  static func parse(_ value: String) -> (source: CanaryLanguage, target: CanaryLanguage)? {
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let source = CanaryLanguage(rawValue: String(parts[0])),
          let target = CanaryLanguage(rawValue: String(parts[1])),
          source == target || source == .english || target == .english else { return nil }
    return (source, target)
  }
}

final class FluidCatalogRuntime {
  let entry: FluidCatalogModel
  let decode: (URL, String) async throws -> SpeechTranscriptionResult

  @available(macOS 15, *)
  init(_ entry: FluidCatalogModel, directory: URL, sileroPlan: ManagedASRModelPlan = FluidCatalogModel.sileroPlan()) async throws {
    self.entry = entry
    switch entry {
    case .speechPro:
      let model = try FluidSpeechMLX(directory: directory)
      decode = { url, _ in
        let reader = try DiarizationPCMWindowReader(url: url)
        var samples: [Float] = []
        var parts: [String] = []
        var previous = ""
        func appendTranscript() throws {
          let text = try model.transcribe(samples: samples)
          let addition = MeetingRecordingTranscriber.removingOverlap(previous: previous, next: text)
          if !addition.isEmpty { parts.append(addition) }
          previous = String(text.suffix(400))
        }
        while let window = try reader.next() {
          samples.append(contentsOf: window.samples)
          // Bound attention memory while retaining speech across long-recording boundaries.
          if samples.count >= 16_000 * 60 && window.fraction < 1 {
            try appendTranscript()
            samples = Array(samples.suffix(Int(16_000 * MeetingRecordingTranscriber.overlapSeconds)))
          }
        }
        try appendTranscript()
        return .init(text: parts.joined(separator: " "), segments: [])
      }
    case .unified:
      let manager = UnifiedAsrManager(config: UnifiedConfig(family: .nemotronMultilingual(.auto)))
      try await manager.loadModels(from: directory)
      decode = { url, _ in
        let samples = try AudioConverter().resampleAudioFile(url)
        return .init(text: try await manager.transcribe(samples), segments: [])
      }
    case .lite:
      let manager = NemotronTranscribeLiteManager(
        models: try NemotronTranscribeLiteModels.load(from: directory))
      decode = { url, _ in
        let result = try await manager.transcribe(audioURL: url)
        // CTC identifies the first 40 ms frame, with no acoustic word-end timestamp.
        let words = result.words.map { word in
          SpeechSegment(start: word.start, end: min(word.start + 0.04, result.durationSeconds),
                        text: word.text, isCompleteWord: true)
        }
        return .init(text: result.text, segments: words, words: words)
      }
    case .barkClean:
      let models = try AsrModels.loadLocal(
        from: directory, version: .bark3Clean)
      let manager = AsrManager(config: .default)
      try await manager.loadModels(models)
      decode = { url, _ in
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let result = try await manager.transcribe(url, decoderState: &state)
        return .init(text: result.text, segments: [])
      }
    case .canary:
      let models = try CanaryModels.load(from: directory)
      var translationVAD: VadManager?
      decode = { url, pair in
        guard let languages = CanaryLanguagePair.parse(pair) else { throw CocoaError(.validationMissingMandatoryProperty) }
        let manager = try CanaryManager(models: models, source: languages.source, target: languages.target)
        if languages.source != languages.target {
          let vad: VadManager
          if let translationVAD {
            vad = translationVAD
          } else {
            let cache = try await ManagedASRModelDownloader.downloadIfNeeded(sileroPlan)
            vad = try await GemmaNativeAudioModels.loadInstalledVAD(
              modelURL: cache.appendingPathComponent(ModelNames.VAD.sileroVadFile))
            translationVAD = vad
          }
          return .init(text: try await manager.transcribe(audioURL: url, vad: vad), segments: [])
        }
        return .init(text: try await manager.transcribe(audioURL: url), segments: [])
      }
    case .lfm:
      let manager = try await LFM3AudioManager(
        models: LFM3AudioModels.load(from: directory, includeSpeech: false))
      decode = { url, _ in .init(text: try await manager.transcribe(url).text, segments: []) }
    }
  }

  static func diarize(_ url: URL, progress: @Sendable (Double) async -> Void) async throws
    -> [TimedSpeakerSegment]
  {
    let config = Nemotron3Config.offline
    // The offline graph exceeds the Neural Engine compiler limit. Use the GPU for recorded meetings.
    let models = try await ManagedASRModelDownloader.loadValidated(FluidCatalogModel.speakerPlan) { directory in
      try await Nemotron3Models.load(config: config, directory: directory, computeUnits: .cpuAndGPU)
    }
    let session = Nemotron3Diarizer(config: config, models: models)
    let reader = try DiarizationPCMWindowReader(url: url)
    var probabilities: [Float] = []
    while let window = try reader.next() {
      session.appendAudio(window.samples)
      for result in try session.processBufferedAudio() {
        probabilities.append(contentsOf: result.probabilities)
      }
      await progress(window.fraction)
    }
    for result in try session.finishStream() {
      probabilities.append(contentsOf: result.probabilities)
    }
    return Nemotron3Diarizer.segments(
      probabilities: probabilities, frameCount: probabilities.count / config.numSpeakers,
      numSpeakers: config.numSpeakers
    ).map {
      TimedSpeakerSegment(
        speakerId: String($0.speakerIndex + 1), embedding: [], startTimeSeconds: $0.startSeconds,
        endTimeSeconds: $0.endSeconds, qualityScore: 1)
    }
  }
}
