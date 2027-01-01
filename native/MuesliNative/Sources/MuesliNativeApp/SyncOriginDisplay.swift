import SwiftUI
import MuesliCore

enum SyncOriginDisplay {
    static let iOSSource = "ios"
    static let iOSBadgeLabel = "iOS"
    static let iOSBadgeHelp = "Synced from muesli for iOS"

    static func badgeLabel(forDictationSource source: String) -> String? {
        source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == iOSSource
            ? iOSBadgeLabel
            : nil
    }

    static func badgeLabel(forMeetingSource source: MeetingSource) -> String? {
        source == .granolaImport ? "Imported from Granola" : (source == .iOS ? iOSBadgeLabel : nil)
    }

    static func help(forMeetingSource source: MeetingSource) -> String {
        source == .granolaImport ? "Imported from a Granola CSV. Date is document creation time; duration and audio are unavailable." : iOSBadgeHelp
    }
}

extension RecordOriginFilter {
    var label: String {
        switch self {
        case .all: return "All"
        case .thisMac: return "This Mac"
        case .fromIPhone: return "From iPhone"
        }
    }
}

struct RecordOriginPicker: View {
    @Binding var selection: RecordOriginFilter

    var body: some View {
        Picker("Record source", selection: $selection) {
            ForEach(RecordOriginFilter.allCases, id: \.self) { origin in
                Text(origin.label).tag(origin)
            }
        }
        .pickerStyle(.segmented)
        .tint(MuesliTheme.accent)
        .labelsHidden()
        // The segmented control's intrinsic width is wider than a hardcoded frame, and the extra
        // width bleeds out of it — which pushed the filter row past the page's leading padding.
        .fixedSize()
        .help("Filter by the device where the recording was created")
        .accessibilityLabel("Record source")
    }
}

struct SyncOriginBadge: View {
    let label: String
    var help: String = SyncOriginDisplay.iOSBadgeHelp

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(MuesliTheme.accentText)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(MuesliTheme.accentSubtle)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .help(help)
            .accessibilityLabel(help)
    }
}
