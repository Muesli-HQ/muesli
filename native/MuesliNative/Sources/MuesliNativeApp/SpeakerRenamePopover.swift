import SwiftUI

struct SpeakerRenameSuggestion: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let displayName: String
    let subtitle: String?
    let personID: String?

    init(
        id: String? = nil,
        displayName: String,
        subtitle: String? = nil,
        personID: String? = nil
    ) {
        self.id = id ?? personID ?? "\(displayName)|\(subtitle ?? "")"
        self.displayName = displayName
        self.subtitle = subtitle
        self.personID = personID
    }
}

struct SpeakerRenameContext: Equatable, Sendable {
    let currentLabel: String
    let provenanceLabel: String?
    let fallbackLabel: String?
    let canReject: Bool
    let suggestedParticipants: [SpeakerRenameSuggestion]

    init(
        currentLabel: String,
        provenanceLabel: String? = nil,
        fallbackLabel: String? = nil,
        canReject: Bool = false,
        suggestedParticipants: [SpeakerRenameSuggestion] = []
    ) {
        self.currentLabel = currentLabel
        self.provenanceLabel = provenanceLabel
        self.fallbackLabel = fallbackLabel
        self.canReject = canReject
        self.suggestedParticipants = suggestedParticipants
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

    func canApply(draft: String) -> Bool {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed != trimmedCurrentLabel
    }

    func resolvedSubmission(for draft: String) -> (name: String, personID: String?)? {
        guard canApply(draft: draft) else { return nil }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let exactMatches = suggestedParticipants.filter {
            $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                .localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }
        let matchedPersonID = exactMatches.count == 1 ? exactMatches[0].personID : nil
        return (trimmed, matchedPersonID)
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
    let onRename: (String, String?) -> Void
    let onReject: (() -> Void)?
    let onDismiss: () -> Void

    @State private var draftName: String
    @FocusState private var isFieldFocused: Bool

    init(
        context: SpeakerRenameContext,
        onRename: @escaping (String, String?) -> Void,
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
                            isFieldFocused ? MuesliTheme.accentText : MuesliTheme.surfaceBorder,
                            lineWidth: isFieldFocused ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("Speaker name")

            if !filteredSuggestions.isEmpty {
                suggestionsSection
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
                        .foregroundStyle(MuesliTheme.textPrimary)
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
            }
            .padding(.horizontal, MuesliTheme.spacing8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        }
        .buttonStyle(.muesli(.quiet, compresses: false))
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
        guard let submission = context.resolvedSubmission(for: draftName) else { return }
        onRename(submission.name, submission.personID)
        onDismiss()
    }

    private func applySuggestion(_ suggestion: SpeakerRenameSuggestion) {
        let trimmed = suggestion.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onRename(trimmed, suggestion.personID)
        onDismiss()
    }
}
