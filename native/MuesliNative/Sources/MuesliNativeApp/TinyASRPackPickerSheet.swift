import SwiftUI

/// Searchable macOS sheet over all 38 TinyASR regional packs (75 languages).
struct TinyASRPackPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let selectedPack: TinyASRPack
    let activePackID: String?
    let downloadedPackIDs: Set<String>
    let onSelect: (TinyASRPack) -> Void

    @State private var searchText = ""

    private var filteredPacks: [TinyASRPack] {
        TinyASRPackCatalog.allPacks.filter { $0.matches(query: searchText) }
    }

    private var downloadedFilteredPacks: [TinyASRPack] {
        filteredPacks.filter { downloadedPackIDs.contains($0.id) }
    }

    private var availableFilteredPacks: [TinyASRPack] {
        filteredPacks.filter { !downloadedPackIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("TinyASR Language Packs")
                        .font(MuesliTheme.title2())
                        .foregroundStyle(MuesliTheme.textPrimary)
                    Text("38 regional packs covering 75 languages. Shared helpers (~6.5 MB) download once.")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.muesli(.secondary, bordered: false))
            }
            .padding(MuesliTheme.spacing20)

            HStack(spacing: MuesliTheme.spacing8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(MuesliTheme.textSecondary)
                TextField("Search 75 languages or 38 packs", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(MuesliTheme.body())
                    .foregroundStyle(MuesliTheme.textPrimary)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(MuesliTheme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear pack search")
                }
            }
            .padding(.horizontal, MuesliTheme.spacing12)
            .padding(.vertical, MuesliTheme.spacing8)
            .background(MuesliTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(MuesliTheme.surfaceBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .padding(.horizontal, MuesliTheme.spacing20)
            .padding(.bottom, MuesliTheme.spacing12)

            Divider().background(MuesliTheme.surfaceBorder)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: MuesliTheme.spacing8) {
                    if !downloadedFilteredPacks.isEmpty {
                        sectionLabel("Downloaded (\(downloadedFilteredPacks.count))")
                        ForEach(downloadedFilteredPacks) { pack in
                            packRow(pack)
                        }
                    }

                    if !availableFilteredPacks.isEmpty {
                        sectionLabel(downloadedFilteredPacks.isEmpty
                            ? "Language Packs (\(availableFilteredPacks.count))"
                            : "More Packs (\(availableFilteredPacks.count))")
                        ForEach(availableFilteredPacks) { pack in
                            packRow(pack)
                        }
                    }

                    if filteredPacks.isEmpty {
                        Text("No language packs match “\(searchText)”.")
                            .font(MuesliTheme.body())
                            .foregroundStyle(MuesliTheme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, MuesliTheme.spacing32)
                    }
                }
                .padding(MuesliTheme.spacing20)
            }
        }
        .frame(width: 540, height: 560)
        .background(MuesliTheme.backgroundBase)
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(MuesliTheme.metadata())
            .foregroundStyle(MuesliTheme.textTertiary)
            .textCase(.uppercase)
            .padding(.top, MuesliTheme.spacing4)
            .padding(.leading, 2)
    }

    private func packRow(_ pack: TinyASRPack) -> some View {
        let isActive = activePackID == pack.id
        let isDownloaded = downloadedPackIDs.contains(pack.id)
        let isSelected = selectedPack.id == pack.id

        return Button {
            onSelect(pack)
            dismiss()
        } label: {
            HStack(alignment: .center, spacing: MuesliTheme.spacing12) {
                Image(systemName: isActive ? "checkmark.circle.fill" : (isDownloaded ? "arrow.down.circle.fill" : "arrow.down.circle"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isActive ? MuesliTheme.successText : (isDownloaded ? MuesliTheme.accentText : MuesliTheme.textTertiary))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: MuesliTheme.spacing8) {
                        Text(pack.title)
                            .font(MuesliTheme.headline())
                            .foregroundStyle(MuesliTheme.textPrimary)
                            .lineLimit(2)
                        if isSelected && !isActive {
                            Text("Selected")
                                .font(MuesliTheme.metadata())
                                .foregroundStyle(MuesliTheme.accentText)
                        }
                    }
                    Text("\(pack.id) · \(pack.estimatedSizeLabel)")
                        .font(MuesliTheme.caption())
                        .foregroundStyle(MuesliTheme.textTertiary)
                }

                Spacer(minLength: MuesliTheme.spacing8)

                if isActive {
                    Text("Active")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.successText)
                } else if isDownloaded {
                    Text("Downloaded")
                        .font(MuesliTheme.metadata())
                        .foregroundStyle(MuesliTheme.textSecondary)
                }
            }
            .padding(MuesliTheme.spacing12)
            .background(isSelected ? MuesliTheme.surfacePrimary : MuesliTheme.backgroundRaised)
            .clipShape(RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall))
            .overlay(
                RoundedRectangle(cornerRadius: MuesliTheme.cornerSmall)
                    .strokeBorder(isActive ? MuesliTheme.accent.opacity(0.5) : MuesliTheme.surfaceBorder, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
