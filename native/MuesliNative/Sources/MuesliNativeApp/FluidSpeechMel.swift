import Foundation
import MLX

/// NeMo's single-utterance frontend used by the FluidVoice checkpoint.
struct FluidSpeechMel {
  private let window: MLXArray
  private let filters: MLXArray

  init() {
    var hann = [Float](repeating: 0, count: 512)
    for i in 0..<400 { hann[i + 56] = Float(0.5 - 0.5 * cos(2 * .pi * Double(i) / 399)) }
    window = MLXArray(hann)
    let logStep = log(6.4) / 27
    let maxMel = 15 + log(8.0) / logStep
    let edges = (0..<130).map { index -> Double in
      let mel = Double(index) * maxMel / 129
      return mel < 15 ? mel * 200 / 3 : 1000 * exp(logStep * (mel - 15))
    }
    var weights = [Float](repeating: 0, count: 257 * 128)
    for bin in 0..<257 {
      let hz = Double(bin) * 16000 / 512
      for band in 0..<128 {
        let low = edges[band]
        let mid = edges[band + 1]
        let high = edges[band + 2]
        let triangle = Float(max(0, min((hz - low) / (mid - low), (high - hz) / (high - mid))))
        weights[bin * 128 + band] = Float(Double(triangle) * 2 / (high - low))
      }
    }
    filters = MLXArray(weights, [257, 128])
  }

  func features(_ samples: [Float], frames: Int) -> MLXArray {
    let audio = MLXArray(samples)
    let emphasized = concatenated([audio[..<1], audio[1...] - 0.97 * audio[..<(samples.count - 1)]])
    let signal = padded(emphasized, width: 256)
    let framed = asStrided(signal, [frames + 1, 512], strides: [160, 1])
    let power = abs(MLXFFT.rfft(framed * window)).square()
    let mel = log(matmul(power, filters) + Float(0x1p-24))
    let valid = mel[..<frames]
    let centered = valid - valid.mean(axis: 0)
    let std = sqrt(centered.square().sum(axis: 0) / Float(frames - 1)) + 1e-5
    return concatenated([centered / std, MLXArray.zeros([1, 128])]).expandedDimensions(axis: 0)
  }
}
