import AppKit
import ImageIO
import SwiftUI

/// A tour owns playback only while its card is on screen. Each GIF plays once.
struct FeatureTourPoster: View {
    let name: String
    var subdirectory: String = "Tour087"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGImage?
    @State private var nextFrame = 0
    @State private var paused = false
    @State private var replay = 0
    @State private var finished = false

    nonisolated static func resource(_ name: String, _ ext: String, subdirectory: String = "Tour087") -> URL? {
        Bundle.module.url(forResource: name, withExtension: ext, subdirectory: subdirectory)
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
            let decoder = FeatureTourFrameDecoder(name: name, ext: "gif", subdirectory: subdirectory)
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
        let still = await FeatureTourFrameDecoder(name: name, ext: "png", subdirectory: subdirectory).frame(at: 0)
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
    private let subdirectory: String
    private var source: CGImageSource?

    init(name: String, ext: String, subdirectory: String = "Tour087") {
        self.name = name
        self.ext = ext
        self.subdirectory = subdirectory
    }

    func frame(at index: Int) -> Frame? {
        guard !Task.isCancelled, index >= 0 else { return nil }
        if source == nil, let url = FeatureTourPoster.resource(name, ext, subdirectory: subdirectory) {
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

/// Native SwiftUI walkthrough previews built with MuesliTheme tokens so they stay
/// crisp at every scale and adapt cleanly to Light, Dark, and Ultra Dark appearances.
struct FeatureTourLiveDemoView: View {
    let demo: FeatureTourLiveDemo
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: Int = 0
    @State private var paused = false
    @State private var replay = 0
    @State private var finished = false

    static func settledPhase(for demo: FeatureTourLiveDemo) -> Int {
        switch demo {
        case .speakerIdentification: 3
        case .batchAudioImport: 4
        case .fasterMetalModels: 5
        }
    }

    static func stepDelaySeconds(for demo: FeatureTourLiveDemo) -> Double {
        switch demo {
        case .speakerIdentification: 1.05
        case .batchAudioImport: 0.9
        case .fasterMetalModels: 0.45
        }
    }

    private var effectivePhase: Int {
        reduceMotion ? Self.settledPhase(for: demo) : phase
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(MuesliTheme.spacing12)
                .background(MuesliTheme.backgroundBase)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium))
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerMedium)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                        .allowsHitTesting(false)
                )

            if !reduceMotion {
                Button {
                    if finished {
                        phase = 0
                        replay += 1
                    } else {
                        paused.toggle()
                    }
                } label: {
                    Image(systemName: finished ? "arrow.counterclockwise" : paused ? "play.fill" : "pause.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.muesli(.quiet))
                .foregroundStyle(MuesliTheme.textTertiary)
                .accessibilityLabel(controlLabel)
                .help(controlLabel)
                .padding(4)
            }
        }
        .accessibilityElement(children: .contain)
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
        let finalPhase = Self.settledPhase(for: demo)
        if reduceMotion {
            if phase != finalPhase { phase = finalPhase }
            if paused { paused = false }
            if !finished { finished = true }
            return
        }
        guard !Task.isCancelled, !paused else { return }
        if finished { finished = false }
        let delay = Self.stepDelaySeconds(for: demo)
        while !Task.isCancelled, phase < finalPhase {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                phase += 1
            }
        }
        guard !Task.isCancelled else { return }
        if !finished { finished = true }
    }

    @ViewBuilder
    private var content: some View {
        switch demo {
        case .speakerIdentification:
            SpeakerIdentificationTourDemo(phase: effectivePhase)
        case .batchAudioImport:
            BatchAudioImportTourDemo(phase: effectivePhase)
        case .fasterMetalModels:
            FasterMetalModelsTourDemo(phase: effectivePhase)
        }
    }
}

private struct SpeakerIdentificationTourDemo: View {
    let phase: Int

    private var firstResolved: Bool { phase >= 1 }
    private var secondRenaming: Bool { phase == 2 }
    private var secondResolved: Bool { phase >= 3 }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: 6) {
                Image(systemName: "person.2.wave.2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(firstResolved ? MuesliTheme.accentText : MuesliTheme.textTertiary)
                Text(firstResolved ? "Meeting Context · Call & Calendar" : "Transcript")
                    .font(MuesliTheme.font(size: 11, weight: .semibold))
                    .foregroundStyle(firstResolved ? MuesliTheme.textSecondary : MuesliTheme.textTertiary)
                Spacer(minLength: 24)
            }

            VStack(alignment: .leading, spacing: 7) {
                transcriptBubble(
                    speaker: firstResolved ? "Maya Patel" : "Speaker 1",
                    timestamp: "0:14",
                    text: "Let’s finalize the release notes before Friday.",
                    isUser: false,
                    isHighlighted: phase == 1,
                    showsRenameChip: false
                )

                transcriptBubble(
                    speaker: "Me",
                    timestamp: "0:24",
                    text: "Preprod update checks are green.",
                    isUser: true,
                    isHighlighted: false,
                    showsRenameChip: false
                )

                transcriptBubble(
                    speaker: secondResolved ? "Liam Chen" : "Speaker 2",
                    timestamp: "0:36",
                    text: "I’ll link everyone to People right after this.",
                    isUser: false,
                    isHighlighted: secondRenaming || secondResolved,
                    showsRenameChip: secondRenaming
                )
            }
        }
    }

    private func transcriptBubble(
        speaker: String,
        timestamp: String,
        text: String,
        isUser: Bool,
        isHighlighted: Bool,
        showsRenameChip: Bool
    ) -> some View {
        HStack {
            if isUser { Spacer(minLength: 36) }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    HStack(spacing: 3) {
                        Text(speaker)
                            .font(MuesliTheme.font(size: 11, weight: .semibold))
                            .foregroundStyle(
                                showsRenameChip || isHighlighted
                                    ? MuesliTheme.accentText
                                    : MuesliTheme.textSecondary
                            )
                        if showsRenameChip {
                            Image(systemName: "pencil")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(MuesliTheme.accentText)
                        }
                    }
                    .padding(.horizontal, showsRenameChip ? 5 : 0)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(showsRenameChip ? MuesliTheme.surfaceSelected.opacity(0.8) : Color.clear)
                    )

                    Text(timestamp)
                        .font(MuesliTheme.font(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(MuesliTheme.textTertiary)
                }

                Text(text)
                    .font(MuesliTheme.font(size: 12.5, weight: .regular))
                    .foregroundStyle(MuesliTheme.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(isUser ? MuesliTheme.accent.opacity(0.18) : MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(
                        isUser ? MuesliTheme.accent.opacity(0.28) : MuesliTheme.surfaceBorder,
                        lineWidth: 1
                    )
                    .allowsHitTesting(false)
            )

            if !isUser { Spacer(minLength: 24) }
        }
    }
}

private struct BatchAudioImportTourDemo: View {
    let phase: Int

    private struct Item: Identifiable {
        let id: Int
        let fileName: String
        let title: String
        let duration: String
    }

    private let items: [Item] = [
        Item(id: 0, fileName: "design-sync.m4a", title: "Design Sync", duration: "18m"),
        Item(id: 1, fileName: "customer-call.wav", title: "Customer Call", duration: "32m"),
        Item(id: 2, fileName: "q3-planning.mp3", title: "Q3 Planning", duration: "14m"),
    ]

    private var completedCount: Int { min(max(phase - 1, 0), items.count) }
    private var isComplete: Bool { phase >= 4 }

    private var statusText: String {
        switch phase {
        case 0: "3 audio files queued"
        case 1: "1 of 3 · Transcribing…"
        case 2: "2 of 3 · Transcribing…"
        case 3: "3 of 3 · Transcribing…"
        default: "3 meetings imported"
        }
    }

    private var progressFraction: Double {
        switch phase {
        case 0: 0.08
        case 1: 0.34
        case 2: 0.66
        case 3: 0.90
        default: 1.0
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: 8) {
                Text("Product Reviews")
                    .font(MuesliTheme.font(size: 13, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textPrimary)

                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Import")
                        .font(MuesliTheme.font(size: 11, weight: .semibold))
                }
                .foregroundStyle(MuesliTheme.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay(
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                )

                Spacer(minLength: 28)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: isComplete ? "checkmark.circle.fill" : "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isComplete ? MuesliTheme.success : MuesliTheme.accentText)
                    Text(statusText)
                        .font(MuesliTheme.font(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isComplete ? MuesliTheme.textPrimary : MuesliTheme.textSecondary)
                }

                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(MuesliTheme.surfacePrimary)
                        Capsule()
                            .fill(isComplete ? MuesliTheme.success : MuesliTheme.accent)
                            .frame(width: max(8, proxy.size.width * progressFraction))
                    }
                }
                .frame(height: 3.5)
            }
            .padding(.bottom, 2)

            VStack(spacing: 0) {
                ForEach(items) { item in
                    let done = item.id < completedCount || isComplete
                    let active = !isComplete && phase == item.id + 1
                    HStack(spacing: 8) {
                        Image(systemName: done ? "checkmark.circle.fill" : (active ? "waveform" : "doc.text"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(
                                done ? MuesliTheme.success : (active ? MuesliTheme.accentText : MuesliTheme.textTertiary)
                            )
                            .frame(width: 16)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(done ? item.title : item.fileName)
                                .font(MuesliTheme.font(size: 12.5, weight: .semibold))
                                .foregroundStyle(done || active ? MuesliTheme.textPrimary : MuesliTheme.textSecondary)
                                .lineLimit(1)
                            Text(done ? item.fileName : (active ? "Transcribing audio…" : "Waiting in batch"))
                                .font(MuesliTheme.font(size: 10.5, weight: .regular))
                                .foregroundStyle(MuesliTheme.textTertiary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        Text(item.duration)
                            .font(MuesliTheme.font(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(MuesliTheme.textTertiary)
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 8)
                    .background(active ? MuesliTheme.surfaceSelected.opacity(0.45) : Color.clear)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                    if item.id < items.count - 1 {
                        Divider()
                            .overlay(MuesliTheme.surfaceBorder)
                    }
                }
            }
            .padding(4)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            )
        }
    }
}

private struct FasterMetalModelsTourDemo: View {
    let phase: Int

    private struct Row: Identifiable {
        let id: Int
        let logo: String
        let fallbackSymbol: String
        let name: String
        let engine: String
        let highlight: String
        let isMemoryWin: Bool
    }

    private let rows: [Row] = [
        Row(id: 0, logo: "bodhan-logo", fallbackSymbol: "waveform", name: "Bodhan", engine: "Metal", highlight: "4.1× faster", isMemoryWin: false),
        Row(id: 1, logo: "qwen-logo", fallbackSymbol: "sparkles", name: "Cleanup Lite & Pro", engine: "Metal", highlight: "2.7× faster", isMemoryWin: false),
        Row(id: 2, logo: "liquid-logo", fallbackSymbol: "sparkles", name: "Pro Cleanup LFM3", engine: "Metal", highlight: "1.9× faster", isMemoryWin: false),
        Row(id: 3, logo: "muesli_app_icon", fallbackSymbol: "cpu", name: "muesli Pro & Lite", engine: "Metal 4", highlight: "Up to 5× less RAM", isMemoryWin: true),
        Row(id: 4, logo: "cohere-logo", fallbackSymbol: "bolt.fill", name: "Cohere Transcribe 2", engine: "Metal 4", highlight: "macOS 26+", isMemoryWin: false),
    ]

    private static let logoNames = ["bodhan-logo", "qwen-logo", "liquid-logo", "muesli_app_icon", "cohere-logo"]
    @MainActor private static var sharedLogos: [String: NSImage]?
    @State private var logos: [String: NSImage] = Self.sharedLogos ?? [:]

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MuesliTheme.accentText)
                Text("Apple Silicon Metal")
                    .font(MuesliTheme.font(size: 11, weight: .semibold))
                    .foregroundStyle(MuesliTheme.textSecondary)
                Spacer(minLength: 28)
            }

            VStack(spacing: 0) {
                ForEach(rows) { row in
                    let active = phase > row.id
                    HStack(spacing: 6) {
                        brandBadge(logo: row.logo, fallbackSymbol: row.fallbackSymbol)

                        Text(row.name)
                            .font(MuesliTheme.font(size: 12, weight: .semibold))
                            .foregroundStyle(MuesliTheme.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text(row.engine)
                            .font(MuesliTheme.font(size: 10, weight: .semibold))
                            .foregroundStyle(active ? MuesliTheme.accentText : MuesliTheme.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(active ? MuesliTheme.accentSubtle : MuesliTheme.surfacePrimary)
                            )
                            .fixedSize()

                        Text(row.highlight)
                            .font(MuesliTheme.font(size: 11, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(
                                active
                                    ? (row.isMemoryWin ? MuesliTheme.successText : MuesliTheme.textPrimary)
                                    : MuesliTheme.textTertiary
                            )
                            .fixedSize()
                    }
                    .padding(.vertical, 5.5)
                    .padding(.horizontal, 8)
                    .opacity(active ? 1.0 : 0.65)

                    if row.id < rows.count - 1 {
                        Divider()
                            .overlay(MuesliTheme.surfaceBorder)
                    }
                }
            }
            .padding(2)
            .background(MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            )
        }
        .task {
            if let cached = Self.sharedLogos {
                if logos.isEmpty { logos = cached }
                return
            }
            let urls: [(String, URL)] = Self.logoNames.compactMap { name in
                guard let url = Bundle.main.url(forResource: name, withExtension: "png")
                    ?? Bundle.main.url(forResource: name, withExtension: "svg") else { return nil }
                return (name, url)
            }
            let loadedData: [(String, Data)] = await Task.detached(priority: .utility) {
                urls.compactMap { name, url in
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return (name, data)
                }
            }.value
            guard !Task.isCancelled else { return }
            var images: [String: NSImage] = [:]
            for (name, data) in loadedData {
                if let image = NSImage(data: data) {
                    images[name] = image
                }
            }
            Self.sharedLogos = images
            logos = images
        }
    }

    @ViewBuilder
    private func brandBadge(logo: String, fallbackSymbol: String) -> some View {
        if let image = logos[logo] {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 16, height: 16)
                .frame(width: 22, height: 22)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        } else {
            Image(systemName: fallbackSymbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MuesliTheme.textSecondary)
                .frame(width: 22, height: 22)
                .background(MuesliTheme.surfacePrimary)
                .clipShape(RoundedRectangle(cornerRadius: 5))
        }
    }
}
