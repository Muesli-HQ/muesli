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
        roster: [SpeakerRosterCandidate],
        canonicalNameMap: [String: String] = [:],
        rosterIndex: OCRNameplateParser.RosterIndex? = nil
    ) -> [SpeakerVisualObservation] {
        guard !frames.isEmpty else { return [] }
        let resolvedIndex = rosterIndex ?? OCRNameplateParser.buildRosterIndex(from: roster)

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
                    guard !OCRNameplateParser.isSelfName(rawBannerName, using: resolvedIndex) else { continue }
                    let rawCanonical = canonicalDisplayName(for: rawBannerName, using: resolvedIndex)
                    let canonical = canonicalNameMap[foldName(rawCanonical)] ?? rawCanonical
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
                      !OCRNameplateParser.isSelfName(cleaned, using: resolvedIndex) else {
                    continue
                }

                let rawCanonical = canonicalDisplayName(for: cleaned, using: resolvedIndex)
                let canonical = canonicalNameMap[foldName(rawCanonical)] ?? rawCanonical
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

    /// Extracts deduplicated high-confidence OCR-discovered remote participants and returns a
    /// folded-name canonicalization map so active-speaker votes pool across OCR jitter variants.
    static func extractDiscoveredParticipants(
        from frames: [CapturedSpeakerFrame],
        roster: [SpeakerRosterCandidate]
    ) -> [SpeakerRosterCandidate] {
        extractDiscoveredAndCanonicalMap(from: frames, roster: roster).discovered
    }

    private static func extractDiscoveredAndCanonicalMap(
        from frames: [CapturedSpeakerFrame],
        roster: [SpeakerRosterCandidate],
        rosterIndex: OCRNameplateParser.RosterIndex? = nil
    ) -> (discovered: [SpeakerRosterCandidate], canonicalNameMap: [String: String]) {
        guard !frames.isEmpty else { return ([], [:]) }
        let resolvedIndex = rosterIndex ?? OCRNameplateParser.buildRosterIndex(from: roster)

        struct ObservedStats {
            var displayName: String
            var matchedCandidate: SpeakerRosterCandidate?
            var frameCount: Int = 0
            var everUntruncated: Bool = false
        }

        var statsByFolded: [String: ObservedStats] = [:]

        for frame in frames {
            var seenInFrame: Set<String> = []
            for nameplate in frame.nameplates {
                guard !OCRNameplateParser.isSelfTagged(nameplate.text) else { continue }
                let candidateText = OCRNameplateParser.extractTalkingBannerName(from: nameplate.text)
                    ?? OCRNameplateParser.cleanNameplate(nameplate.text)
                guard let cleaned = candidateText,
                      !OCRNameplateParser.isSelfName(cleaned, using: resolvedIndex) else {
                    continue
                }

                let matched = OCRNameplateParser.canonicalize(cleaned, using: resolvedIndex)
                let canonical = matched?.displayName ?? cleaned
                let folded = foldName(canonical)
                guard !folded.isEmpty, seenInFrame.insert(folded).inserted else { continue }

                let wasTruncated = matched == nil && OCRNameplateParser.hasTruncationEllipsis(nameplate.text)
                var stats = statsByFolded[folded] ?? ObservedStats(
                    displayName: canonical,
                    matchedCandidate: matched,
                    frameCount: 0,
                    everUntruncated: !wasTruncated
                )
                stats.frameCount += 1
                if !wasTruncated {
                    stats.everUntruncated = true
                }
                if stats.matchedCandidate == nil, let matched {
                    stats.matchedCandidate = matched
                    stats.displayName = matched.displayName
                    stats.everUntruncated = true
                }
                statsByFolded[folded] = stats
            }
        }

        let variants = statsByFolded.values.map { stats in
            OCRNameplateParser.ObservedNameVariant(
                displayName: stats.displayName,
                frameCount: stats.frameCount,
                wasTruncated: !stats.everUntruncated,
                matchedCandidate: stats.matchedCandidate
            )
        }

        let clusters = OCRNameplateParser.deduplicateObservedVariants(variants)

        var canonicalNameMap: [String: String] = [:]
        var discovered: [SpeakerRosterCandidate] = []
        var seenDiscoveredCompact: Set<String> = []

        for cluster in clusters {
            for memberFolded in cluster.memberFoldedNames {
                canonicalNameMap[memberFolded] = cluster.canonicalDisplayName
            }

            if let matched = cluster.matchedCandidate {
                if matched.isSelf || matched.source == .calendar {
                    continue
                }
                if matched.source == .contacts || matched.source == .rolodex {
                    let compact = OCRNameplateParser.compactKey(matched.displayName)
                    if seenDiscoveredCompact.insert(compact).inserted {
                        discovered.append(SpeakerRosterCandidate(
                            displayName: matched.displayName,
                            email: matched.email,
                            personID: Self.verifiedPersonID(for: matched),
                            source: .ocrDiscovered,
                            isSelf: false
                        ))
                    }
                    continue
                }
            }

            if cluster.totalFrameCount >= minimumStandaloneDiscoveredFrameCount,
               !OCRNameplateParser.isSelfName(cluster.canonicalDisplayName, using: resolvedIndex) {
                let compact = OCRNameplateParser.compactKey(cluster.canonicalDisplayName)
                if seenDiscoveredCompact.insert(compact).inserted {
                    discovered.append(SpeakerRosterCandidate(
                        displayName: cluster.canonicalDisplayName,
                        email: nil,
                        personID: nil,
                        source: .ocrDiscovered,
                        isSelf: false
                    ))
                }
            }
        }

        let sortedDiscovered = discovered.sorted { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.displayName < rhs.displayName
        }

        return (sortedDiscovered, canonicalNameMap)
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
        let baseRosterIndex = OCRNameplateParser.buildRosterIndex(from: baseRoster)
        let (discoveredParticipants, canonicalNameMap) = extractDiscoveredAndCanonicalMap(
            from: frames,
            roster: baseRoster,
            rosterIndex: baseRosterIndex
        )

        guard !segments.isEmpty else {
            return MeetingSpeakerAttributionResult(
                speakerLabelOverrides: [:],
                attributions: [],
                discoveredParticipants: discoveredParticipants
            )
        }

        let observations = visualObservations(
            from: frames,
            roster: baseRoster,
            canonicalNameMap: canonicalNameMap,
            rosterIndex: baseRosterIndex
        )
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

    // MARK: - LLM Summarizer OCR Context & Speaker Label Application

    struct LLMSpeakerApplicationResult: Equatable, Sendable {
        let updatedTranscript: String
        let appliedOverrides: [String: String]
        let attributions: [MeetingSpeakerAttribution]
        let discoveredParticipants: [SpeakerRosterCandidate]
    }

    static let persistedCallScreenOCRHeader = "Call window OCR timeline:"
    static let maxCallScreenOCRLinesPerFrame = 12

    private static let metricCountTokenPattern = try! NSRegularExpression(
        pattern: #"(?:^|\s)\d+(?:\.\d+)?[kmb](?:\s|$)"#,
        options: .caseInsensitive
    )

    /// Formats captured call-window OCR frames into a compact, diff-compressed, timestamped
    /// timeline suitable for the meeting summarizer LLM (no brittle chrome blocklists).
    /// When `meetingStart` is supplied, timestamps use the exact same local wall-clock
    /// `[HH:mm:ss]` format as `TranscriptFormatter.merge`; otherwise falls back to elapsed `[HH:mm:ss]`.
    static func formatCallScreenOCR(
        from frames: [CapturedSpeakerFrame],
        meetingStart: Date? = nil,
        maxCharacters: Int = MeetingSummaryClient.callScreenOCRMaxCharacters
    ) -> String {
        guard !frames.isEmpty, maxCharacters > 0 else { return "" }

        let ordered = frames
            .filter { $0.meetingOffsetSeconds.isFinite && !$0.nameplates.isEmpty }
            .sorted { $0.meetingOffsetSeconds < $1.meetingOffsetSeconds }
        guard !ordered.isEmpty else { return "" }

        let wallClockFormatter: DateFormatter? = meetingStart.map { _ in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "HH:mm:ss"
            return formatter
        }

        var previousEmittedFoldedLines: Set<String> = []
        var previousVisibleFoldedLines: Set<String> = []
        var lastHighlightedKey: String = ""
        var lastHighlightEmitOffset: TimeInterval = -.infinity
        var outputLines: [String] = []
        var totalChars = 0

        for frame in ordered {
            var frameUniqueLines: [(text: String, highlighted: Bool)] = []
            var seenInFrame: Set<String> = []
            var highlightedTexts: [String] = []

            for nameplate in frame.nameplates {
                let normalized = nameplate.text
                    .split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")
                guard !normalized.isEmpty else { continue }
                let key = normalized.lowercased()
                if seenInFrame.insert(key).inserted {
                    frameUniqueLines.append((normalized, nameplate.hasActiveSpeakerHighlight))
                }
                if nameplate.hasActiveSpeakerHighlight && !highlightedTexts.contains(where: { $0.caseInsensitiveCompare(normalized) == .orderedSame }) {
                    highlightedTexts.append(normalized)
                }
            }

            guard !frameUniqueLines.isEmpty else { continue }

            let isFirstEmitted = outputLines.isEmpty
            let currentFolded = Set(frameUniqueLines.map { $0.text.lowercased() })
            let newlyVisible = frameUniqueLines.filter { !previousEmittedFoldedLines.contains($0.text.lowercased()) }
            // Also detect significant reductions (e.g. gallery view switching to solo speaker view
            // or dropping >=50% of visible tiles even when all remaining tiles were in the first 12)
            // without churning on single-line OCR flicker in a large static gallery.
            let significantReduction = !previousVisibleFoldedLines.isEmpty
                && currentFolded != previousVisibleFoldedLines
                && currentFolded.count * 2 <= previousVisibleFoldedLines.count

            let highlightKey = highlightedTexts.map { $0.lowercased() }.sorted().joined(separator: "|")
            let highlightChanged = !highlightKey.isEmpty && highlightKey != lastHighlightedKey
            let highlightHeartbeat = !highlightKey.isEmpty
                && (frame.meetingOffsetSeconds - lastHighlightEmitOffset) >= 20.0

            let shouldEmitLines = isFirstEmitted || !newlyVisible.isEmpty || significantReduction
            let shouldEmit = shouldEmitLines || highlightChanged || highlightHeartbeat
            guard shouldEmit else { continue }

            let timestamp = formatFrameTimestamp(
                offsetSeconds: frame.meetingOffsetSeconds,
                meetingStart: meetingStart,
                wallClockFormatter: wallClockFormatter
            )
            let line: String
            var emittedFoldedInFrame: Set<String> = []
            if shouldEmitLines {
                let sourceItems = (isFirstEmitted || newlyVisible.isEmpty) ? frameUniqueLines : newlyVisible
                let cappedItems = capFrameItems(sourceItems, limit: maxCallScreenOCRLinesPerFrame)
                emittedFoldedInFrame = Set(cappedItems.map { $0.text.lowercased() })
                let items = cappedItems.map { item in
                    item.highlighted ? "\(item.text) [highlighted]" : item.text
                }
                var body = items.joined(separator: " | ")
                if !highlightedTexts.isEmpty && !isFirstEmitted {
                    let alreadyTagged = cappedItems.contains(where: \.highlighted)
                    if !alreadyTagged {
                        body += " | [highlighted: \(highlightedTexts.joined(separator: ", "))]"
                    }
                }
                line = "[\(timestamp)] \(body)"
            } else {
                line = "[\(timestamp)] [highlighted: \(highlightedTexts.joined(separator: ", "))]"
            }

            let addedChars = line.count + (outputLines.isEmpty ? 0 : 1)
            if totalChars + addedChars > maxCharacters {
                break
            }
            outputLines.append(line)
            totalChars += addedChars

            if shouldEmitLines {
                // Track strictly lines that were actually emitted (not capped-out overflow)
                // while retaining previously emitted lines that remain visible in this frame.
                previousEmittedFoldedLines = previousEmittedFoldedLines
                    .intersection(currentFolded)
                    .union(emittedFoldedInFrame)
                previousVisibleFoldedLines = currentFolded
            }
            if !highlightKey.isEmpty {
                lastHighlightedKey = highlightKey
                lastHighlightEmitOffset = frame.meetingOffsetSeconds
            }
        }

        return outputLines.joined(separator: "\n")
    }

    private static func capFrameItems(
        _ items: [(text: String, highlighted: Bool)],
        limit: Int
    ) -> [(text: String, highlighted: Bool)] {
        guard items.count > limit else { return items }
        var selectedIndices: Set<Int> = []
        selectedIndices.reserveCapacity(limit)
        for (idx, item) in items.enumerated() where item.highlighted {
            if selectedIndices.count >= limit { break }
            selectedIndices.insert(idx)
        }
        for idx in items.indices where !selectedIndices.contains(idx) {
            if selectedIndices.count >= limit { break }
            selectedIndices.insert(idx)
        }
        return selectedIndices.sorted().map { items[$0] }
    }

    /// Combines existing `ScreenContextCapture` visual context with the compact call-window OCR
    /// timeline so regenerating summaries later still retains call-screen OCR context.
    static func combinedVisualContext(
        screenContext: String?,
        callScreenOCR: String?
    ) -> String? {
        let trimmedScreen = screenContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedOCR = callScreenOCR?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedScreen.isEmpty && trimmedOCR.isEmpty { return nil }
        if trimmedOCR.isEmpty { return trimmedScreen }
        let ocrSection = "\(persistedCallScreenOCRHeader)\n\(trimmedOCR)"
        if trimmedScreen.isEmpty { return ocrSection }
        return "\(trimmedScreen)\n\n\(ocrSection)"
    }

    /// Extracts a previously persisted call-window OCR section from `meetings.visual_context`
    /// so re-summarization can pass it cleanly as `<call_screen_ocr>`.
    static func splitPersistedVisualContext(_ visualContext: String?) -> (screenContext: String?, callScreenOCR: String?) {
        let trimmed = visualContext?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return (nil, nil) }
        guard let markerRange = trimmed.range(of: persistedCallScreenOCRHeader) else {
            return (trimmed, nil)
        }
        let before = String(trimmed[..<markerRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(trimmed[markerRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (before.isEmpty ? nil : before, after.isEmpty ? nil : after)
    }

    /// Merges persisted visual context across a resumed meeting while keeping general screen
    /// context and call-window OCR timelines separated under a single `persistedCallScreenOCRHeader`,
    /// enforcing ONE combined `maxCharacters` budget across both sections and the header.
    static func mergeVisualContexts(
        prior: String?,
        new: String?,
        maxCharacters: Int = MeetingResumePolicy.combinedVisualContextLimit
    ) -> String? {
        guard maxCharacters > 0 else { return nil }
        let (priorScreen, priorOCR) = splitPersistedVisualContext(prior)
        let (newScreen, newOCR) = splitPersistedVisualContext(new)
        let joinedScreen = joinResumedVisualSection(prior: priorScreen, new: newScreen)
        let joinedOCR = joinResumedVisualSection(prior: priorOCR, new: newOCR)

        switch (joinedScreen, joinedOCR) {
        case (nil, nil):
            return nil
        case let (screen?, nil):
            let trimmed = trimNewestCompleteRows(screen, maxCharacters: maxCharacters)
            return trimmed.isEmpty ? nil : trimmed
        case let (nil, ocr?):
            let headerPrefix = "\(persistedCallScreenOCRHeader)\n"
            let availableForOCR = max(0, maxCharacters - headerPrefix.count)
            let trimmed = trimNewestCompleteRows(ocr, maxCharacters: availableForOCR)
            return combinedVisualContext(screenContext: nil, callScreenOCR: trimmed)
        case let (screen?, ocr?):
            let headerSeparator = "\n\n\(persistedCallScreenOCRHeader)\n"
            let available = max(0, maxCharacters - headerSeparator.count)
            if screen.count + ocr.count <= available {
                return combinedVisualContext(screenContext: screen, callScreenOCR: ocr)
            }

            // Equal water-filling across both sections, then pass any line-rounding slack
            // from the first trimmed section to the other so total length stays <= maxCharacters.
            let half = available / 2
            let initialScreenBudget: Int
            let initialOCRBudget: Int
            if ocr.count <= half {
                initialOCRBudget = ocr.count
                initialScreenBudget = available - initialOCRBudget
            } else if screen.count <= half {
                initialScreenBudget = screen.count
                initialOCRBudget = available - initialScreenBudget
            } else {
                initialOCRBudget = half
                initialScreenBudget = available - initialOCRBudget
            }

            let trimmedScreen = trimNewestCompleteRows(screen, maxCharacters: initialScreenBudget)
            let remainingForOCR = max(0, available - trimmedScreen.count)
            let trimmedOCR = trimNewestCompleteRows(ocr, maxCharacters: max(initialOCRBudget, remainingForOCR))
            return combinedVisualContext(
                screenContext: trimmedScreen.isEmpty ? nil : trimmedScreen,
                callScreenOCR: trimmedOCR.isEmpty ? nil : trimmedOCR
            )
        }
    }

    private static func joinResumedVisualSection(prior: String?, new: String?) -> String? {
        let trimmedPrior = prior?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedNew = new?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedNew.isEmpty { return trimmedPrior.isEmpty ? nil : trimmedPrior }
        if trimmedPrior.isEmpty { return trimmedNew }
        return trimmedPrior + MeetingResumePolicy.resumeSeparator + trimmedNew
    }

    /// Retains the newest complete rows within `maxCharacters`, stripping any leading blank lines
    /// or dangling `— Resumed —` separator when earlier rows are trimmed.
    static func trimNewestCompleteRows(_ text: String, maxCharacters: Int) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, maxCharacters > 0 else { return "" }
        guard normalized.count > maxCharacters else { return normalized }

        let separatorMarker = MeetingResumePolicy.resumeSeparator
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = normalized.components(separatedBy: "\n")
        var keptReversed: [String] = []
        var usedChars = 0

        for line in lines.reversed() {
            let added = line.count + (keptReversed.isEmpty ? 0 : 1)
            if usedChars + added > maxCharacters {
                break
            }
            keptReversed.append(line)
            usedChars += added
        }

        var kept = Array(keptReversed.reversed())
        while let first = kept.first {
            let trimmedFirst = first.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedFirst.isEmpty || trimmedFirst == separatorMarker {
                kept.removeFirst()
            } else {
                break
            }
        }
        while let last = kept.last {
            let trimmedLast = last.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLast.isEmpty || trimmedLast == separatorMarker {
                kept.removeLast()
            } else {
                break
            }
        }

        let joined = kept.joined(separator: "\n")
        if !joined.isEmpty {
            return joined
        }
        // Fallback when even the single newest line exceeds `maxCharacters`.
        let newestContentLine = lines.last { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed != separatorMarker
        } ?? normalized
        return String(newestContentLine.suffix(maxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates and applies high-confidence speaker labels and verified participants returned
    /// by the LLM summarizer onto `rawTranscript`, honoring manual overrides and rejected names.
    static func applyLLMAttribution(
        payload: MeetingSummaryClient.LLMSpeakerAttributionPayload?,
        rawTranscript: String,
        rosterEntries: [ContactRosterEntry],
        existingAttributions: [MeetingSpeakerAttribution] = []
    ) -> LLMSpeakerApplicationResult {
        guard let payload else {
            return LLMSpeakerApplicationResult(
                updatedTranscript: rawTranscript,
                appliedOverrides: [:],
                attributions: [],
                discoveredParticipants: []
            )
        }

        let baseRoster = rosterCandidates(from: rosterEntries)
        let rosterIndex = OCRNameplateParser.buildRosterIndex(from: baseRoster)
        let segments = Self.splitResumedTranscriptSegments(rawTranscript)
        let segmentInfo = Self.analyzeResumedSegmentLabels(segments: segments)
        let ambiguousResumedFoldedLabels = segmentInfo.ambiguousGenericFoldedLabels
        let segmentIndicesByFoldedLabel = segmentInfo.segmentIndicesByFoldedLabel
        // Snapshot original transcript labels once so mappings never match or cascade through mutated labels.
        let originalLabels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: rawTranscript)
        var labelByFolded: [String: String] = [:]
        for label in originalLabels {
            let folded = foldName(label)
            if !folded.isEmpty, labelByFolded[folded] == nil {
                labelByFolded[folded] = label
            }
        }
        var originalFoldedLabels = Set(labelByFolded.keys)
        for label in originalLabels {
            if let cleaned = OCRNameplateParser.cleanNameplate(label) {
                let foldedCleaned = foldName(cleaned)
                if !foldedCleaned.isEmpty {
                    originalFoldedLabels.insert(foldedCleaned)
                }
            }
        }

        var existingByFoldedKey: [String: MeetingSpeakerAttribution] = [:]
        var existingByFoldedDisplay: [String: [MeetingSpeakerAttribution]] = [:]
        var occupiedSpeakerKeys: Set<String> = []
        for attr in existingAttributions {
            let foldedKey = foldName(attr.speakerKey)
            existingByFoldedKey[foldedKey] = attr
            let foldedDisplay = foldName(attr.displayName)
            if !foldedDisplay.isEmpty {
                existingByFoldedDisplay[foldedDisplay, default: []].append(attr)
            }
            occupiedSpeakerKeys.insert(foldedKey)
        }

        func preferredDisplayMatchedPrior(for foldedLabel: String) -> MeetingSpeakerAttribution? {
            guard let candidates = existingByFoldedDisplay[foldedLabel], !candidates.isEmpty else {
                return nil
            }
            if let manualWithRejections = candidates.first(where: { $0.source == .manual && !$0.rejectedNames.isEmpty }) {
                return manualWithRejections
            }
            if let manual = candidates.first(where: { $0.source == .manual }) {
                return manual
            }
            if let withRejections = candidates.first(where: { !$0.rejectedNames.isEmpty }) {
                return withRejections
            }
            return candidates.last
        }

        var appliedOverrides: [String: String] = [:]
        var assignedFoldedTargets: Set<String> = []
        var attributions: [MeetingSpeakerAttribution] = []
        var attributedNamesForParticipants: [String] = []

        for mapping in payload.speakers {
            guard mapping.confidence.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "high" else {
                continue
            }

            let foldedLabel = foldName(mapping.label)
            guard !foldedLabel.isEmpty,
                  foldedLabel != "you",
                  foldedLabel != "me",
                  let actualLabel = labelByFolded[foldedLabel],
                  !ambiguousResumedFoldedLabels.contains(foldedLabel) else {
                continue
            }

            let labelSegments = segmentIndicesByFoldedLabel[foldedLabel] ?? []
            let keyMatchedPrior = existingByFoldedKey[foldedLabel]
            let isPriorFromDifferentSegment: Bool
            if segments.count > 1,
               let keyMatchedPrior,
               foldName(keyMatchedPrior.displayName) != foldName(keyMatchedPrior.speakerKey) {
                let priorDisplaySegments = segmentIndicesByFoldedLabel[foldName(keyMatchedPrior.displayName)] ?? []
                isPriorFromDifferentSegment = !priorDisplaySegments.subtracting(labelSegments).isEmpty
            } else {
                isPriorFromDifferentSegment = false
            }

            let prior: MeetingSpeakerAttribution?
            let disambiguatedSegmentIndex: Int?
            if isPriorFromDifferentSegment {
                let segmentIndex = labelSegments.min() ?? 1
                let scopedBaseKey = "resume-\(segmentIndex):\(actualLabel)"
                let scopedCandidate: MeetingSpeakerAttribution? = {
                    if let scopedPrior = existingByFoldedKey[foldName(scopedBaseKey)] {
                        let scopedDisplaySegments = segmentIndicesByFoldedLabel[foldName(scopedPrior.displayName)] ?? []
                        let scopedBelongsToDifferentSegment = foldName(scopedPrior.displayName) != foldedLabel
                            && !scopedDisplaySegments.subtracting(labelSegments).isEmpty
                        if !scopedBelongsToDifferentSegment {
                            return scopedPrior
                        }
                    }
                    // Also check display-matched attributions (e.g. a rejected `segment-<ts>:Speaker 1`
                    // row reverted to `displayName = "Speaker 1"` with `.manual` + `rejectedNames`)
                    // before allocating a fresh key.
                    return preferredDisplayMatchedPrior(for: foldedLabel)
                }()
                if let scopedCandidate {
                    prior = scopedCandidate
                    disambiguatedSegmentIndex = nil
                } else {
                    prior = nil
                    disambiguatedSegmentIndex = segmentIndex
                }
            } else {
                prior = keyMatchedPrior ?? preferredDisplayMatchedPrior(for: foldedLabel)
                disambiguatedSegmentIndex = nil
            }

            if let prior, prior.source == .manual {
                continue
            }

            guard let sanitizedName = validatedLLMPersonName(mapping.name, rosterIndex: rosterIndex) else {
                continue
            }

            let matchedRoster = OCRNameplateParser.canonicalize(sanitizedName, using: rosterIndex)
            if matchedRoster?.isSelf == true { continue }

            let finalName = SpeakerTranscriptRewriter.sanitizeReplacementLabel(
                matchedRoster?.displayName ?? sanitizedName
            )
            guard !finalName.isEmpty else { continue }

            let foldedFinal = foldName(finalName)
            guard !foldedFinal.isEmpty else { continue }

            if let prior,
               prior.rejectedNames.contains(where: { foldName($0) == foldedFinal }) {
                continue
            }

            // Collision safety: do not remap onto another distinct speaker label already in
            // originalLabels, and do not collapse two distinct speakers onto the same target name.
            guard appliedOverrides[actualLabel] == nil else { continue }
            if foldedFinal != foldedLabel && originalFoldedLabels.contains(foldedFinal) {
                continue
            }
            guard assignedFoldedTargets.insert(foldedFinal).inserted else { continue }

            appliedOverrides[actualLabel] = finalName
            attributedNamesForParticipants.append(finalName)

            let resolvedPersonID: String?
            if let matchedRoster {
                if let verifiedID = Self.verifiedPersonID(for: matchedRoster) {
                    resolvedPersonID = verifiedID
                } else if let prior, foldName(prior.displayName) == foldedFinal {
                    resolvedPersonID = prior.personID
                } else {
                    resolvedPersonID = nil
                }
            } else if let prior, foldName(prior.displayName) == foldedFinal {
                resolvedPersonID = prior.personID
            } else {
                resolvedPersonID = nil
            }

            let speakerKey: String
            if let prior {
                speakerKey = prior.speakerKey
            } else if let segmentIndex = disambiguatedSegmentIndex {
                var candidateKey = "resume-\(segmentIndex):\(actualLabel)"
                var suffix = 2
                while occupiedSpeakerKeys.contains(foldName(candidateKey)) {
                    candidateKey = "resume-\(segmentIndex)-\(suffix):\(actualLabel)"
                    suffix += 1
                }
                speakerKey = candidateKey
            } else {
                speakerKey = actualLabel
            }
            occupiedSpeakerKeys.insert(foldName(speakerKey))

            attributions.append(MeetingSpeakerAttribution(
                speakerKey: speakerKey,
                displayName: finalName,
                source: .llmSummarizer,
                confidence: 0.95,
                personID: resolvedPersonID,
                rejectedNames: prior?.rejectedNames ?? []
            ))
        }

        // Single-pass simultaneous rewrite so mappings can never cascade into double-rewrites.
        let updatedTranscript = replaceSpeakerLabelsSimultaneously(
            in: rawTranscript,
            overrides: appliedOverrides
        )

        // Build verified discovered participants strictly from the LLM's clean participant list
        // (+ attributed speaker names), canonicalizing against Calendar/Contacts/Rolodex.
        var seenCompact: Set<String> = []
        var discoveredParticipants: [SpeakerRosterCandidate] = []
        let candidateNames = payload.participants + attributedNamesForParticipants

        for rawName in candidateNames {
            guard let sanitized = validatedLLMPersonName(rawName, rosterIndex: rosterIndex) else {
                continue
            }

            let matched = OCRNameplateParser.canonicalize(sanitized, using: rosterIndex)
            if let matched {
                if matched.isSelf || matched.source == .calendar { continue }
                let compact = OCRNameplateParser.compactKey(matched.displayName)
                guard !compact.isEmpty, seenCompact.insert(compact).inserted else { continue }
                discoveredParticipants.append(SpeakerRosterCandidate(
                    displayName: matched.displayName,
                    email: matched.email,
                    personID: Self.verifiedPersonID(for: matched),
                    source: .ocrDiscovered,
                    isSelf: false
                ))
            } else {
                let compact = OCRNameplateParser.compactKey(sanitized)
                guard !compact.isEmpty, seenCompact.insert(compact).inserted else { continue }
                discoveredParticipants.append(SpeakerRosterCandidate(
                    displayName: sanitized,
                    email: nil,
                    personID: nil,
                    source: .ocrDiscovered,
                    isSelf: false
                ))
            }
        }

        let sortedParticipants = discoveredParticipants.sorted { lhs, rhs in
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.displayName < rhs.displayName
        }

        return LLMSpeakerApplicationResult(
            updatedTranscript: updatedTranscript,
            appliedOverrides: appliedOverrides,
            attributions: attributions.sorted { $0.speakerKey < $1.speakerKey },
            discoveredParticipants: sortedParticipants
        )
    }

    /// Applies LLM speaker attribution for a newly recorded session segment.
    /// When `isResumedSegment` is true, fresh diarizer labels (`Speaker 1`, `Speaker 2`) are
    /// evaluated without inheriting prior-segment manual locks or rejections, and any resulting
    /// `speakerKey` that collides with a prior segment's attribution key is disambiguated with
    /// `segment-<unixStart>:<key>` so earlier-segment attributions remain intact.
    static func applySegmentLLMAttribution(
        payload: MeetingSummaryClient.LLMSpeakerAttributionPayload?,
        rawTranscript: String,
        rosterEntries: [ContactRosterEntry],
        existingAttributions: [MeetingSpeakerAttribution] = [],
        isResumedSegment: Bool,
        segmentStart: Date
    ) -> LLMSpeakerApplicationResult {
        let applied = applyLLMAttribution(
            payload: payload,
            rawTranscript: rawTranscript,
            rosterEntries: rosterEntries,
            existingAttributions: isResumedSegment ? [] : existingAttributions
        )
        guard isResumedSegment, !existingAttributions.isEmpty, !applied.attributions.isEmpty else {
            return applied
        }

        var occupiedKeys = Set(existingAttributions.map { foldName($0.speakerKey) })
        let segmentTag = Int(segmentStart.timeIntervalSince1970)
        let scopedAttributions: [MeetingSpeakerAttribution] = applied.attributions.map { attribution in
            let foldedKey = foldName(attribution.speakerKey)
            guard occupiedKeys.contains(foldedKey) else {
                occupiedKeys.insert(foldedKey)
                return attribution
            }
            var candidateKey = "segment-\(segmentTag):\(attribution.speakerKey)"
            var suffix = 2
            while occupiedKeys.contains(foldName(candidateKey)) {
                candidateKey = "segment-\(segmentTag)-\(suffix):\(attribution.speakerKey)"
                suffix += 1
            }
            occupiedKeys.insert(foldName(candidateKey))
            return MeetingSpeakerAttribution(
                speakerKey: candidateKey,
                displayName: attribution.displayName,
                source: attribution.source,
                confidence: attribution.confidence,
                personID: attribution.personID,
                rejectedNames: attribution.rejectedNames
            )
        }

        return LLMSpeakerApplicationResult(
            updatedTranscript: applied.updatedTranscript,
            appliedOverrides: applied.appliedOverrides,
            attributions: scopedAttributions.sorted { $0.speakerKey < $1.speakerKey },
            discoveredParticipants: applied.discoveredParticipants
        )
    }

    /// Validates an LLM-returned speaker or participant string against prompt injection,
    /// UI chrome, URLs, timestamps, generic speaker labels, and self-identities.
    private static func validatedLLMPersonName(
        _ rawName: String,
        rosterIndex: OCRNameplateParser.RosterIndex
    ) -> String? {
        guard !rawName.contains(where: \.isNewline),
              !rawName.contains("<"),
              !rawName.contains(">"),
              !OCRNameplateParser.isSelfTagged(rawName),
              let cleaned = OCRNameplateParser.cleanNameplate(rawName) else {
            return nil
        }
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(cleaned)
        let folded = foldName(sanitized)
        let sanitizedRange = NSRange(sanitized.startIndex..., in: sanitized)
        guard !sanitized.isEmpty,
              !folded.isEmpty,
              metricCountTokenPattern.firstMatch(in: sanitized, range: sanitizedRange) == nil,
              !SpeakerRenameContext.isGenericSpeakerLabel(sanitized),
              folded != "you",
              folded != "me",
              folded != "others",
              !OCRNameplateParser.isSelfName(sanitized, using: rosterIndex) else {
            return nil
        }
        return sanitized
    }

    /// Applies multiple speaker label rewrites (`[HH:mm:ss]`, `[MM:SS]`, `[M:SS]`, and
    /// untimestamped `<label>:`) in a single simultaneous pass over `transcript` so chained
    /// mappings (e.g. `A -> B`, `B -> C`) never double-rewrite a line.
    static func replaceSpeakerLabelsSimultaneously(
        in transcript: String,
        overrides: [String: String]
    ) -> String {
        SpeakerTranscriptRewriter.replaceSpeakerLabels(in: transcript, overrides: overrides)
    }

    private static func formatFrameTimestamp(
        offsetSeconds: TimeInterval,
        meetingStart: Date?,
        wallClockFormatter: DateFormatter?
    ) -> String {
        if let meetingStart, let wallClockFormatter {
            let timestamp = meetingStart.addingTimeInterval(max(0, offsetSeconds))
            return wallClockFormatter.string(from: timestamp)
        }
        return formatTimestamp(offsetSeconds)
    }

    private static func formatTimestamp(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    // MARK: - Helpers

    /// Carries a roster candidate's `personID` only when the identity is verified by the current
    /// meeting's `.calendar` roster or a non-empty email address. Email-less historical Rolodex
    /// or OCR entries stay isolated per meeting so namesakes never silently merge.
    private static func verifiedPersonID(for candidate: SpeakerRosterCandidate) -> String? {
        guard let rawPersonID = candidate.personID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPersonID.isEmpty else {
            return nil
        }
        if candidate.source == .calendar {
            return rawPersonID
        }
        let hasVerifiedEmail = !(candidate.email?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasVerifiedEmail ? rawPersonID : nil
    }

    private static func splitResumedTranscriptSegments(_ rawTranscript: String) -> [String] {
        let separatorMarker = MeetingResumePolicy.resumeSeparator
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var segments: [String] = []
        var currentLines: [String] = []
        rawTranscript.enumerateLines { line, _ in
            if line.trimmingCharacters(in: .whitespacesAndNewlines) == separatorMarker {
                segments.append(currentLines.joined(separator: "\n"))
                currentLines.removeAll(keepingCapacity: true)
            } else {
                currentLines.append(line)
            }
        }
        if !currentLines.isEmpty || !segments.isEmpty {
            segments.append(currentLines.joined(separator: "\n"))
        }
        return segments
    }

    private struct ResumedSegmentLabelAnalysis {
        let segmentIndicesByFoldedLabel: [String: Set<Int>]
        let ambiguousGenericFoldedLabels: Set<String>
    }

    private static func analyzeResumedSegmentLabels(segments: [String]) -> ResumedSegmentLabelAnalysis {
        var segmentIndicesByFoldedLabel: [String: Set<Int>] = [:]
        var genericFolded: Set<String> = []

        for (index, segment) in segments.enumerated() {
            let labels = SpeakerTranscriptRewriter.extractSpeakerLabels(from: segment)
            for label in labels {
                let folded = foldName(label)
                guard !folded.isEmpty else { continue }
                segmentIndicesByFoldedLabel[folded, default: []].insert(index)
                if SpeakerRenameContext.isGenericSpeakerLabel(label) || folded == "others" {
                    genericFolded.insert(folded)
                }
            }
        }

        let ambiguous: Set<String>
        if segments.count > 1 {
            ambiguous = Set(segmentIndicesByFoldedLabel.compactMap { folded, indices in
                (indices.count > 1 && genericFolded.contains(folded)) ? folded : nil
            })
        } else {
            ambiguous = []
        }

        return ResumedSegmentLabelAnalysis(
            segmentIndicesByFoldedLabel: segmentIndicesByFoldedLabel,
            ambiguousGenericFoldedLabels: ambiguous
        )
    }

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
        using rosterIndex: OCRNameplateParser.RosterIndex
    ) -> String {
        if let matched = OCRNameplateParser.canonicalize(cleanedName, using: rosterIndex) {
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
