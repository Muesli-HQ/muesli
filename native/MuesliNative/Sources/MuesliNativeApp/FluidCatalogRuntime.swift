import FluidAudio
import Foundation
import MuesliCore

final class FluidCatalogRuntime {
  let entry: FluidCatalogModel
  let decode: (URL, String) async throws -> SpeechTranscriptionResult

  @available(macOS 15, *)
  init(_ entry: FluidCatalogModel, directory: URL) async throws {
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
        let words = result.words.enumerated().map { index, word in
          SpeechSegment(
            start: word.start,
            end: index + 1 < result.words.count
              ? result.words[index + 1].start : result.durationSeconds, text: word.text, isCompleteWord: true)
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
      decode = { url, pair in
        let languages = pair.split(separator: "-").compactMap {
          CanaryLanguage(rawValue: String($0))
        }
        guard languages.count == 2 else { throw CocoaError(.validationMissingMandatoryProperty) }
        let manager = try CanaryManager(models: models, source: languages[0], target: languages[1])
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
