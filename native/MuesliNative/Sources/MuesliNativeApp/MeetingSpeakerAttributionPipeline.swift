import FluidAudio
import Foundation
import MuesliCore

struct MeetingSpeakerAttributionResult: Equatable, Sendable {
    let speakerLabelOverrides: [String: String]
    let attributions: [MeetingSpeakerAttribution]
    let discoveredParticipants: [SpeakerRosterCandidate]

    static let empty = MeetingSpeakerAttributionResult(
        speakerLabelOverrides: [:],
        attributions: [],
        discoveredParticipants: []
    )
}

/// Bridges zero-ML call-window OCR frames (`[CapturedSpeakerFrame]`) and authorized
/// roster snapshots (`[ContactRosterEntry]`) with `SpeakerNameResolver`.
///
/// Strictly fail-closed: empty inputs never throw or block transcript finalization.
enum MeetingSpeakerAttributionPipeline {
    static let minimumStandaloneDiscoveredFrameCount = 3
    static let talkingBannerConfidence: Double = 0.95
    static let minimumHighlightConfidence: Double = 0.70

    static func rosterCandidates(from entries: [ContactRosterEntry]) -> [SpeakerRosterCandidate] {
        entries.compactMap { entry in
            let trimmed = entry.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return SpeakerRosterCandidate(
                displayName: trimmed,
                email: entry.email,
                personID: entry.personID,
                source: mapRosterSource(entry.source),
                isSelf: entry.isSelf
            )
        }
    }

    static func visualObservations(
        from frames: [CapturedSpeakerFrame],
        roster: [SpeakerRosterCandidate]
    ) -> [SpeakerVisualObservation] {
        guard !frames.isEmpty else { return [] }

        var observations: [SpeakerVisualObservation] = []
        observations.reserveCapacity(frames.count)

        for frame in frames {
            guard frame.meetingOffsetSeconds.isFinite, !frame.nameplates.isEmpty else {
                continue
            }

            var visibleNames: [String] = []
            var seenVisibleFolded: Set<String> = []

            var bestBanner: (name: String, confidence: Float)?
            var bestHighlight: (name: String, score: Double, confidence: Float)?

            for nameplate in frame.nameplates {
                guard !OCRNameplateParser.isSelfTagged(nameplate.text) else { continue }

                if let rawBannerName = OCRNameplateParser.extractTalkingBannerName(from: nameplate.text) {
                    guard !OCRNameplateParser.isSelfName(rawBannerName, roster: roster) else { continue }
                    let canonical = canonicalDisplayName(for: rawBannerName, roster: roster)
                    let folded = foldName(canonical)
                    guard !folded.isEmpty else { continue }

                    if seenVisibleFolded.insert(folded).inserted {
                        visibleNames.append(canonical)
                    }
                    if let current = bestBanner {
                        if nameplate.confidence > current.confidence
                            || (nameplate.confidence == current.confidence && canonical < current.name) {
                            bestBanner = (canonical, nameplate.confidence)
                        }
                    } else {
                        bestBanner = (canonical, nameplate.confidence)
                    }
                    continue
                }

                guard let cleaned = OCRNameplateParser.cleanNameplate(nameplate.text),
                      !OCRNameplateParser.isSelfName(cleaned, roster: roster) else {
                    continue
                }

                let canonical = canonicalDisplayName(for: cleaned, roster: roster)
                let folded = foldName(canonical)
                guard !folded.isEmpty else { continue }

                if seenVisibleFolded.insert(folded).inserted {
                    visibleNames.append(canonical)
                }

                if nameplate.hasActiveSpeakerHighlight {
                    let score = nameplate.highlightScore.isFinite ? nameplate.highlightScore : 0
                    if let current = bestHighlight {
                        if score > current.score
                            || (abs(score - current.score) <= 1e-9 && nameplate.confidence > current.confidence)
                            || (abs(score - current.score) <= 1e-9 && nameplate.confidence == current.confidence && canonical < current.name) {
                            bestHighlight = (canonical, score, nameplate.confidence)
                        }
                    } else {
                        bestHighlight = (canonical, score, nameplate.confidence)
                    }
                }
            }

            let activeSpeakerName: String?
            let activeConfidence: Double
            if let banner = bestBanner {
                activeSpeakerName = banner.name
                activeConfidence = talkingBannerConfidence
            } else if let highlight = bestHighlight {
                activeSpeakerName = highlight.name
                activeConfidence = min(1.0, max(minimumHighlightConfidence, highlight.score))
            } else {
                activeSpeakerName = nil
                activeConfidence = 0.0
            }

            guard !visibleNames.isEmpty || activeSpeakerName != nil else { continue }

            observations.append(SpeakerVisualObservation(
                meetingOffsetSeconds: frame.meetingOffsetSeconds,
                visibleNames: visibleNames,
                activeSpeakerName: activeSpeakerName,
                activeConfidence: activeConfidence,
                platform: frame.platform?.rawValue,
                isSoloStageView: visibleNames.count == 1,
                epochID: frame.epochID
            ))
        }

        return observations
    }

    /// Extracts high-confidence OCR-discovered remote participants:
    /// either matched against Contacts/Rolodex OR observed cleanly across >= 3 frames.
    /// Excludes self and participants already present from the meeting's calendar/attached roster.
    static func extractDiscoveredParticipants(
        from frames: [CapturedSpeakerFrame],
        roster: [SpeakerRosterCandidate]
    ) -> [SpeakerRosterCandidate] {
        guard !frames.isEmpty else { return [] }

        struct ObservedStats {
            var displayName: String
            var matchedCandidate: SpeakerRosterCandidate?
            var frameCount: Int = 0
        }

        var statsByFolded: [String: ObservedStats] = [:]

        for frame in frames {
            var seenInFrame: Set<String> = []
            for nameplate in frame.nameplates {
                guard !OCRNameplateParser.isSelfTagged(nameplate.text) else { continue }
                let candidateText = OCRNameplateParser.extractTalkingBannerName(from: nameplate.text)
                    ?? OCRNameplateParser.cleanNameplate(nameplate.text)
                guard let cleaned = candidateText,
                      !OCRNameplateParser.isSelfName(cleaned, roster: roster) else {
                    continue
                }

                let matched = OCRNameplateParser.canonicalize(cleaned, against: roster)
                let canonical = matched?.displayName ?? cleaned
                let folded = foldName(canonical)
                guard !folded.isEmpty, seenInFrame.insert(folded).inserted else { continue }

                var stats = statsByFolded[folded] ?? ObservedStats(
                    displayName: canonical,
                    matchedCandidate: matched,
                    frameCount: 0
                )
                stats.frameCount += 1
                if stats.matchedCandidate == nil, let matched {
                    stats.matchedCandidate = matched
                    stats.displayName = matched.displayName
                }
                statsByFolded[folded] = stats
            }
        }

        var discovered: [SpeakerRosterCandidate] = []
        for stats in statsByFolded.values {
            if let matched = stats.matchedCandidate {
                if matched.isSelf || matched.source == .calendar {
                    continue
                }
                if matched.source == .contacts || matched.source == .rolodex {
                    discovered.append(SpeakerRosterCandidate(
                        displayName: matched.displayName,
                        email: matched.email,
                        personID: matched.personID,
                        source: .ocrDiscovered,
                        isSelf: false
                    ))
                    continue
                }
            }

            if stats.frameCount >= minimumStandaloneDiscoveredFrameCount,
               !OCRNameplateParser.isSelfName(stats.displayName, roster: roster) {
                discovered.append(SpeakerRosterCandidate(
                    displayName: stats.displayName,
                    email: nil,
                    personID: nil,
                    source: .ocrDiscovered,
                    isSelf: false
                ))
            }
        }

        return discovered.sorted { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.displayName < rhs.displayName
        }
    }

    static func resolve(
        segments: [TimedSpeakerSegment],
        frames: [CapturedSpeakerFrame],
        rosterEntries: [ContactRosterEntry],
        existingAttributions: [MeetingSpeakerAttribution] = []
    ) -> MeetingSpeakerAttributionResult {
        let intervals = segments.map {
            SpeakerDiarizationInterval(
                speakerId: $0.speakerId,
                startTimeSeconds: Double($0.startTimeSeconds),
                endTimeSeconds: Double($0.endTimeSeconds),
                qualityScore: $0.qualityScore
            )
        }
        return resolve(
            segments: intervals,
            frames: frames,
            rosterEntries: rosterEntries,
            existingAttributions: existingAttributions
        )
    }

    static func resolve(
        segments: [SpeakerDiarizationInterval],
        frames: [CapturedSpeakerFrame],
        rosterEntries: [ContactRosterEntry],
        existingAttributions: [MeetingSpeakerAttribution] = []
    ) -> MeetingSpeakerAttributionResult {
        let baseRoster = rosterCandidates(from: rosterEntries)
        let discoveredParticipants = extractDiscoveredParticipants(from: frames, roster: baseRoster)

        guard !segments.isEmpty else {
            return MeetingSpeakerAttributionResult(
                speakerLabelOverrides: [:],
                attributions: [],
                discoveredParticipants: discoveredParticipants
            )
        }

        let observations = visualObservations(from: frames, roster: baseRoster)
        let combinedRoster = baseRoster + discoveredParticipants
        let resolvedMap = SpeakerNameResolver.resolveSpeakers(
            segments: segments,
            observations: observations,
            roster: combinedRoster,
            existingAttributions: existingAttributions
        )

        guard !resolvedMap.isEmpty else {
            return MeetingSpeakerAttributionResult(
                speakerLabelOverrides: [:],
                attributions: [],
                discoveredParticipants: discoveredParticipants
            )
        }

        var overrides: [String: String] = [:]
        overrides.reserveCapacity(resolvedMap.count)
        for (speakerKey, attribution) in resolvedMap {
            let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(attribution.displayName)
            if !sanitized.isEmpty {
                overrides[speakerKey] = sanitized
            }
        }

        let attributions = resolvedMap.values.sorted { $0.speakerKey < $1.speakerKey }
        return MeetingSpeakerAttributionResult(
            speakerLabelOverrides: overrides,
            attributions: attributions,
            discoveredParticipants: discoveredParticipants
        )
    }

    // MARK: - Helpers

    private static func mapRosterSource(_ rawSource: String) -> SpeakerRosterSource {
        switch rawSource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "calendar", "manual":
            return .calendar
        case "contacts":
            return .contacts
        case "ocr", "ocrdiscovered", "ocr_discovered":
            return .ocrDiscovered
        default:
            return .rolodex
        }
    }

    private static func canonicalDisplayName(
        for cleanedName: String,
        roster: [SpeakerRosterCandidate]
    ) -> String {
        if let matched = OCRNameplateParser.canonicalize(cleanedName, against: roster) {
            return matched.displayName
        }
        return cleanedName
    }

    private static func foldName(_ name: String) -> String {
        name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}
