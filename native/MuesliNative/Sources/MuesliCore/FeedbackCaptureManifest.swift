import Foundation

public enum FeedbackCaptureState: String, Codable, Sendable {
    case recording, processing, ready, recovered, failed
}

public struct FeedbackCaptureFailure: Codable, Equatable, Sendable {
    public var stage: String
    public var message: String
    public init(stage: String, message: String) { self.stage = stage; self.message = message }
}

/// Geometry is frozen before preparation. No window title or typed content is retained.
public struct FeedbackCaptureTarget: Codable, Equatable, Sendable {
    public struct Frame: Codable, Equatable, Sendable {
        public let x: Double, y: Double, width: Double, height: Double, scale: Double
        public init(x: Double, y: Double, width: Double, height: Double, scale: Double) {
            self.x = x; self.y = y; self.width = width; self.height = height; self.scale = scale
        }
    }
    public let mode: String
    public let displayId: UInt32
    public let frame: Frame
    public let appName: String
    /// Region coordinates are relative to the display's top-left in points.
    public let region: Frame?
    public let windowID: UInt32?
    /// Initial window bounds in global display points, used to interpret saved input geometry.
    public let windowFrame: Frame?
    public init(displayId: UInt32, frame: Frame, appName: String,
                region: Frame? = nil, windowID: UInt32? = nil, windowFrame: Frame? = nil) {
        mode = windowID != nil ? "window" : (region != nil ? "region" : "display")
        self.displayId = displayId; self.frame = frame; self.appName = appName
        self.region = region; self.windowID = windowID; self.windowFrame = windowFrame
    }
    public var captureFrame: Frame {
        if let windowFrame { return windowFrame }
        if let region {
            return .init(x: frame.x + region.x, y: frame.y + region.y,
                         width: region.width, height: region.height, scale: region.scale)
        }
        return frame
    }
}

public struct FeedbackCaptureManifest: Codable, Equatable, Sendable {
    /// Top-left normalized window content in the encoded frame, on the video clock.
    public struct WindowLayout: Codable, Equatable, Sendable {
        public let videoMs: Int64
        public let rect: CGRect
        public init(videoMs: Int64, rect: CGRect) {
            self.videoMs = videoMs; self.rect = rect
        }
    }

    public let version: Int
    public let id: String
    public let createdAtMs: Int64
    public var durationMs: Int64
    public var state: FeedbackCaptureState
    public let target: FeedbackCaptureTarget
    public var video: String?
    public var videoOffsetMs: Int64?
    public var windowLayouts: [WindowLayout] = []
    public var audio: String?
    public var transcript: FeedbackCaptureTranscript?
    public var events: [FeedbackCaptureEvent] = []
    public var strokes: [FeedbackCaptureStroke] = []
    public var marks: [FeedbackCaptureMark] = []
    public var inputGaps: [FeedbackCaptureInputGap] = []
    public var keyframes: [FeedbackCaptureKeyframe] = []
    public var contactSheet: String?
    public var failures: [FeedbackCaptureFailure]
    /// Also journaled before Finish, so crash recovery preserves sample zero.
    public var microphoneStartFrame: Int64?
    public var videoStartFrame: Int64?

    public init(id: String, createdAtMs: Int64, target: FeedbackCaptureTarget) {
        version = 1; self.id = id; self.createdAtMs = createdAtMs; self.target = target
        durationMs = 0; state = .recording; failures = []
    }
    public static func milliseconds(frame: Int64, origin: Int64) -> Int64 {
        Int64((Double(frame - origin) / 16).rounded())
    }
    public mutating func alignClocks() {
        if let mic = microphoneStartFrame, let video = videoStartFrame {
            videoOffsetMs = Self.milliseconds(frame: video, origin: mic)
        }
    }
    enum CodingKeys: String, CodingKey {
        case version, id, createdAtMs, durationMs, state, target, video, videoOffsetMs, windowLayouts, audio, failures
        case microphoneStartFrame, videoStartFrame, transcript, events, strokes, marks, inputGaps, keyframes, contactSheet
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        guard version == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c, debugDescription: "Unsupported Vidshot capture version \(version)")
        }
        id = try c.decode(String.self, forKey: .id)
        createdAtMs = try c.decode(Int64.self, forKey: .createdAtMs)
        durationMs = try c.decode(Int64.self, forKey: .durationMs)
        state = try c.decode(FeedbackCaptureState.self, forKey: .state)
        target = try c.decode(FeedbackCaptureTarget.self, forKey: .target)
        video = try c.decodeIfPresent(String.self, forKey: .video)
        audio = try c.decodeIfPresent(String.self, forKey: .audio)
        // Transcript is derived metadata; corruption here must not hide retained media.
        transcript = try? c.decode(FeedbackCaptureTranscript.self, forKey: .transcript)
        videoOffsetMs = try c.decodeIfPresent(Int64.self, forKey: .videoOffsetMs)
        windowLayouts = (try? c.decode([WindowLayout].self, forKey: .windowLayouts)) ?? []
        microphoneStartFrame = try c.decodeIfPresent(Int64.self, forKey: .microphoneStartFrame)
        videoStartFrame = try c.decodeIfPresent(Int64.self, forKey: .videoStartFrame)
        // These cached sidecars can be rebuilt from the event journal and media.
        events = (try? c.decodeIfPresent([FeedbackCaptureEvent].self, forKey: .events)) ?? []
        keyframes = (try? c.decodeIfPresent([FeedbackCaptureKeyframe].self, forKey: .keyframes)) ?? []
        strokes = (try? c.decodeIfPresent([FeedbackCaptureStroke].self, forKey: .strokes)) ?? []
        marks = (try? c.decodeIfPresent([FeedbackCaptureMark].self, forKey: .marks)) ?? []
        // Input gaps have no rebuild source, so skip malformed entries individually.
        var decodedInputGaps: [FeedbackCaptureInputGap] = []
        if var inputGapEntries = try? c.nestedUnkeyedContainer(forKey: .inputGaps) {
            while !inputGapEntries.isAtEnd {
                guard let entry = try? inputGapEntries.superDecoder() else { break }
                if let gap = try? FeedbackCaptureInputGap(from: entry) { decodedInputGaps.append(gap) }
            }
        }
        inputGaps = decodedInputGaps
        contactSheet = try? c.decode(String.self, forKey: .contactSheet)
        var decodedFailures: [FeedbackCaptureFailure] = []
        if var failureEntries = try? c.nestedUnkeyedContainer(forKey: .failures) {
            while !failureEntries.isAtEnd {
                guard let entry = try? failureEntries.superDecoder() else { break }
                if let failure = try? FeedbackCaptureFailure(from: entry) { decodedFailures.append(failure) }
            }
        }
        failures = decodedFailures
    }
}

public struct FeedbackCaptureRecord: Identifiable, Sendable {
    public let id: String
    public let createdAt: Double
    public let durationMs: Int64
    public let state: FeedbackCaptureState
    public let bundlePath: String
    public let title: String
}
