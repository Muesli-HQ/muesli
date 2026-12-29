import Foundation
import Metal

/// A loaded model, whichever engine runs it: `Engine` (standard Nano, its 8-bit version, the 2.15B model) or
/// `CompactEngine` (the 200 MB and 132 MB models). Anything that only needs text from sound should ask for one of these
/// rather than an engine, so that it works with every model. Not thread-safe; one transcription at a time.
public protocol SpeechModel: AnyObject {
    var folder: URL { get }
    var config: Model.Config { get }
    var device: MTLDevice { get }
    var gpuProfile: GPUProfile { get }

    /// Transcribes 16 kHz mono samples in [-1, 1).
    func transcribe(_ audio: [Float], mode: Engine.Mode, language: String) throws -> (text: String, timing: Engine.Timing)
    /// The same, with each word's times when `timestamps` is set. A model that can't time words throws
    /// `EngineError.unsupported`, here and in `align`.
    func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, timestamps: Bool) throws -> Engine.Transcript
    /// The same, with how sure the model was of each word when `confidence` is set. A model that can't tell throws
    /// `EngineError.unsupported`.
    func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, timestamps: Bool, confidence: Bool) throws -> Engine.Transcript
    /// Times the words of a transcript you already have.
    func align(_ audio: [Float], text: String, language: String) throws
        -> (words: [Engine.Word], timing: Engine.Timing, alignSeconds: Double, alignmentError: String?)
    /// Takes a second look at uncertain words. See `Engine.transcribeBeam` for the settings.
    func transcribeBeam(_ audio: [Float], mode: Engine.Mode, language: String, beamWidth: Int, marginTau: Float, lengthAlpha: Double,
                        maxBeamTokens: Int?, isCancelled: () -> Bool) throws -> Engine.BeamResult
    /// Makes what the first `transcribeBeam` call would make otherwise.
    func prepareBeamSearch() throws
    /// The same answer as without `guess`, sooner when the guess is close to it: the `tokens` of an earlier read of the
    /// start of the same sound, say. They come back empty from a model that has no use for a guess.
    func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, guess: [Int]) throws
        -> (text: String, tokens: [Int], timing: Engine.Timing)
    /// Makes what the first guess would make otherwise.
    func prepareGuesses() throws
    /// Keeps the GPU's clocks up while someone is speaking. See `Engine.keepWarm`.
    func keepWarm() throws
}

extension SpeechModel {
    public func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, timestamps: Bool, confidence: Bool) throws -> Engine.Transcript {
        guard !confidence else {
            throw EngineError.unsupported("the small models can't score words yet; use the standard Nano, 8-bit or 2.15B model")
        }
        return try transcribe(audio, mode: mode, language: language, timestamps: timestamps)
    }
    public func transcribe(_ audio: [Float], mode: Engine.Mode, language: String, guess: [Int]) throws
        -> (text: String, tokens: [Int], timing: Engine.Timing) {
        let r = try transcribe(audio, mode: mode, language: language)
        return (r.text, [], r.timing)
    }
    public func prepareGuesses() throws {}
}
