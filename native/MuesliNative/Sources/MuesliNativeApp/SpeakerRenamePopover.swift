import MuesliCore
import SwiftUI

struct SpeakerRenameSuggestion: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let displayName: String
    let subtitle: String?
    let personID: String?
    let isInMeeting: Bool

    init(
        id: String? = nil,
        displayName: String,
        subtitle: String? = nil,
        personID: String? = nil,
        isInMeeting: Bool = false
    ) {
        self.id = id ?? personID ?? "\(displayName)|\(subtitle ?? "")"
        self.displayName = displayName
        self.subtitle = subtitle
        self.personID = personID
        self.isInMeeting = isInMeeting
    }
}

enum SpeakerRenameSuggestionStatus: Equatable, Sendable {
    case selectable
    case current
    case conflicting(String)
    case invalid(String)

    var isSelectable: Bool {
        self == .selectable
    }

    var badgeText: String? {
        switch self {
        case .selectable:
            return nil
        case .current:
            return "Current"
        case .conflicting:
            return "In use"
        case .invalid:
            return "Invalid"
        }
    }

    func helpText(for displayName: String) -> String {
        switch self {
        case .selectable:
            return "Rename speaker to \(displayName)"
        case .current:
            return "Current speaker label"
        case .conflicting(let message), .invalid(let message):
            return message
        }
    }
}

struct SpeakerRenameContext: Equatable, Sendable {
    let currentLabel: String
    let provenanceLabel: String?
    let fallbackLabel: String?
    let canReject: Bool
    let suggestedParticipants: [SpeakerRenameSuggestion]
    let otherSpeakerLabels: Set<String>
    let requiresUntimestampedRecognition: Bool

    static let collisionErrorMessage = "That speaker name is already used in this transcript."

    init(
        currentLabel: String,
        provenanceLabel: String? = nil,
        fallbackLabel: String? = nil,
        canReject: Bool = false,
        suggestedParticipants: [SpeakerRenameSuggestion] = [],
        otherSpeakerLabels: Set<String> = [],
        requiresUntimestampedRecognition: Bool = false
    ) {
        self.currentLabel = currentLabel
        self.provenanceLabel = provenanceLabel
        self.fallbackLabel = fallbackLabel
        self.canReject = canReject
        self.suggestedParticipants = suggestedParticipants
        self.otherSpeakerLabels = otherSpeakerLabels
        self.requiresUntimestampedRecognition = requiresUntimestampedRecognition
    }

    static func isGenericSpeakerLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if trimmed.range(of: #"^Speaker\s+\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if trimmed.range(of: #"^Local speaker(\s+\d+)?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if trimmed.localizedCaseInsensitiveCompare("Others") == .orderedSame
            || trimmed.localizedCaseInsensitiveCompare("Multiple speakers") == .orderedSame
            || trimmed.localizedCaseInsensitiveCompare("Unknown speaker") == .orderedSame {
            return true
        }
        return false
    }

    var initialDraftName: String {
        Self.isGenericSpeakerLabel(currentLabel) ? "" : currentLabel
    }

    var trimmedCurrentLabel: String {
        currentLabel.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedProvenanceLabel: String? {
        guard let provenance = provenanceLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !provenance.isEmpty else {
            return nil
        }
        return provenance
    }

    var trimmedFallbackLabel: String? {
        guard let fallback = fallbackLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fallback.isEmpty else {
            return nil
        }
        return fallback
    }

    var canRevertToFallback: Bool {
        canReject && trimmedFallbackLabel != nil
    }

    static func foldedSpeakerLabel(_ value: String) -> String {
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(value)
        return sanitized
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private var foldedOtherSpeakerLabels: Set<String> {
        let currentFolded = Self.foldedSpeakerLabel(currentLabel)
        return Set(
            otherSpeakerLabels
                .map(Self.foldedSpeakerLabel)
                .filter { !$0.isEmpty && $0 != currentFolded }
        )
    }

    func collisionMessage(for draft: String) -> String? {
        let folded = Self.foldedSpeakerLabel(draft)
        guard !folded.isEmpty else { return nil }
        let currentFolded = Self.foldedSpeakerLabel(currentLabel)
        guard folded != currentFolded else { return nil }
        if foldedOtherSpeakerLabels.contains(folded) {
            return Self.collisionErrorMessage
        }
        return nil
    }

    func validationMessage(for draft: String) -> String? {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let invalidMessage = SpeakerTranscriptRewriter.speakerLabelValidationError(
            for: draft,
            currentLabel: currentLabel,
            requiresUntimestampedRecognition: requiresUntimestampedRecognition
        ) {
            return invalidMessage
        }
        return collisionMessage(for: draft)
    }

    func canApply(draft: String) -> Bool {
        guard SpeakerTranscriptRewriter.speakerLabelValidationError(
            for: draft,
            currentLabel: currentLabel,
            requiresUntimestampedRecognition: requiresUntimestampedRecognition
        ) == nil else { return false }
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(draft)
        guard !sanitized.isEmpty else { return false }
        guard sanitized != trimmedCurrentLabel else { return false }
        return collisionMessage(for: sanitized) == nil
    }

    func suggestionStatus(for suggestion: SpeakerRenameSuggestion) -> SpeakerRenameSuggestionStatus {
        let trimmed = suggestion.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let invalidMessage = SpeakerTranscriptRewriter.speakerLabelValidationError(
            for: trimmed,
            currentLabel: currentLabel,
            requiresUntimestampedRecognition: requiresUntimestampedRecognition
        ) {
            return .invalid(invalidMessage)
        }
        if let collision = collisionMessage(for: trimmed) {
            return .conflicting(collision)
        }
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(trimmed)
        if sanitized == trimmedCurrentLabel {
            return .current
        }
        guard canApply(draft: trimmed) else {
            return .invalid("Speaker name cannot be applied.")
        }
        return .selectable
    }

    func resolvedSubmission(for draft: String) -> (name: String, personID: String?)? {
        guard canApply(draft: draft) else { return nil }
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(draft)
        let exactMatches = suggestedParticipants.filter {
            $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(sanitized) == .orderedSame
        }
        let matchedPersonID = exactMatches.count == 1 ? exactMatches[0].personID : nil
        return (sanitized, matchedPersonID)
    }

    /// Returns a concise opt-in checkbox label when renaming to `draft` could also add/link the person
    /// in the local People directory for this meeting, or `nil` when already linked to this meeting or invalid.
    func addToPeopleToggleLabel(for draft: String) -> String? {
        guard canApply(draft: draft) else { return nil }
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(draft)
        guard !Self.isGenericSpeakerLabel(sanitized) else { return nil }
        let exactMatches = suggestedParticipants.filter {
            $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(sanitized) == .orderedSame
        }
        if exactMatches.contains(where: \.isInMeeting) {
            return nil
        }
        if exactMatches.count == 1, exactMatches[0].personID != nil {
            return "Also link to this meeting"
        }
        return "Also add to People & this meeting"
    }

    func filteredSuggestions(matching query: String) -> [SpeakerRenameSuggestion] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return suggestedParticipants }

        let foldedQuery = Self.foldForSearch(trimmedQuery)
        var prefixMatches: [SpeakerRenameSuggestion] = []
        var otherMatches: [SpeakerRenameSuggestion] = []

        for suggestion in suggestedParticipants {
            let foldedName = Self.foldForSearch(suggestion.displayName)
            let foldedSubtitle = suggestion.subtitle.map(Self.foldForSearch) ?? ""
            if foldedName.hasPrefix(foldedQuery) {
                prefixMatches.append(suggestion)
            } else if foldedName.contains(foldedQuery) || foldedSubtitle.contains(foldedQuery) {
                otherMatches.append(suggestion)
            }
        }

        return prefixMatches + otherMatches
    }

    private static func foldForSearch(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

struct SpeakerRenamePopover: View {
    let context: SpeakerRenameContext
    let onRename: (String, String?, Bool) -> Void
    let onReject: (() -> Void)?
    let onDismiss: () -> Void

    @State private var draftName: String
    @State private var addToPeople = false
    @State private var inlineErrorMessage: String?
    @FocusState private var isFieldFocused: Bool

    init(
        context: SpeakerRenameContext,
        onRename: @escaping (String, String?, Bool) -> Void,
        onReject: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.context = context
        self.onRename = onRename
        self.onReject = onReject
        self.onDismiss = onDismiss
        _draftName = State(initialValue: context.initialDraftName)
    }

    private var filteredSuggestions: [SpeakerRenameSuggestion] {
        context.filteredSuggestions(matching: draftName)
    }

    private var displayedErrorMessage: String? {
        context.validationMessage(for: draftName) ?? inlineErrorMessage
    }

    private var placeholderText: String {
        SpeakerRenameContext.isGenericSpeakerLabel(context.currentLabel)
            ? "Name for \(context.currentLabel)"
            : "Speaker name"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MuesliTheme.spacing12) {
            header

            TextField(placeholderText, text: $draftName)
                .textFieldStyle(.plain)
                .font(MuesliTheme.body())
                .foregroundStyle(MuesliTheme.textPrimary)
                .focused($isFieldFocused)
                .onSubmit { applyDraft() }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(MuesliTheme.backgroundRaised)
                .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
                .overlay {
                    RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                        .strokeBorder(
                            displayedErrorMessage != nil
                                ? MuesliTheme.destructiveText
                                : (isFieldFocused ? MuesliTheme.accentText : MuesliTheme.surfaceBorder),
                            lineWidth: (isFieldFocused || displayedErrorMessage != nil) ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("Speaker name")

            if let errorMessage = displayedErrorMessage {
                Text(errorMessage)
                    .font(MuesliTheme.caption())
                    .foregroundStyle(MuesliTheme.destructiveText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !filteredSuggestions.isEmpty {
                suggestionsSection
            }

            if let toggleLabel = context.addToPeopleToggleLabel(for: draftName) {
                Toggle(isOn: $addToPeople) {
                    Text(toggleLabel)
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                .toggleStyle(.checkbox)
                .tint(MuesliTheme.toggleAccent)
            }

            footerActions

            if context.canRevertToFallback,
               let fallback = context.trimmedFallbackLabel,
               let onReject {
                Divider()
                Button {
                    onReject()
                    onDismiss()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .medium))
                        Text("Not \(context.currentLabel) (revert)")
                            .font(MuesliTheme.caption())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(.muesli(.destructive))
                .help("Revert speaker label to \(fallback)")
                .accessibilityHint("Reverts this speaker back to \(fallback)")
            }
        }
        .padding(MuesliTheme.spacing12)
        .frame(width: 300)
        .background(MuesliTheme.backgroundBase)
        .onAppear {
            isFieldFocused = true
        }
        .onChange(of: context.currentLabel) { _, _ in
            draftName = context.initialDraftName
            addToPeople = false
            inlineErrorMessage = nil
        }
        .onChange(of: draftName) { _, newValue in
            inlineErrorMessage = nil
            if context.addToPeopleToggleLabel(for: newValue) == nil {
                addToPeople = false
            }
        }
        .onExitCommand {
            onDismiss()
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: MuesliTheme.spacing8) {
            Text(context.currentLabel)
                .font(MuesliTheme.headline())
                .foregroundStyle(MuesliTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 0)

            if let provenance = context.trimmedProvenanceLabel {
                Text(provenance)
                    .font(MuesliTheme.metadata())
                    .foregroundStyle(MuesliTheme.textSecondary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(MuesliTheme.surfacePrimary)
                    .clipShape(Capsule())
                    .overlay {
                        Capsule()
                            .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
            }
        }
    }

    private var suggestionsSection: some View {
        let items = filteredSuggestions
        let estimatedHeight = items.reduce(CGFloat(0)) { partial, item in
            let hasSubtitle = !(item.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return partial + (hasSubtitle ? 44 : 32)
        }
        let scrollHeight = min(max(estimatedHeight, 32), 172)

        return VStack(alignment: .leading, spacing: MuesliTheme.spacing4) {
            Text("Suggested people")
                .font(MuesliTheme.sectionHeading())
                .foregroundStyle(MuesliTheme.textTertiary)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { suggestion in
                        suggestionRow(suggestion)
                    }
                }
            }
            .frame(height: scrollHeight)
        }
    }

    private func suggestionRow(_ suggestion: SpeakerRenameSuggestion) -> some View {
        let subtitle = suggestion.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let status = context.suggestionStatus(for: suggestion)
        let isUnavailable = !status.isSelectable || !context.canApply(draft: suggestion.displayName)
        return Button {
            applySuggestion(suggestion)
        } label: {
            HStack(spacing: MuesliTheme.spacing8) {
                Image(systemName: "person.crop.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(MuesliTheme.textTertiary)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(suggestion.displayName)
                        .font(MuesliTheme.callout())
                        .foregroundStyle(isUnavailable ? MuesliTheme.textTertiary : MuesliTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(MuesliTheme.caption())
                            .foregroundStyle(MuesliTheme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 0)

                if let badgeText = status.badgeText {
                    Text(badgeText)
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }
            }
            .padding(.horizontal, MuesliTheme.spacing8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .opacity(isUnavailable ? 0.6 : 1)
        }
        .buttonStyle(.muesli(.quiet, compresses: false))
        .disabled(isUnavailable)
        .help(status.helpText(for: suggestion.displayName))
    }

    private var footerActions: some View {
        HStack(spacing: MuesliTheme.spacing8) {
            Spacer(minLength: 0)

            Button {
                onDismiss()
            } label: {
                Text("Cancel")
                    .font(MuesliTheme.callout())
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
            }
            .buttonStyle(.muesli(.secondary))

            Button {
                applyDraft()
            } label: {
                Text("Apply")
                    .font(MuesliTheme.font(size: 13, weight: .medium))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 28)
            }
            .buttonStyle(.muesli(.primary))
            .disabled(!context.canApply(draft: draftName))
        }
    }

    private func applyDraft() {
        if let error = context.validationMessage(for: draftName) {
            inlineErrorMessage = error
            return
        }
        guard let submission = context.resolvedSubmission(for: draftName) else { return }
        let shouldAddToPeople = addToPeople && context.addToPeopleToggleLabel(for: draftName) != nil
        onRename(submission.name, submission.personID, shouldAddToPeople)
        onDismiss()
    }

    private func applySuggestion(_ suggestion: SpeakerRenameSuggestion) {
        let trimmed = suggestion.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = context.validationMessage(for: trimmed) {
            inlineErrorMessage = error
            return
        }
        guard context.canApply(draft: trimmed) else { return }
        let sanitized = SpeakerTranscriptRewriter.sanitizeReplacementLabel(trimmed)
        let shouldAddToPeople = addToPeople
            && context.addToPeopleToggleLabel(for: draftName) != nil
            && !suggestion.isInMeeting
        onRename(sanitized, suggestion.personID, shouldAddToPeople)
        onDismiss()
    }
}
