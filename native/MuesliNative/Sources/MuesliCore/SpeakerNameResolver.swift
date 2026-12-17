import Foundation

// MARK: - OCR Nameplate Parser

public enum OCRNameplateParser {
    private static let uiChromeExact: Set<String> = [
        "you", "me", "others", "other", "multiple speakers", "unknown speaker",
        "mute", "unmute", "muted", "unmuted", "audio", "video",
        "start video", "stop video", "turn on microphone", "turn off microphone",
        "turn on camera", "turn off camera", "camera", "microphone", "mic",
        "presenting", "you are presenting", "you're presenting", "presentation",
        "recording", "rec", "live", "on air",
        "leave", "leave call", "leave meeting", "end", "end call", "end meeting",
        "chat", "in-call messages", "messages", "participants", "people", "show everyone",
        "share", "share screen", "present", "present now", "stop sharing", "stop presenting",
        "reactions", "react", "raise hand", "lower hand", "hand raised",
        "more", "more options", "more actions", "more controls",
        "host", "co-host", "cohost", "guest", "external", "organizer", "presenter", "moderator", "owner",
        "meeting details", "meeting info", "meeting information", "call details", "info",
        "settings", "preferences", "view", "speaker", "speaker view", "gallery", "gallery view",
        "grid", "full screen", "fullscreen", "exit full screen", "hide self view", "show self view",
        "captions", "closed captions", "cc", "turn on captions", "turn off captions",
        "activities", "host controls", "security", "whiteboard", "apps", "polls",
        "breakout rooms", "notes", "meeting notes", "ai companion", "transcript",
        "pin", "unpin", "spotlight", "remove", "admit", "deny", "waiting room",
        "connecting", "reconnecting", "joining", "talking", "speaking", "now speaking",
        "hd", "sd", "fps", "wifi", "network", "good connection", "poor connection",
        "google meet", "zoom", "zoom workplace", "zoom meeting", "microsoft teams", "teams",
        "slack", "slack huddle", "huddle", "facetime", "webex", "discord",
        "invite", "copy joining info", "copy link", "add people", "dial in", "call me",
    ]

    private static let statusTagTokens: Set<String> = [
        "host", "co-host", "cohost", "me", "you", "guest", "external",
        "presenting", "presenter", "organizer", "muted", "unmuted",
        "speaking", "talking", "recording", "moderator", "admin",
        "phone", "dial-in", "dial in", "in lobby", "waiting", "unverified",
        "verified", "bot", "notetaker", "note taker",
    ]

    private static let selfTagTokens: Set<String> = [
        "me", "you",
    ]

    private static let talkingBannerPrefixes: [String] = [
        "now speaking:",
        "currently speaking:",
        "talking:",
        "speaking:",
    ]

    private static let trailingParenthesizedPattern = try! NSRegularExpression(
        pattern: #"\s*\(([^()]+)\)\s*$"#
    )

    private static let timeOrDatePattern = try! NSRegularExpression(
        pattern: #"^(?:\d{1,2}:\d{2}(?::\d{2})?(?:\s*[ap]m)?|\d{1,4}[-/]\d{1,2}(?:[-/]\d{1,4})?)$"#,
        options: .caseInsensitive
    )

    private static let countPhrasePattern = try! NSRegularExpression(
        pattern: #"^(?:\+?\d+\s*(?:others?|more|participants?|people|guests?|attendees?|new|unread|ms|fps|%|min|mins|sec|secs|hr|hrs)?)$"#,
        options: .caseInsensitive
    )

    private static let meetCodePattern = try! NSRegularExpression(
        pattern: #"^[a-z]{3}-[a-z]{4}-[a-z]{3}$"#,
        options: .caseInsensitive
    )

    private static let genericSpeakerPattern = try! NSRegularExpression(
        pattern: #"^(?:(?:local\s+)?speaker(?:\s+\d+)?|participant\s+\d+|caller\s+\d+|guest\s+\d+|user\s+\d+)$"#,
        options: .caseInsensitive
    )

    /// Returns true when the raw OCR string explicitly tags the local user
    /// (e.g. "You", "(You)", "Alice Chen (You)", "Pranav (Me)", "Pranav (Host, me)").
    public static func isSelfTagged(_ rawText: String) -> Bool {
        let normalized = collapseWhitespace(rawText)
        guard !normalized.isEmpty else { return false }
        let lower = normalized.lowercased()
        if lower == "you" || lower == "me" || lower == "(you)" || lower == "(me)" {
            return true
        }
        let range = NSRange(normalized.startIndex..., in: normalized)
        for match in trailingParenthesizedPattern.matches(in: normalized, range: range) {
            guard match.numberOfRanges > 1,
                  let innerRange = Range(match.range(at: 1), in: normalized) else { continue }
            let parts = normalized[innerRange]
                .split(separator: ",")
                .map { collapseWhitespace(String($0)).lowercased() }
            if parts.contains(where: { selfTagTokens.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Parses Zoom/Meet/Teams active-speaker banners such as `"Talking: Alice Chen"` or `"Speaking: Bob Smith"`.
    public static func extractTalkingBannerName(from rawText: String) -> String? {
        let normalized = collapseWhitespace(rawText)
        let lower = normalized.lowercased()
        for prefix in talkingBannerPrefixes where lower.hasPrefix(prefix) {
            let remainder = String(normalized.dropFirst(prefix.count))
            if isSelfTagged(remainder) { return nil }
            return cleanNameplate(remainder)
        }
        return nil
    }

    /// Cleans status suffixes and filters UI chrome, returning `nil` if the text is not a plausible person name.
    public static func cleanNameplate(_ rawText: String) -> String? {
        var text = collapseWhitespace(rawText)
        guard !text.isEmpty else { return nil }

        // Strip leading non-letter decorative symbols (e.g. mic/speaker glyphs, bullets).
        while let first = text.unicodeScalars.first,
              !CharacterSet.alphanumerics.contains(first) && first != "(" {
            text.unicodeScalars.removeFirst()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }

        // Reject bare parenthesized labels like "(You)" or "(Host)".
        if text.hasPrefix("(") && text.hasSuffix(")") {
            let inner = collapseWhitespace(String(text.dropFirst().dropLast())).lowercased()
            let parts = inner.split(separator: ",").map { collapseWhitespace(String($0)) }
            if parts.isEmpty || parts.allSatisfy({ statusTagTokens.contains($0) }) {
                return nil
            }
        }

        // Iteratively strip trailing parenthesized status tags like "(Host)", "(Guest)", "(Presenting)", "(You)".
        while true {
            let nsRange = NSRange(text.startIndex..., in: text)
            guard let match = trailingParenthesizedPattern.firstMatch(in: text, range: nsRange),
                  match.numberOfRanges > 1,
                  let innerRange = Range(match.range(at: 1), in: text),
                  let fullRange = Range(match.range, in: text) else {
                break
            }
            let innerTokens = text[innerRange]
                .split(separator: ",")
                .map { collapseWhitespace(String($0)).lowercased() }
            guard !innerTokens.isEmpty,
                  innerTokens.allSatisfy({ statusTagTokens.contains($0) }) else {
                break
            }
            text.removeSubrange(fullRange)
            text = collapseWhitespace(text)
        }

        // Strip trailing ellipsis ("…", "..", "...", "....") emitted by truncated call tiles.
        text = stripTrailingEllipsis(text)

        // Strip trailing non-name punctuation like ":", "|", "-", "•", keeping single "." for initials and ")" for org suffixes.
        while let last = text.unicodeScalars.last,
              [":", "|", "-", "–", "—", "•", "·", ",", ";", "/", "\\"].contains(String(last)) {
            text.unicodeScalars.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = stripTrailingEllipsis(text)
        }

        // Strip a stray single trailing period left by OCR misreading an ellipsis on a truncated
        // multi-character word (e.g. "Mayor Jim Myl." -> "Mayor Jim Myl"), while keeping single-letter
        // initials ("Alice C.", "Cr Grahame W.") and honorific suffixes ("Jr.", "Sr.").
        text = stripStrayTruncatedPeriod(text)

        guard isPlausibleName(text) else { return nil }
        return text
    }

    /// Returns `true` when the raw OCR string ends with visual truncation ellipsis markers (`…`, `..`, `...`, etc.).
    public static func hasTruncationEllipsis(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix("…") || trimmed.hasSuffix("..")
    }

    /// Alphanumeric-only, diacritic- and case-folded identity key used for deduplicating
    /// OCR nameplate variants (handles ellipsis dot jitter and spurious whitespace splits).
    public static func compactKey(_ name: String) -> String {
        let folded = foldName(name)
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(folded.unicodeScalars.count)
        for scalar in folded.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Input descriptor for cross-frame OCR nameplate variant deduplication.
    public struct ObservedNameVariant: Equatable, Sendable {
        public let displayName: String
        public let frameCount: Int
        public let wasTruncated: Bool
        public let matchedCandidate: SpeakerRosterCandidate?

        public init(
            displayName: String,
            frameCount: Int,
            wasTruncated: Bool = false,
            matchedCandidate: SpeakerRosterCandidate? = nil
        ) {
            self.displayName = displayName
            self.frameCount = frameCount
            self.wasTruncated = wasTruncated
            self.matchedCandidate = matchedCandidate
        }
    }

    /// Canonicalized cluster produced by `deduplicateObservedVariants(_:)`.
    public struct DeduplicatedNameCluster: Equatable, Sendable {
        public let canonicalDisplayName: String
        public let totalFrameCount: Int
        public let matchedCandidate: SpeakerRosterCandidate?
        public let memberFoldedNames: Set<String>

        public init(
            canonicalDisplayName: String,
            totalFrameCount: Int,
            matchedCandidate: SpeakerRosterCandidate?,
            memberFoldedNames: Set<String>
        ) {
            self.canonicalDisplayName = canonicalDisplayName
            self.totalFrameCount = totalFrameCount
            self.matchedCandidate = matchedCandidate
            self.memberFoldedNames = memberFoldedNames
        }
    }

    /// Clusters cross-frame OCR nameplate variants that refer to the same on-screen tile:
    /// 1. Exact alphanumeric compact match (collapses `"Cr Grahame W."` / `"Cr Grahame W.."` / `"Cr Mar cus Gow"` / `"Cr Marcus Gow"`).
    /// 2. Truncated prefix match (collapses `"Cr Marcus Gow..."` into `"Cr Marcus Gower"`).
    /// 3. OCR character-jitter match on longer tiles (Levenshtein <= 1 for compact len >= 8, <= 2 for len >= 12).
    /// Never merges two variants matched to distinct roster people.
    public static func deduplicateObservedVariants(
        _ variants: [ObservedNameVariant]
    ) -> [DeduplicatedNameCluster] {
        guard !variants.isEmpty else { return [] }

        // Prefer roster-matched, then non-truncated, then higher frame count, then longer display name.
        let ordered = variants.sorted { lhs, rhs in
            let lhsMatched = lhs.matchedCandidate != nil
            let rhsMatched = rhs.matchedCandidate != nil
            if lhsMatched != rhsMatched { return lhsMatched && !rhsMatched }
            if lhs.wasTruncated != rhs.wasTruncated { return !lhs.wasTruncated && rhs.wasTruncated }
            if lhs.frameCount != rhs.frameCount { return lhs.frameCount > rhs.frameCount }
            if lhs.displayName.count != rhs.displayName.count { return lhs.displayName.count > rhs.displayName.count }
            return lhs.displayName < rhs.displayName
        }

        struct MutableCluster {
            var canonicalDisplayName: String
            var compact: String
            var wasTruncated: Bool
            var totalFrameCount: Int
            var bestVariantFrameCount: Int
            var matchedCandidate: SpeakerRosterCandidate?
            var memberFoldedNames: Set<String>
        }

        var clusters: [MutableCluster] = []

        for variant in ordered {
            let folded = foldName(variant.displayName)
            let compact = compactKey(variant.displayName)
            guard !folded.isEmpty, !compact.isEmpty else { continue }

            if let matchIndex = clusters.firstIndex(where: { cluster in
                // Never merge variants already bound to two different known roster people.
                if let a = cluster.matchedCandidate, let b = variant.matchedCandidate,
                   !isSameRosterIdentity(a, b) {
                    return false
                }
                return areLikelySameOCRVariant(
                    compactA: cluster.compact,
                    truncatedA: cluster.wasTruncated,
                    compactB: compact,
                    truncatedB: variant.wasTruncated
                )
            }) {
                clusters[matchIndex].totalFrameCount += variant.frameCount
                clusters[matchIndex].memberFoldedNames.insert(folded)
                // Upgrade canonical label if the newly merged variant is roster-matched or fuller/more frequent
                // while preserving non-truncated preference.
                if clusters[matchIndex].matchedCandidate == nil, let matched = variant.matchedCandidate {
                    clusters[matchIndex].matchedCandidate = matched
                    clusters[matchIndex].canonicalDisplayName = matched.displayName
                    clusters[matchIndex].compact = compactKey(matched.displayName)
                    clusters[matchIndex].wasTruncated = false
                } else if clusters[matchIndex].matchedCandidate == nil,
                          clusters[matchIndex].wasTruncated == variant.wasTruncated,
                          compact == clusters[matchIndex].compact,
                          variant.frameCount > clusters[matchIndex].bestVariantFrameCount {
                    clusters[matchIndex].canonicalDisplayName = variant.displayName
                    clusters[matchIndex].bestVariantFrameCount = variant.frameCount
                }
            } else {
                clusters.append(MutableCluster(
                    canonicalDisplayName: variant.matchedCandidate?.displayName ?? variant.displayName,
                    compact: compactKey(variant.matchedCandidate?.displayName ?? variant.displayName),
                    wasTruncated: variant.matchedCandidate != nil ? false : variant.wasTruncated,
                    totalFrameCount: variant.frameCount,
                    bestVariantFrameCount: variant.frameCount,
                    matchedCandidate: variant.matchedCandidate,
                    memberFoldedNames: [folded]
                ))
            }
        }

        return clusters.map { cluster in
            DeduplicatedNameCluster(
                canonicalDisplayName: cluster.canonicalDisplayName,
                totalFrameCount: cluster.totalFrameCount,
                matchedCandidate: cluster.matchedCandidate,
                memberFoldedNames: cluster.memberFoldedNames
            )
        }
    }

    static func areLikelySameOCRVariant(
        compactA: String,
        truncatedA: Bool,
        compactB: String,
        truncatedB: Bool
    ) -> Bool {
        guard !compactA.isEmpty, !compactB.isEmpty else { return false }
        if compactA == compactB { return true }

        let shorter = compactA.count <= compactB.count ? compactA : compactB
        let longer = compactA.count <= compactB.count ? compactB : compactA
        let shorterWasTruncated = compactA.count <= compactB.count ? truncatedA : truncatedB

        // Truncated tile label matching a fuller label (e.g. "Cr Marcus Gow..." vs "Cr Marcus Gower").
        if shorterWasTruncated, shorter.count >= 6, longer.hasPrefix(shorter) {
            return true
        }

        // Single/double character Vision OCR jitter on longer tile labels (never merges short distinct names like Anna/Anne).
        let minLen = shorter.count
        if minLen >= 12, abs(compactA.count - compactB.count) <= 2 {
            return levenshteinDistance(compactA, compactB, maxDistance: 2) <= 2
        }
        if minLen >= 8, abs(compactA.count - compactB.count) <= 1 {
            return levenshteinDistance(compactA, compactB, maxDistance: 1) <= 1
        }
        return false
    }

    static let preservedTrailingPeriodSuffixes: Set<String> = [
        "jr", "sr", "phd", "md", "esq", "inc", "ltd",
    ]

    private static func stripTrailingEllipsis(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            if text.hasSuffix("…") {
                text.removeLast()
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            if text.hasSuffix("..") {
                while text.hasSuffix(".") {
                    text.removeLast()
                }
                text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            break
        }
        return text
    }

    private static func stripStrayTruncatedPeriod(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        let withoutDot = String(text.dropLast())
        guard let lastToken = withoutDot.split(whereSeparator: \.isWhitespace).last else { return text }
        let tokenString = String(lastToken)
        let lettersOnly = tokenString.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        // Keep single-letter initials ("W.", "C.", "J.") and known suffixes ("Jr.", "Sr.", "PhD.").
        guard lettersOnly >= 2, !preservedTrailingPeriodSuffixes.contains(tokenString.lowercased()) else {
            return text
        }
        text = withoutDot.trimmingCharacters(in: .whitespacesAndNewlines)
        return text
    }

    /// Returns `true` if `candidateName` refers to the local user based on self-tagged text or `roster` entries with `isSelf == true`.
    public static func isSelfName(_ candidateName: String, roster: [SpeakerRosterCandidate]) -> Bool {
        if isSelfTagged(candidateName) { return true }
        guard let cleaned = cleanNameplate(candidateName) else { return false }
        let foldedCandidate = foldName(cleaned)
        guard !foldedCandidate.isEmpty else { return false }

        let selfCandidates = roster.filter(\.isSelf)
        guard !selfCandidates.isEmpty else { return false }

        for entry in selfCandidates {
            if foldName(entry.displayName) == foldedCandidate {
                return true
            }
        }

        // Single-token first-name match against self only if no non-self roster member shares that first name.
        let tokens = foldedCandidate.split(separator: " ")
        if tokens.count == 1, let firstSub = tokens.first, firstSub.count >= 2 {
            let token = String(firstSub)
            let matchesSelfFirst = selfCandidates.contains { firstToken(of: $0.displayName) == token }
            if matchesSelfFirst {
                let matchesNonSelfFirst = roster.contains { !$0.isSelf && firstToken(of: $0.displayName) == token }
                if !matchesNonSelfFirst {
                    return true
                }
            }
        }

        return false
    }

    /// Pre-indexed roster for repeated O(1)/bucketed canonicalization over large contact lists.
    public struct RosterIndex: Sendable {
        struct IndexedEntry: Sendable {
            let candidate: SpeakerRosterCandidate
            let foldedName: String
            let compactLength: Int
            let firstToken: String?
        }

        public let nonSelfCandidates: [SpeakerRosterCandidate]
        let selfFoldedNames: Set<String>
        let selfFirstTokens: Set<String>
        let nonSelfFirstTokens: Set<String>
        let byFoldedName: [String: [SpeakerRosterCandidate]]
        let byFirstAndLastInitial: [String: [SpeakerRosterCandidate]]
        let byFirstToken: [String: [SpeakerRosterCandidate]]
        let fuzzyFullByLength: [Int: [IndexedEntry]]
        let fuzzyFirstByLength: [Int: [(firstToken: String, candidate: SpeakerRosterCandidate)]]
    }

    /// Builds a reusable O(N) roster index once so callers performing many canonicalizations
    /// (for example over thousands of Contacts) avoid repeated deduplication and scanning.
    public static func buildRosterIndex(from roster: [SpeakerRosterCandidate]) -> RosterIndex {
        var selfFoldedNames: Set<String> = []
        var selfFirstTokens: Set<String> = []
        var nonSelfFirstTokens: Set<String> = []

        for entry in roster {
            let folded = foldName(entry.displayName)
            guard !folded.isEmpty else { continue }
            let first = folded.split(separator: " ").first.map(String.init)
            if entry.isSelf {
                selfFoldedNames.insert(folded)
                if let first {
                    selfFirstTokens.insert(first)
                }
            } else if let first {
                nonSelfFirstTokens.insert(first)
            }
        }

        let nonSelfRoster = deduplicatedNonSelfRoster(roster)

        var byFoldedName: [String: [SpeakerRosterCandidate]] = [:]
        var byFirstAndLastInitial: [String: [SpeakerRosterCandidate]] = [:]
        var byFirstToken: [String: [SpeakerRosterCandidate]] = [:]
        var fuzzyFullByLength: [Int: [RosterIndex.IndexedEntry]] = [:]
        var fuzzyFirstByLength: [Int: [(firstToken: String, candidate: SpeakerRosterCandidate)]] = [:]

        byFoldedName.reserveCapacity(nonSelfRoster.count)
        byFirstToken.reserveCapacity(nonSelfRoster.count)

        for entry in nonSelfRoster {
            let folded = foldName(entry.displayName)
            guard !folded.isEmpty else { continue }
            byFoldedName[folded, default: []].append(entry)

            let tokens = folded.split(separator: " ").map(String.init)
            let first = tokens.first
            if let first {
                byFirstToken[first, default: []].append(entry)
                if first.count >= 5 {
                    fuzzyFirstByLength[first.count, default: []].append((first, entry))
                }
            }
            if tokens.count >= 2,
               let first,
               let lastInitial = tokens.last?.first {
                let key = "\(first)\u{0}\(lastInitial)"
                byFirstAndLastInitial[key, default: []].append(entry)
            }

            let compactLength = folded.replacingOccurrences(of: " ", with: "").count
            if compactLength >= 5 {
                let indexed = RosterIndex.IndexedEntry(
                    candidate: entry,
                    foldedName: folded,
                    compactLength: compactLength,
                    firstToken: first
                )
                fuzzyFullByLength[folded.count, default: []].append(indexed)
            }
        }

        return RosterIndex(
            nonSelfCandidates: nonSelfRoster,
            selfFoldedNames: selfFoldedNames,
            selfFirstTokens: selfFirstTokens,
            nonSelfFirstTokens: nonSelfFirstTokens,
            byFoldedName: byFoldedName,
            byFirstAndLastInitial: byFirstAndLastInitial,
            byFirstToken: byFirstToken,
            fuzzyFullByLength: fuzzyFullByLength,
            fuzzyFirstByLength: fuzzyFirstByLength
        )
    }

    public static func isSelfName(_ candidateName: String, using index: RosterIndex) -> Bool {
        if isSelfTagged(candidateName) { return true }
        guard let cleaned = cleanNameplate(candidateName) else { return false }
        let foldedCandidate = foldName(cleaned)
        guard !foldedCandidate.isEmpty else { return false }
        guard !index.selfFoldedNames.isEmpty else { return false }

        if index.selfFoldedNames.contains(foldedCandidate) {
            return true
        }

        // Single-token first-name match against self only if no non-self roster member shares that first name.
        let tokens = foldedCandidate.split(separator: " ")
        if tokens.count == 1, let firstSub = tokens.first, firstSub.count >= 2 {
            let token = String(firstSub)
            if index.selfFirstTokens.contains(token) && !index.nonSelfFirstTokens.contains(token) {
                return true
            }
        }

        return false
    }

    /// Canonicalizes an OCR nameplate string against a pre-built `RosterIndex`.
    /// Excludes `isSelf` candidates. Returns `nil` if the name matches self, is invalid chrome, or matches no roster candidate unambiguously.
    public static func canonicalize(
        _ rawName: String,
        using index: RosterIndex
    ) -> SpeakerRosterCandidate? {
        guard !isSelfTagged(rawName) else { return nil }
        let candidateText = extractTalkingBannerName(from: rawName) ?? cleanNameplate(rawName)
        guard let cleaned = candidateText else { return nil }
        guard !isSelfName(cleaned, using: index) else { return nil }
        guard !index.nonSelfCandidates.isEmpty else { return nil }

        let folded = foldName(cleaned)
        guard !folded.isEmpty else { return nil }

        // 1. Exact case/diacritic-insensitive full-name match (fail closed on distinct people sharing a name).
        if let exactMatches = index.byFoldedName[folded], !exactMatches.isEmpty {
            return distinctPeopleCount(exactMatches, limit: 2) == 1 ? exactMatches.first : nil
        }

        let tokens = folded.split(separator: " ").map(String.init)

        // 2. First name + last initial (e.g. "Alice C." or "Alice C") -> unique match in roster.
        if tokens.count == 2 {
            let first = tokens[0]
            let secondRaw = tokens[1].trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if first.count >= 2, secondRaw.count == 1, let initialChar = secondRaw.first {
                let key = "\(first)\u{0}\(initialChar)"
                if let matches = index.byFirstAndLastInitial[key], !matches.isEmpty {
                    return distinctPeopleCount(matches, limit: 2) == 1 ? matches.first : nil
                }
            }
        }

        // 3. Unique first-name match for single-token OCR nameplate (e.g. "Alice" -> "Alice Chen").
        if tokens.count == 1, let first = tokens.first, first.count >= 2 {
            if let matches = index.byFirstToken[first] {
                let distinctCount = distinctPeopleCount(matches, limit: 2)
                if distinctCount == 1 {
                    return matches.first
                }
                if distinctCount > 1 {
                    return nil
                }
            }
        }

        // 4. Edit-distance <= 1 OCR typo match for names >= 5 characters (fail closed on ties).
        let compactCandidate = folded.replacingOccurrences(of: " ", with: "")
        if compactCandidate.count >= 5 {
            var fuzzyFullMatches: [SpeakerRosterCandidate] = []
            for targetLength in (folded.count - 1)...(folded.count + 1) {
                guard let bucket = index.fuzzyFullByLength[targetLength] else { continue }
                for entry in bucket {
                    if levenshteinDistance(folded, entry.foldedName, maxDistance: 1) <= 1 {
                        fuzzyFullMatches.append(entry.candidate)
                    }
                }
            }
            if distinctPeopleCount(fuzzyFullMatches, limit: 2) == 1 {
                return fuzzyFullMatches.first
            }

            // Single-token fuzzy first-name match (length >= 5) if unambiguous.
            if tokens.count == 1, let token = tokens.first, token.count >= 5 {
                var fuzzyFirstMatches: [SpeakerRosterCandidate] = []
                for targetLength in (token.count - 1)...(token.count + 1) {
                    guard let bucket = index.fuzzyFirstByLength[targetLength] else { continue }
                    for entry in bucket {
                        if levenshteinDistance(token, entry.firstToken, maxDistance: 1) <= 1 {
                            fuzzyFirstMatches.append(entry.candidate)
                        }
                    }
                }
                if distinctPeopleCount(fuzzyFirstMatches, limit: 2) == 1 {
                    return fuzzyFirstMatches.first
                }
            }
        }

        return nil
    }

    /// Canonicalizes an OCR nameplate string against a participant/contact roster.
    /// Excludes `isSelf` candidates. Returns `nil` if the name matches self, is invalid chrome, or matches no roster candidate unambiguously.
    public static func canonicalize(
        _ rawName: String,
        against roster: [SpeakerRosterCandidate]
    ) -> SpeakerRosterCandidate? {
        canonicalize(rawName, using: buildRosterIndex(from: roster))
    }

    // MARK: - Helpers

    private static func isPlausibleName(_ text: String) -> Bool {
        guard text.count >= 2, text.count <= 60 else { return false }
        let lower = text.lowercased()
        if uiChromeExact.contains(lower) { return false }

        // Reject URLs, paths, emails, key=value UI fragments.
        if lower.contains("://") || lower.contains("www.") || text.contains("@") || text.contains("/") || text.contains("=") || text.contains("|") {
            return false
        }

        // Must contain at least 2 Unicode letters.
        let letterCount = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        guard letterCount >= 2 else { return false }

        // Word count guard (person names / "Name (Org)" are 1...6 tokens).
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.count <= 6 else { return false }

        let fullRange = NSRange(text.startIndex..., in: text)
        if timeOrDatePattern.firstMatch(in: text, range: fullRange) != nil { return false }
        if countPhrasePattern.firstMatch(in: text, range: fullRange) != nil { return false }
        if meetCodePattern.firstMatch(in: text, range: fullRange) != nil { return false }
        if genericSpeakerPattern.firstMatch(in: text, range: fullRange) != nil { return false }

        // Reject pure digits/punctuation or mostly digits (e.g. "2026 Q4", "1080p", "+1 555-0100").
        let digitCount = text.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
        if digitCount > 0 && digitCount >= letterCount { return false }

        // Reject sentences ending in sentence punctuation (? or !).
        if text.hasSuffix("?") || text.hasSuffix("!") { return false }

        return true
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func foldName(_ name: String) -> String {
        collapseWhitespace(name)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func firstToken(of name: String) -> String? {
        foldName(name).split(separator: " ").first.map(String.init)
    }

    static func sourcePriority(_ source: SpeakerRosterSource) -> Int {
        switch source {
        case .calendar: return 4
        case .rolodex: return 3
        case .contacts: return 2
        case .ocrDiscovered: return 1
        }
    }

    static func normalizedEmail(_ email: String?) -> String? {
        guard let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func normalizedPersonID(_ personID: String?) -> String? {
        guard let trimmed = personID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func isSameRosterIdentity(
        _ lhs: SpeakerRosterCandidate,
        _ rhs: SpeakerRosterCandidate
    ) -> Bool {
        let lhsID = normalizedPersonID(lhs.personID)
        let rhsID = normalizedPersonID(rhs.personID)
        let lhsEmail = normalizedEmail(lhs.email)
        let rhsEmail = normalizedEmail(rhs.email)

        if let lhsID, let rhsID {
            return lhsID == rhsID
        }
        if let lhsEmail, let rhsEmail {
            return lhsEmail == rhsEmail
        }
        let lhsName = foldName(lhs.displayName)
        let rhsName = foldName(rhs.displayName)
        return !lhsName.isEmpty && lhsName == rhsName
    }

    private static func deduplicatedNonSelfRoster(_ roster: [SpeakerRosterCandidate]) -> [SpeakerRosterCandidate] {
        struct NormalizedRosterEntry {
            let candidate: SpeakerRosterCandidate
            let foldedName: String
            let personID: String?
            let email: String?
            let priority: Int
        }

        let normalized: [NormalizedRosterEntry] = roster.compactMap { entry in
            guard !entry.isSelf else { return nil }
            let folded = foldName(entry.displayName)
            guard !folded.isEmpty else { return nil }
            return NormalizedRosterEntry(
                candidate: entry,
                foldedName: folded,
                personID: normalizedPersonID(entry.personID),
                email: normalizedEmail(entry.email),
                priority: sourcePriority(entry.source)
            )
        }

        let sorted = normalized.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            let lhsHasID = lhs.personID != nil
            let rhsHasID = rhs.personID != nil
            if lhsHasID != rhsHasID { return lhsHasID }
            let lhsHasEmail = lhs.email != nil
            let rhsHasEmail = rhs.email != nil
            if lhsHasEmail != rhsHasEmail { return lhsHasEmail }
            return lhs.candidate.displayName.localizedCaseInsensitiveCompare(rhs.candidate.displayName) == .orderedAscending
        }

        var seenByPersonID: [String: Int] = [:]
        var seenByEmail: [String: Int] = [:]
        var seenIDlessByEmail: [String: Int] = [:]
        var seenByFoldedName: [String: Int] = [:]
        seenByPersonID.reserveCapacity(sorted.count)
        seenByEmail.reserveCapacity(sorted.count)
        seenByFoldedName.reserveCapacity(sorted.count)

        var result: [SpeakerRosterCandidate] = []
        result.reserveCapacity(sorted.count)

        for entry in sorted {
            let isDuplicate: Bool
            if let entryID = entry.personID, let entryEmail = entry.email {
                // Distinct non-empty personIDs never collapse onto each other even if emails match;
                // only match an existing entry with the same personID or an ID-less entry with the same email.
                isDuplicate = seenByPersonID[entryID] != nil || seenIDlessByEmail[entryEmail] != nil
            } else if let entryID = entry.personID {
                isDuplicate = seenByPersonID[entryID] != nil
            } else if let entryEmail = entry.email {
                isDuplicate = seenByEmail[entryEmail] != nil
            } else {
                // Only collapse an unlinked/email-less duplicate into an existing same-name entry.
                isDuplicate = seenByFoldedName[entry.foldedName] != nil
            }

            if !isDuplicate {
                let index = result.count
                result.append(entry.candidate)
                if let entryID = entry.personID {
                    seenByPersonID[entryID] = index
                }
                if let entryEmail = entry.email {
                    seenByEmail[entryEmail] = index
                    if entry.personID == nil {
                        seenIDlessByEmail[entryEmail] = index
                    }
                }
                seenByFoldedName[entry.foldedName] = index
            }
        }
        return result
    }

    private static func distinctPeopleCount(_ candidates: [SpeakerRosterCandidate], limit: Int = Int.max) -> Int {
        var clusters: [[SpeakerRosterCandidate]] = []
        for candidate in candidates {
            if let index = clusters.firstIndex(where: { cluster in
                cluster.allSatisfy { isSameRosterIdentity($0, candidate) }
            }) {
                clusters[index].append(candidate)
            } else {
                clusters.append([candidate])
                if clusters.count >= limit {
                    return clusters.count
                }
            }
        }
        return clusters.count
    }

    /// Bounded Levenshtein distance returning `maxDistance + 1` early if exceeded.
    static func levenshteinDistance(_ lhs: String, _ rhs: String, maxDistance: Int) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if abs(a.count - b.count) > maxDistance { return maxDistance + 1 }
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previous = Array(0...b.count)
        var current = Array(repeating: 0, count: b.count + 1)

        for (i, aChar) in a.enumerated() {
            current[0] = i + 1
            var rowMin = current[0]
            for (j, bChar) in b.enumerated() {
                let cost = aChar == bChar ? 0 : 1
                let value = min(
                    previous[j + 1] + 1,
                    current[j] + 1,
                    previous[j] + cost
                )
                current[j + 1] = value
                if value < rowMin { rowMin = value }
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Speaker Name Resolver

public enum SpeakerNameResolver {
    public static let observationAlignmentToleranceSeconds: TimeInterval = 1.5
    public static let minimumOneOnOneSpeechSeconds: TimeInterval = 3.0
    public static let minimumClusterSpeechSupportSeconds: TimeInterval = 3.0
    public static let minimumAlignedObservations: Int = 2
    public static let minimumNormalizedShare: Double = 0.55
    public static let minimumRunnerUpMargin: Double = 1.6
    public static let minimumLift: Double = 1.0

    private struct ResolvedObservation {
        let offsetSeconds: TimeInterval
        let canonicalName: String
        let foldedName: String
        let personID: String?
        let weight: Double
        let isSoloStageView: Bool
        let epochID: Int
    }

    private struct TimeSpan {
        let start: Double
        let end: Double
    }

    private struct ClusterVoteAccumulator {
        var displayNameByFolded: [String: String] = [:]
        var personIDByFolded: [String: String] = [:]
        var countByFolded: [String: Int] = [:]
        var weightedCountByFolded: [String: Double] = [:]
        var hasNonSoloEvidenceByFolded: [String: Bool] = [:]
        /// Segment index -> (foldedName -> weighted votes on that segment)
        var segmentVotes: [Int: [String: Double]] = [:]
        var totalCount: Int = 0
        var totalWeight: Double = 0
    }

    /// Resolves diarized speaker cluster IDs to attributed real names using
    /// deterministic, zero-ML temporal voting over OCR active-speaker observations
    /// plus a fail-closed 1-on-1 roster shortcut.
    public static func resolveSpeakers(
        segments: [SpeakerDiarizationInterval],
        observations: [SpeakerVisualObservation],
        roster: [SpeakerRosterCandidate],
        existingAttributions: [MeetingSpeakerAttribution] = []
    ) -> [String: MeetingSpeakerAttribution] {
        var resolved: [String: MeetingSpeakerAttribution] = [:]
        var manualKeys: Set<String> = []
        var rejectedByKey: [String: Set<String>] = [:]
        var preservedRejectedByKey: [String: [String]] = [:]

        for existing in existingAttributions {
            let foldedRejected = Set(existing.rejectedNames.map { OCRNameplateParser.foldName($0) }.filter { !$0.isEmpty })
            if !foldedRejected.isEmpty {
                rejectedByKey[existing.speakerKey, default: []].formUnion(foldedRejected)
                preservedRejectedByKey[existing.speakerKey] = existing.rejectedNames
            }
            if existing.source == .manual {
                resolved[existing.speakerKey] = existing
                manualKeys.insert(existing.speakerKey)
            }
        }

        let validSegments = segments.filter { !$0.speakerId.isEmpty && $0.endTimeSeconds > $0.startTimeSeconds }
        guard !validSegments.isEmpty else { return resolved }

        var durationBySpeaker: [String: Double] = [:]
        for segment in validSegments {
            durationBySpeaker[segment.speakerId, default: 0] += segment.endTimeSeconds - segment.startTimeSeconds
        }
        let distinctSpeakerIDs = Set(durationBySpeaker.keys)
        let significantSpeakerIDs = Set(durationBySpeaker.filter { $0.value >= minimumClusterSpeechSupportSeconds }.keys)

        // Build roster index once for all observation canonicalizations.
        let rosterIndex = OCRNameplateParser.buildRosterIndex(from: roster)

        // Parse & canonicalize active-speaker observations.
        let activeObservations = parseActiveObservations(observations: observations, rosterIndex: rosterIndex)

        // Build overlap intervals where >= 2 distinct speakers speak simultaneously.
        let overlapSpans = multiSpeakerOverlapSpans(in: validSegments)

        // 1. Multi-speaker temporal voting over non-overlapping observations.
        var clusterVotes: [String: ClusterVoteAccumulator] = [:]
        var globalWeightByFolded: [String: Double] = [:]
        var totalGlobalWeight: Double = 0

        for obs in activeObservations {
            // Exclude observations inside overlapping multi-speaker speech.
            if isTimeInside(obs.offsetSeconds, spans: overlapSpans) {
                continue
            }
            guard let matchedIndex = matchSegmentIndex(for: obs.offsetSeconds, in: validSegments) else {
                continue
            }
            let seg = validSegments[matchedIndex]
            let speakerId = seg.speakerId

            var acc = clusterVotes[speakerId] ?? ClusterVoteAccumulator()
            if acc.displayNameByFolded[obs.foldedName] == nil {
                acc.displayNameByFolded[obs.foldedName] = obs.canonicalName
            }
            if acc.personIDByFolded[obs.foldedName] == nil, let personID = obs.personID {
                acc.personIDByFolded[obs.foldedName] = personID
            }
            acc.countByFolded[obs.foldedName, default: 0] += 1
            acc.weightedCountByFolded[obs.foldedName, default: 0] += obs.weight
            if !obs.isSoloStageView {
                acc.hasNonSoloEvidenceByFolded[obs.foldedName] = true
            }
            acc.segmentVotes[matchedIndex, default: [:]][obs.foldedName, default: 0] += obs.weight
            acc.totalCount += 1
            acc.totalWeight += obs.weight
            clusterVotes[speakerId] = acc

            globalWeightByFolded[obs.foldedName, default: 0] += obs.weight
            totalGlobalWeight += obs.weight
        }

        let uniqueGlobalActiveNames = Set(globalWeightByFolded.keys)

        for (speakerId, acc) in clusterVotes.sorted(by: { $0.key < $1.key }) {
            guard !manualKeys.contains(speakerId) else { continue }
            guard acc.totalWeight > 0, totalGlobalWeight > 0 else { continue }

            // Compute prorated speech support duration per candidate on this cluster.
            var speechSupportByFolded: [String: Double] = [:]
            for (segIndex, votes) in acc.segmentVotes {
                let segDuration = validSegments[segIndex].endTimeSeconds - validSegments[segIndex].startTimeSeconds
                let segTotalWeight = votes.values.reduce(0, +)
                guard segDuration > 0, segTotalWeight > 0 else { continue }
                for (name, weight) in votes {
                    speechSupportByFolded[name, default: 0] += segDuration * (weight / segTotalWeight)
                }
            }

            // Compute prior-normalized lift for every candidate observed on this cluster:
            // lift(name | cluster) = P(name | cluster) / P(name | all aligned observations)
            var liftByFolded: [String: Double] = [:]
            var totalLift: Double = 0
            for (foldedName, clusterWeight) in acc.weightedCountByFolded {
                let pGivenCluster = clusterWeight / acc.totalWeight
                let pGlobal = (globalWeightByFolded[foldedName] ?? 0) / totalGlobalWeight
                guard pGlobal > 0 else { continue }
                let lift = pGivenCluster / pGlobal
                liftByFolded[foldedName] = lift
                totalLift += lift
            }
            guard totalLift > 0 else { continue }

            // Rank candidates by lift (tie-break by aligned observation count, then speech support, then name).
            let ranked = liftByFolded.keys.sorted { lhs, rhs in
                let lLift = liftByFolded[lhs] ?? 0
                let rLift = liftByFolded[rhs] ?? 0
                if abs(lLift - rLift) > 1e-9 { return lLift > rLift }
                let lCount = acc.countByFolded[lhs] ?? 0
                let rCount = acc.countByFolded[rhs] ?? 0
                if lCount != rCount { return lCount > rCount }
                let lDur = speechSupportByFolded[lhs] ?? 0
                let rDur = speechSupportByFolded[rhs] ?? 0
                if abs(lDur - rDur) > 1e-9 { return lDur > rDur }
                return lhs < rhs
            }

            guard let bestFolded = ranked.first,
                  let bestLift = liftByFolded[bestFolded],
                  let displayName = acc.displayNameByFolded[bestFolded] else {
                continue
            }

            // Never re-apply a rejected name (and do not promote an unworthy runner-up).
            if rejectedByKey[speakerId]?.contains(bestFolded) == true {
                continue
            }

            // Pinned-stage trap guard: if multiple significant speakers exist and only ONE
            // global active name was ever seen exclusively in solo-stage view, abstain.
            let hasNonSolo = acc.hasNonSoloEvidenceByFolded[bestFolded] == true
            if uniqueGlobalActiveNames.count == 1 && significantSpeakerIDs.count > 1 && !hasNonSolo {
                continue
            }

            let alignedCount = acc.countByFolded[bestFolded] ?? 0
            let speechSupport = speechSupportByFolded[bestFolded] ?? 0
            let normalizedShare = bestLift / totalLift

            guard alignedCount >= minimumAlignedObservations else { continue }
            guard speechSupport >= minimumClusterSpeechSupportSeconds else { continue }
            guard normalizedShare >= minimumNormalizedShare else { continue }
            guard bestLift >= minimumLift - 1e-9 else { continue }

            if ranked.count > 1, let secondLift = liftByFolded[ranked[1]], secondLift > 0 {
                let margin = bestLift / secondLift
                guard margin >= minimumRunnerUpMargin else { continue }
            }

            let avgWeight = (acc.weightedCountByFolded[bestFolded] ?? 0) / Double(max(alignedCount, 1))
            let confidence = min(0.98, max(0.55, normalizedShare * min(1.0, avgWeight)))

            resolved[speakerId] = MeetingSpeakerAttribution(
                speakerKey: speakerId,
                displayName: displayName,
                source: .ocrActiveSpeaker,
                confidence: confidence,
                personID: acc.personIDByFolded[bestFolded],
                rejectedNames: preservedRejectedByKey[speakerId] ?? []
            )
        }

        // 2. Deterministic 1-on-1 roster shortcut (when not already mapped by manual or active-speaker voting).
        if distinctSpeakerIDs.count == 1,
           let soleSpeakerID = distinctSpeakerIDs.first,
           !manualKeys.contains(soleSpeakerID),
           resolved[soleSpeakerID] == nil,
           (durationBySpeaker[soleSpeakerID] ?? 0) >= minimumOneOnOneSpeechSeconds {
            let oneOnOneCandidates = nonSelfOneOnOneCandidates(roster: roster, rosterIndex: rosterIndex, observations: observations)
            if oneOnOneCandidates.count == 1, let soleParticipant = oneOnOneCandidates.first {
                let foldedCandidate = OCRNameplateParser.foldName(soleParticipant.displayName)
                let contradictedByActiveOCR = !uniqueGlobalActiveNames.isEmpty
                    && !uniqueGlobalActiveNames.contains(foldedCandidate)
                let isRejected = rejectedByKey[soleSpeakerID]?.contains(foldedCandidate) == true
                if !contradictedByActiveOCR && !isRejected {
                    resolved[soleSpeakerID] = MeetingSpeakerAttribution(
                        speakerKey: soleSpeakerID,
                        displayName: soleParticipant.displayName,
                        source: .oneOnOneRoster,
                        confidence: 0.90,
                        personID: soleParticipant.personID,
                        rejectedNames: preservedRejectedByKey[soleSpeakerID] ?? []
                    )
                }
            }
        }

        return resolved
    }

    // MARK: - Internal Helpers

    private static func parseActiveObservations(
        observations: [SpeakerVisualObservation],
        rosterIndex: OCRNameplateParser.RosterIndex
    ) -> [ResolvedObservation] {
        var result: [ResolvedObservation] = []
        result.reserveCapacity(observations.count)

        for obs in observations {
            guard obs.meetingOffsetSeconds.isFinite,
                  let rawActive = obs.activeSpeakerName,
                  !OCRNameplateParser.isSelfTagged(rawActive) else {
                continue
            }
            let bannerExtracted = OCRNameplateParser.extractTalkingBannerName(from: rawActive)
            guard let cleaned = bannerExtracted ?? OCRNameplateParser.cleanNameplate(rawActive) else {
                continue
            }
            guard !OCRNameplateParser.isSelfName(cleaned, using: rosterIndex) else {
                continue
            }

            let canonicalName: String
            let personID: String?
            if let matched = OCRNameplateParser.canonicalize(cleaned, using: rosterIndex) {
                canonicalName = matched.displayName
                personID = matched.personID
            } else {
                canonicalName = cleaned
                personID = nil
            }
            let folded = OCRNameplateParser.foldName(canonicalName)
            guard !folded.isEmpty else { continue }

            let clampedConfidence = max(0.1, min(1.0, obs.activeConfidence.isFinite ? obs.activeConfidence : 1.0))
            result.append(ResolvedObservation(
                offsetSeconds: obs.meetingOffsetSeconds,
                canonicalName: canonicalName,
                foldedName: folded,
                personID: personID,
                weight: clampedConfidence,
                isSoloStageView: obs.isSoloStageView,
                epochID: obs.epochID
            ))
        }
        return result
    }

    /// Collects deduplicated non-self candidates from `.calendar` + `.ocrDiscovered` roster entries
    /// and any clean visible names from `observations` (canonicalized against the full `roster`).
    private static func nonSelfOneOnOneCandidates(
        roster: [SpeakerRosterCandidate],
        rosterIndex: OCRNameplateParser.RosterIndex,
        observations: [SpeakerVisualObservation]
    ) -> [SpeakerRosterCandidate] {
        var byPersonKey: [String: SpeakerRosterCandidate] = [:]

        func insertCandidate(_ candidate: SpeakerRosterCandidate) {
            guard !candidate.isSelf else { return }
            guard !OCRNameplateParser.isSelfName(candidate.displayName, using: rosterIndex) else { return }
            let key: String
            if let personID = OCRNameplateParser.normalizedPersonID(candidate.personID) {
                key = "id:\(personID)"
            } else if let email = OCRNameplateParser.normalizedEmail(candidate.email) {
                key = "email:\(email)"
            } else {
                let folded = OCRNameplateParser.foldName(candidate.displayName)
                guard !folded.isEmpty else { return }
                key = "name:\(folded)"
            }
            if let existing = byPersonKey[key] {
                if OCRNameplateParser.sourcePriority(candidate.source) > OCRNameplateParser.sourcePriority(existing.source) {
                    byPersonKey[key] = candidate
                }
            } else {
                byPersonKey[key] = candidate
            }
        }

        // Include calendar and ocrDiscovered non-self roster candidates (never bulk contacts/rolodex).
        for entry in roster where !entry.isSelf && (entry.source == .calendar || entry.source == .ocrDiscovered) {
            insertCandidate(entry)
        }

        // Also include OCR-discovered visible names from observations.
        for obs in observations {
            for rawName in obs.visibleNames {
                guard !OCRNameplateParser.isSelfTagged(rawName) else { continue }
                let cleaned = OCRNameplateParser.extractTalkingBannerName(from: rawName)
                    ?? OCRNameplateParser.cleanNameplate(rawName)
                guard let name = cleaned, !OCRNameplateParser.isSelfName(name, using: rosterIndex) else { continue }
                if let matched = OCRNameplateParser.canonicalize(name, using: rosterIndex) {
                    insertCandidate(matched)
                } else {
                    insertCandidate(SpeakerRosterCandidate(displayName: name, source: .ocrDiscovered))
                }
            }
        }

        return Array(byPersonKey.values)
    }

    /// Sweep-line producing intervals where >= 2 distinct speakers are active simultaneously.
    private static func multiSpeakerOverlapSpans(in segments: [SpeakerDiarizationInterval]) -> [TimeSpan] {
        struct Event {
            let time: Double
            let isStart: Bool
            let speakerId: String
        }
        var events: [Event] = []
        events.reserveCapacity(segments.count * 2)
        for seg in segments {
            events.append(Event(time: seg.startTimeSeconds, isStart: true, speakerId: seg.speakerId))
            events.append(Event(time: seg.endTimeSeconds, isStart: false, speakerId: seg.speakerId))
        }
        // End events before start events at the exact same timestamp so touching segments don't count as overlapping.
        events.sort { lhs, rhs in
            if lhs.time != rhs.time { return lhs.time < rhs.time }
            return !lhs.isStart && rhs.isStart
        }

        var activeCounts: [String: Int] = [:]
        var spans: [TimeSpan] = []
        var overlapStart: Double?

        for event in events {
            let wasOverlapping = activeCounts.count >= 2
            if event.isStart {
                activeCounts[event.speakerId, default: 0] += 1
            } else {
                let remaining = (activeCounts[event.speakerId] ?? 1) - 1
                if remaining <= 0 {
                    activeCounts.removeValue(forKey: event.speakerId)
                } else {
                    activeCounts[event.speakerId] = remaining
                }
            }
            let isOverlapping = activeCounts.count >= 2

            if !wasOverlapping && isOverlapping {
                overlapStart = event.time
            } else if wasOverlapping && !isOverlapping, let start = overlapStart {
                if event.time > start {
                    spans.append(TimeSpan(start: start, end: event.time))
                }
                overlapStart = nil
            }
        }
        return spans
    }

    private static func isTimeInside(_ time: Double, spans: [TimeSpan]) -> Bool {
        for span in spans {
            if time >= span.start && time <= span.end {
                return true
            }
            if span.start > time {
                break
            }
        }
        return false
    }

    /// Matches an observation timestamp to the overlapping diarization segment,
    /// falling back to the unique nearest segment within ±1.5s tolerance.
    private static func matchSegmentIndex(
        for timestamp: Double,
        in segments: [SpeakerDiarizationInterval]
    ) -> Int? {
        // 1. Direct overlap match.
        var directMatches: [Int] = []
        for (index, seg) in segments.enumerated() {
            if seg.startTimeSeconds <= timestamp && timestamp <= seg.endTimeSeconds {
                directMatches.append(index)
            }
        }
        if !directMatches.isEmpty {
            let speakers = Set(directMatches.map { segments[$0].speakerId })
            guard speakers.count == 1 else { return nil }
            return directMatches[0]
        }

        // 2. Nearest segment within ±observationAlignmentToleranceSeconds.
        var bestIndex: Int?
        var bestGap = Double.greatestFiniteMagnitude
        var ambiguous = false

        for (index, seg) in segments.enumerated() {
            let gap: Double
            if timestamp < seg.startTimeSeconds {
                gap = seg.startTimeSeconds - timestamp
            } else {
                gap = timestamp - seg.endTimeSeconds
            }
            guard gap <= observationAlignmentToleranceSeconds else { continue }
            if gap < bestGap - 1e-6 {
                bestGap = gap
                bestIndex = index
                ambiguous = false
            } else if abs(gap - bestGap) <= 1e-6, let currentBest = bestIndex {
                if segments[currentBest].speakerId != seg.speakerId {
                    ambiguous = true
                }
            }
        }

        return ambiguous ? nil : bestIndex
    }
}

// MARK: - Speaker Transcript Rewriter

public enum SpeakerTranscriptRewriter {
    public struct ParsedSpeakerLine: Equatable, Sendable {
        public let prefix: String
        public let timestamp: String?
        public let label: String
        public let separator: String
        public let suffix: String
        public let body: String

        public var hasTimestamp: Bool { timestamp != nil }

        public init(
            prefix: String,
            timestamp: String?,
            label: String,
            separator: String,
            suffix: String,
            body: String
        ) {
            self.prefix = prefix
            self.timestamp = timestamp
            self.label = label
            self.separator = separator
            self.suffix = suffix
            self.body = body
        }
    }

    public static let maxSpeakerLabelLength = 60

    private static let timestampedSpeakerLinePattern = try! NSRegularExpression(
        pattern: #"^(\[([0-9]{1,2}:[0-9]{2}(?::[0-9]{2})?)\]\s+)([^:\r\n]+):"#
    )

    private static let builtInSpeakerNumberPattern = try! NSRegularExpression(
        pattern: #"^(?:speaker\s+\d+|local\s+speaker(?:\s+\d+)?)$"#,
        options: .caseInsensitive
    )

    private static let urlSchemeBlocklist: Set<String> = [
        "http", "https", "ftp", "ftps", "mailto", "file", "tel", "data",
        "ssh", "git", "ws", "wss", "javascript", "urn", "about",
    ]

    private static let prosePrefixBlocklist: Set<String> = [
        "note", "notes", "action", "actions", "action item", "action items",
        "summary", "decision", "decisions",
        "follow-up", "follow up", "followup", "follow-ups", "follow ups",
        "agenda", "question", "questions", "answer", "answers",
        "tl;dr", "tldr",
        "warning", "error", "info", "tip", "tips", "hint",
        "todo", "to-do", "to do",
        "status", "update", "updates", "context", "background", "overview",
        "topic", "topics", "subject", "title", "date", "time", "location",
        "link", "links", "url", "urls", "reference", "references", "source", "sources",
        "example", "examples", "result", "results", "outcome", "outcomes",
        "issue", "issues", "bug", "bugs", "fix", "risk", "risks", "blocker", "blockers",
        "next step", "next steps", "takeaway", "takeaways", "key takeaway", "key takeaways",
        "reminder", "important", "caution", "disclaimer", "quote",
        "step", "option", "reason", "goal", "goals", "objective", "milestone",
        "timeline", "budget", "schedule", "plan", "priority", "owner", "deadline",
        "feedback", "recap", "highlight", "highlights", "transcript", "meeting",
        "attendees", "participants",
        "product", "engineering", "design", "marketing", "sales", "finance",
        "legal", "operations", "support", "security", "infrastructure",
        "backend", "frontend", "mobile",
    ]

    private static let nameParticleWords: Set<String> = [
        "de", "del", "della", "da", "di", "du", "dos", "das",
        "la", "le", "van", "von", "der", "den", "ter", "ten",
        "ben", "bin", "ibn", "al", "el", "of",
    ]

    /// Replaces exact `[HH:mm:ss] <currentLabel>:`, `[MM:SS] <currentLabel>:`, `[M:SS] <currentLabel>:`,
    /// and untimestamped `<currentLabel>:` speaker prefixes line-by-line, preserving timestamps,
    /// `— Resumed —` dividers, line endings, and colons inside spoken text. Never uses backslash-escaping.
    /// Pass persisted `knownSpeakerLabels` so lowercase/custom untimestamped speaker labels round-trip cleanly.
    public static func replaceSpeakerLabel(
        in transcript: String,
        from currentLabel: String,
        to newLabel: String,
        knownSpeakerLabels: Set<String> = []
    ) -> String {
        replaceSpeakerLabels(
            in: transcript,
            overrides: [currentLabel: newLabel],
            knownSpeakerLabels: knownSpeakerLabels
        )
    }

    /// Replaces multiple speaker labels in a single simultaneous pass over `transcript` using
    /// the exact same line-prefix parser as `extractSpeakerLabels(from:knownSpeakerLabels:)` (`[HH:mm:ss]`,
    /// `[MM:SS]`, `[M:SS]`, and untimestamped `<label>:`), so chained overrides (`A -> B`, `B -> C`) never cascade.
    public static func replaceSpeakerLabels(
        in transcript: String,
        overrides: [String: String],
        knownSpeakerLabels: Set<String> = []
    ) -> String {
        guard !transcript.isEmpty, !overrides.isEmpty else { return transcript }

        var sanitizedOverrides: [String: String] = [:]
        sanitizedOverrides.reserveCapacity(overrides.count)
        for (rawSource, rawTarget) in overrides {
            let source = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
            let target = sanitizeReplacementLabel(rawTarget)
            guard !source.isEmpty, !target.isEmpty, source != target else { continue }
            sanitizedOverrides[source] = target
        }
        guard !sanitizedOverrides.isEmpty else { return transcript }

        let normalizedKnownLabels = normalizedKnownLabelSet(knownSpeakerLabels)

        var output = ""
        output.reserveCapacity(transcript.count)

        var cursor = transcript.startIndex
        while cursor < transcript.endIndex {
            let lineEnd = transcript[cursor...].firstIndex(where: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) ?? transcript.endIndex
            let line = String(transcript[cursor..<lineEnd])

            if let parsed = parseSpeakerLinePrefix(line, normalizedKnownLabels: normalizedKnownLabels),
               let replacement = sanitizedOverrides[parsed.label] {
                let needsSpacer = !parsed.suffix.isEmpty
                    && !(parsed.suffix.first?.isWhitespace ?? false)
                    && !isBuiltInSpeakerLabel(replacement)
                let spacer = needsSpacer ? " " : ""
                output.append("\(parsed.prefix)\(replacement):\(spacer)\(parsed.suffix)")
            } else {
                output.append(line)
            }

            // Preserve exact newline sequence (\r\n, \n, or \r).
            if lineEnd < transcript.endIndex {
                let nextIndex = transcript.index(after: lineEnd)
                output.append(contentsOf: transcript[lineEnd..<nextIndex])
                cursor = nextIndex
            } else {
                break
            }
        }

        return output
    }

    /// Returns ordered unique speaker labels found in timestamped (`[HH:mm:ss] <label>:`, `[MM:SS] <label>:`)
    /// and untimestamped (`<label>: <text>`) speaker lines.
    /// Pass persisted `knownSpeakerLabels` so lowercase/custom untimestamped labels round-trip cleanly.
    public static func extractSpeakerLabels(
        from transcript: String,
        knownSpeakerLabels: Set<String> = []
    ) -> [String] {
        let normalizedKnownLabels = normalizedKnownLabelSet(knownSpeakerLabels)
        var seen: Set<String> = []
        var labels: [String] = []

        for rawLine in transcript.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let parsed = parseSpeakerLinePrefix(line, normalizedKnownLabels: normalizedKnownLabels) else {
                continue
            }
            guard seen.insert(parsed.label).inserted else { continue }
            labels.append(parsed.label)
        }

        return labels
    }

    /// Returns the set of exact speaker labels that appear on at least one untimestamped line in `transcript`.
    /// Call once per transcript render instead of invoking `hasUntimestampedTurns` per row.
    public static func untimestampedSpeakerLabels(
        in transcript: String,
        knownSpeakerLabels: Set<String> = []
    ) -> Set<String> {
        guard !transcript.isEmpty else { return [] }
        let normalizedKnownLabels = normalizedKnownLabelSet(knownSpeakerLabels)
        var labels = Set<String>()
        for rawLine in transcript.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let parsed = parseSpeakerLinePrefix(line, normalizedKnownLabels: normalizedKnownLabels),
                  !parsed.hasTimestamp else {
                continue
            }
            labels.insert(parsed.label)
        }
        return labels
    }

    /// Returns `true` when `transcript` contains at least one untimestamped speaker line for `label`.
    public static func hasUntimestampedTurns(
        for label: String,
        in transcript: String,
        knownSpeakerLabels: Set<String> = []
    ) -> Bool {
        let trimmedTarget = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty, !transcript.isEmpty else { return false }
        let normalizedKnownLabels = normalizedKnownLabelSet(knownSpeakerLabels)
        for rawLine in transcript.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let parsed = parseSpeakerLinePrefix(line, normalizedKnownLabels: normalizedKnownLabels) else {
                continue
            }
            if !parsed.hasTimestamp && parsed.label == trimmedTarget {
                return true
            }
        }
        return false
    }

    /// Returns `true` if `label` is recognized on an untimestamped transcript line without local
    /// `meeting_speaker_attributions` metadata (safe for cross-device sync).
    public static func isSelfDescribingUntimestampedLabel(_ label: String) -> Bool {
        isBuiltInSpeakerLabel(label) || isLikelyUntimestampedSpeakerLabel(label)
    }

    public static func sanitizeReplacementLabel(_ raw: String) -> String {
        let collapsed = normalizedLabelText(raw)
        guard !collapsed.isEmpty, collapsed.count <= maxSpeakerLabelLength else {
            return ""
        }
        return collapsed
    }

    /// Validates a replacement or user-entered speaker label, returning a user-facing error message
    /// when empty, longer than `maxSpeakerLabelLength` (60), starting with `[`, reserved (`You`),
    /// or containing disallowed prose/URL patterns.
    public static func validateSpeakerLabel(_ raw: String) -> String? {
        speakerLabelValidationError(for: raw, requiresUntimestampedRecognition: false)
    }

    /// Validates a replacement or user-entered speaker label with full context, returning a clear
    /// user-facing reason when invalid.
    public static func speakerLabelValidationError(
        for raw: String,
        currentLabel: String? = nil,
        requiresUntimestampedRecognition: Bool = false
    ) -> String? {
        let normalized = normalizedLabelText(raw)
        if normalized.isEmpty {
            return "Speaker name cannot be empty."
        }
        if normalized.count > maxSpeakerLabelLength {
            return "Speaker name must be \(maxSpeakerLabelLength) characters or fewer."
        }
        if normalized.hasPrefix("[") {
            return "Speaker name cannot start with '['."
        }
        if raw.contains("://")
            || raw.localizedCaseInsensitiveContains("www.")
            || normalized.localizedCaseInsensitiveContains("www.") {
            return "Speaker name cannot contain a URL."
        }
        let lower = normalized.lowercased()
        if lower == "you" {
            let trimmedCurrent = currentLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedCurrent.lowercased() != "you" {
                return "\"You\" is reserved for your own microphone audio."
            }
        }
        if !isBuiltInSpeakerLabel(normalized) {
            if urlSchemeBlocklist.contains(lower) || prosePrefixBlocklist.contains(lower) {
                return "Speaker name cannot be a reserved heading or URL label."
            }
        }
        if requiresUntimestampedRecognition {
            if !isSelfDescribingUntimestampedLabel(normalized) {
                return "Untimestamped speaker names must start with a capital letter and use standard name characters so they stay recognized across devices."
            }
        } else if !isLikelySpeakerLabel(normalized, allowLowercaseNonBuiltIn: true) {
            return "Speaker name must be at least 2 characters and use standard name characters so it stays recognized across devices."
        }
        return nil
    }

    private static func normalizedLabelText(_ raw: String) -> String {
        let noNewlines = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: ":", with: "")
        return OCRNameplateParser.collapseWhitespace(noNewlines)
    }

    private static func normalizedKnownLabelSet(_ labels: Set<String>) -> Set<String> {
        guard !labels.isEmpty else { return [] }
        return Set(
            labels
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
    }

    /// Parses a single transcript line into its speaker prefix, label, separator, suffix, and trimmed body
    /// without trimming leading indentation, so transcript rendering and rewriting share identical recognition rules.
    public static func parseSpeakerLinePrefix(
        _ line: String,
        knownSpeakerLabels: Set<String> = []
    ) -> ParsedSpeakerLine? {
        let normalizedKnownLabels = normalizedKnownLabelSet(knownSpeakerLabels)
        return parseSpeakerLinePrefix(line, normalizedKnownLabels: normalizedKnownLabels)
    }

    private static func parseSpeakerLinePrefix(
        _ line: String,
        normalizedKnownLabels: Set<String>
    ) -> ParsedSpeakerLine? {
        guard !line.isEmpty else { return nil }

        let range = NSRange(line.startIndex..., in: line)
        if let match = timestampedSpeakerLinePattern.firstMatch(in: line, range: range),
           match.numberOfRanges > 3,
           let prefixRange = Range(match.range(at: 1), in: line),
           let timestampRange = Range(match.range(at: 2), in: line),
           let labelRange = Range(match.range(at: 3), in: line) {
            let label = line[labelRange].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return nil }
            let afterColon = line.index(after: labelRange.upperBound)
            let hasWhitespaceOrEOL = afterColon == line.endIndex || line[afterColon].isWhitespace
            guard hasWhitespaceOrEOL || isBuiltInSpeakerLabel(label) else {
                return nil
            }
            guard normalizedKnownLabels.contains(label)
                    || isLikelySpeakerLabel(label, allowLowercaseNonBuiltIn: true) else {
                return nil
            }
            let firstNonWhitespace = line[afterColon...].firstIndex(where: { !$0.isWhitespace }) ?? line.endIndex
            let separator = ":" + String(line[afterColon..<firstNonWhitespace])
            let suffix = String(line[afterColon...])
            let body = line[afterColon...].trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedSpeakerLine(
                prefix: String(line[prefixRange]),
                timestamp: String(line[timestampRange]),
                label: label,
                separator: separator,
                suffix: suffix,
                body: body
            )
        }

        // Do not misparse bracketed lines (e.g. malformed timestamps) or indented text as untimestamped speakers.
        guard let firstChar = line.first, firstChar != "[", !firstChar.isWhitespace else {
            return nil
        }
        guard let colonIndex = line.firstIndex(of: ":") else {
            return nil
        }
        let label = line[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        let afterColon = line.index(after: colonIndex)
        let hasWhitespaceOrEOL = afterColon == line.endIndex || line[afterColon].isWhitespace
        guard hasWhitespaceOrEOL || isBuiltInSpeakerLabel(label) else {
            return nil
        }
        guard normalizedKnownLabels.contains(label)
                || isLikelyUntimestampedSpeakerLabel(label) else {
            return nil
        }
        let firstNonWhitespace = line[afterColon...].firstIndex(where: { !$0.isWhitespace }) ?? line.endIndex
        let separator = ":" + String(line[afterColon..<firstNonWhitespace])
        let suffix = String(line[afterColon...])
        let body = line[afterColon...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedSpeakerLine(
            prefix: "",
            timestamp: nil,
            label: label,
            separator: separator,
            suffix: suffix,
            body: body
        )
    }

    public static func isBuiltInSpeakerLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "you" || lower == "others" || lower == "multiple speakers" || lower == "unknown speaker" {
            return true
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return builtInSpeakerNumberPattern.firstMatch(in: trimmed, range: range) != nil
    }

    public static func isLikelyUntimestampedSpeakerLabel(_ candidate: String) -> Bool {
        isLikelySpeakerLabel(candidate, allowLowercaseNonBuiltIn: false)
    }

    public static func isLikelySpeakerLabel(
        _ candidate: String,
        allowLowercaseNonBuiltIn: Bool = true
    ) -> Bool {
        let label = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.count >= 2, label.count <= maxSpeakerLabelLength else { return false }
        if label.contains(where: { $0.isNewline || $0 == "\t" }) { return false }

        if isBuiltInSpeakerLabel(label) { return true }

        guard let first = label.first, let last = label.last else { return false }
        guard label.contains(where: \.isLetter) else { return false }
        if first == "#" {
            let secondIndex = label.index(after: label.startIndex)
            guard secondIndex < label.endIndex,
                  label[secondIndex].isLetter || label[secondIndex].isNumber else {
                return false
            }
        } else {
            guard first.isLetter || first.isNumber else { return false }
        }
        guard last.isLetter || last.isNumber || last == ")" || last == "." else { return false }

        if label.contains("://") || label.localizedCaseInsensitiveContains("www.") {
            return false
        }

        var openParens = 0
        var parenGroupCount = 0
        var insideParenCount = 0
        var previousChar: Character?
        let indices = Array(label.indices)
        for (offset, index) in indices.enumerated() {
            let char = label[index]
            if char == "(" {
                if openParens > 0 || parenGroupCount > 0 { return false }
                openParens += 1
                parenGroupCount += 1
                insideParenCount = 0
            } else if char == ")" {
                if openParens == 0 || insideParenCount == 0 { return false }
                openParens -= 1
            } else if openParens > 0 {
                insideParenCount += 1
            }

            if char.isLetter || char.isNumber || char == " " {
                previousChar = char
                continue
            }

            switch char {
            case "-", "–", "'", "’", "(", ")", "&":
                if (char == "-" || char == "–"), previousChar == "-" || previousChar == "–" {
                    return false
                }
            case "#":
                let nextChar = offset + 1 < indices.count ? label[indices[offset + 1]] : nil
                guard let nextChar, nextChar.isLetter || nextChar.isNumber else { return false }
            case ".":
                guard let prev = previousChar, prev.isLetter else { return false }
            default:
                return false
            }
            previousChar = char
        }
        guard openParens == 0 else { return false }

        let words = label.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty, words.count <= 6 else { return false }

        let normalized = words.joined(separator: " ").lowercased()
        if prosePrefixBlocklist.contains(normalized) || urlSchemeBlocklist.contains(normalized) {
            return false
        }
        if let lastWord = words.last?.lowercased(), urlSchemeBlocklist.contains(lastWord) {
            return false
        }

        for (index, word) in words.enumerated() where word.contains(".") {
            let core = word.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            let isTrailingWord = index == words.count - 1
            guard isAllowedAbbreviationToken(core, isTrailingWord: isTrailingWord) else { return false }
        }

        if !allowLowercaseNonBuiltIn {
            guard hasProperNameCasing(words) else { return false }
        }

        return true
    }

    private static func isAllowedAbbreviationToken(_ token: String, isTrailingWord: Bool) -> Bool {
        guard let first = token.first, first.isLetter else { return false }
        let parts = token.split(separator: ".", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return false }
        if parts.count > 1 {
            return parts.allSatisfy { part in
                part.count <= 3 && part.allSatisfy(\.isLetter) && (part.first?.isUppercase ?? false)
            }
        }
        let single = parts[0]
        guard single.allSatisfy(\.isLetter), (single.first?.isUppercase ?? false) else {
            return false
        }
        if isTrailingWord && token.hasSuffix(".") {
            // Trailing periods are only valid on single-letter initials ("Alice C.", "Cr Grahame W.")
            // or known honorific/credential suffixes ("Jr.", "Sr.", "PhD.", "MD.", "Esq.", "Inc.", "Ltd.").
            return single.count == 1
                || OCRNameplateParser.preservedTrailingPeriodSuffixes.contains(single.lowercased())
        }
        return single.count <= 4
    }

    private static func hasProperNameCasing(_ words: [String]) -> Bool {
        for (index, rawWord) in words.enumerated() {
            let word = rawWord.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            guard let first = word.first else { return false }
            if index > 0 && (word == "&" || word == "-" || word == "–") { continue }
            if first == "#" {
                let rest = word.dropFirst()
                guard let next = rest.first, next.isNumber || (next.isLetter && !next.isLowercase) else {
                    return false
                }
                continue
            }
            if first.isNumber { continue }
            guard first.isLetter else { return false }
            if !first.isLowercase { continue }
            if index > 0 && nameParticleWords.contains(word.lowercased()) { continue }
            return false
        }
        return true
    }
}
