import CoreGraphics
import Foundation

public enum SpeakerRosterSource: String, Codable, Sendable, Equatable, Hashable {
    case calendar
    case rolodex
    case contacts
    case ocrDiscovered
}

public struct SpeakerRosterCandidate: Equatable, Hashable, Codable, Sendable {
    public let displayName: String
    public let email: String?
    public let personID: String?
    public let source: SpeakerRosterSource
    public let isSelf: Bool

    public init(
        displayName: String,
        email: String? = nil,
        personID: String? = nil,
        source: SpeakerRosterSource,
        isSelf: Bool = false
    ) {
        self.displayName = displayName
        self.email = email
        self.personID = personID
        self.source = source
        self.isSelf = isSelf
    }
}

public struct OCRNameplateCandidate: Equatable, Sendable {
    public let text: String
    public let normalizedBox: CGRect
    public let confidence: Float
    public let hasActiveSpeakerHighlight: Bool

    public init(
        text: String,
        normalizedBox: CGRect,
        confidence: Float,
        hasActiveSpeakerHighlight: Bool
    ) {
        self.text = text
        self.normalizedBox = normalizedBox
        self.confidence = confidence
        self.hasActiveSpeakerHighlight = hasActiveSpeakerHighlight
    }
}

public struct SpeakerVisualObservation: Equatable, Codable, Sendable {
    public let meetingOffsetSeconds: TimeInterval
    public let visibleNames: [String]
    public let activeSpeakerName: String?
    public let activeConfidence: Double
    public let platform: String?
    public let isSoloStageView: Bool
    /// Incremented on pause/resume so observations never bridge pause boundaries.
    public let epochID: Int

    public init(
        meetingOffsetSeconds: TimeInterval,
        visibleNames: [String],
        activeSpeakerName: String? = nil,
        activeConfidence: Double = 1.0,
        platform: String? = nil,
        isSoloStageView: Bool = false,
        epochID: Int = 0
    ) {
        self.meetingOffsetSeconds = meetingOffsetSeconds
        self.visibleNames = visibleNames
        self.activeSpeakerName = activeSpeakerName
        self.activeConfidence = activeConfidence
        self.platform = platform
        self.isSoloStageView = isSoloStageView
        self.epochID = epochID
    }
}

public enum SpeakerAttributionSource: String, Codable, Sendable, Equatable, Hashable {
    case manual
    case ocrActiveSpeaker
    case oneOnOneRoster
    case llmSummarizer
}

public struct MeetingSpeakerAttribution: Equatable, Codable, Sendable {
    public let speakerKey: String
    public let displayName: String
    public let source: SpeakerAttributionSource
    public let confidence: Double
    public let personID: String?
    public let rejectedNames: [String]

    public init(
        speakerKey: String,
        displayName: String,
        source: SpeakerAttributionSource,
        confidence: Double = 1.0,
        personID: String? = nil,
        rejectedNames: [String] = []
    ) {
        self.speakerKey = speakerKey
        self.displayName = displayName
        self.source = source
        self.confidence = confidence
        self.personID = personID
        self.rejectedNames = rejectedNames
    }
}

/// Pure MuesliCore representation of a diarized speaker interval (no ML dependency).
public struct SpeakerDiarizationInterval: Equatable, Hashable, Codable, Sendable {
    public let speakerId: String
    public let startTimeSeconds: Double
    public let endTimeSeconds: Double
    public let qualityScore: Float

    public init(
        speakerId: String,
        startTimeSeconds: Double,
        endTimeSeconds: Double,
        qualityScore: Float = 1.0
    ) {
        self.speakerId = speakerId
        self.startTimeSeconds = startTimeSeconds
        self.endTimeSeconds = endTimeSeconds
        self.qualityScore = qualityScore
    }
}
