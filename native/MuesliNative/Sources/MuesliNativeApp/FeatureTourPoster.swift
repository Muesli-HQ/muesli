import ImageIO
import SwiftUI

/// A tour owns playback only while its card is on screen. Each GIF plays once.
struct FeatureTourPoster: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGImage?
    @State private var nextFrame = 0
    @State private var paused = false
    @State private var replay = 0
    @State private var finished = false

    nonisolated static func resource(_ name: String, _ ext: String) -> URL? {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Tour087")
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let frame {
                Image(decorative: frame, scale: 2)
                    .resizable()
                    .scaledToFit()
            }
            if !reduceMotion && frame != nil {
                Button {
                    if finished {
                        nextFrame = 0
                        replay += 1
                    } else {
                        paused.toggle()
                    }
                } label: {
                    Image(systemName: finished ? "arrow.counterclockwise" : paused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(controlLabel)
                .help(controlLabel)
                .padding(6)
            }
        }
        .task(id: Playback(paused: paused, replay: replay, reduceMotion: reduceMotion)) {
            await play()
        }
    }

    private var controlLabel: String {
        if finished { return "Replay feature demo" }
        return paused ? "Resume feature demo" : "Pause feature demo"
    }

    private struct Playback: Equatable {
        let paused: Bool
        let replay: Int
        let reduceMotion: Bool
    }

    @MainActor private func play() async {
        guard !Task.isCancelled, reduceMotion || !paused else { return }
        finished = false
        if !reduceMotion {
            let decoder = FeatureTourFrameDecoder(name: name, ext: "gif")
            while !Task.isCancelled, let decoded = await decoder.frame(at: nextFrame) {
                guard !Task.isCancelled else { return }
                frame = decoded.image
                nextFrame += 1
                do { try await Task.sleep(for: .seconds(decoded.delay)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            finished = true
        } else {
            nextFrame = 0
            paused = false
        }
        let still = await FeatureTourFrameDecoder(name: name, ext: "png").frame(at: 0)
        guard !Task.isCancelled else { return }
        if let still { frame = still.image }
    }
}

/// Each playback owns its ImageIO source. Decode on demand, with one frame in flight.
actor FeatureTourFrameDecoder {
    struct Frame: Sendable {
        let image: CGImage
        let delay: Double
    }

    private let name: String
    private let ext: String
    private var source: CGImageSource?

    init(name: String, ext: String) {
        self.name = name
        self.ext = ext
    }

    func frame(at index: Int) -> Frame? {
        guard !Task.isCancelled, index >= 0 else { return nil }
        if source == nil, let url = FeatureTourPoster.resource(name, ext) {
            source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        }
        guard let source, index < CGImageSourceGetCount(source),
              let image = CGImageSourceCreateImageAtIndex(source, index, [
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        return Frame(image: image, delay: max(0.02, gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1))
    }
}
