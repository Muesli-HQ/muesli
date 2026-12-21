import AppKit
import SwiftUI
import Foundation
import Testing
import MuesliCore
@testable import MuesliNativeApp

@Suite("Calendar menu actions")
@MainActor
struct CalendarMenuActionTests {
    @Test func actionAvailabilityDocumentsAndOccurrenceMetadata() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil)
        let controller = MuesliController(runtime: runtime,
            dictationStore: DictationStore(databaseURL: directory.appendingPathComponent("test.db")),
            configStore: makeTestConfigStore(supportDirectory: directory))
        let titleResolver = CalendarDocumentTitleResolver(fetch: { _ in "Quarterly plan" })
        let menu = NSMenu()
        let status = StatusBarController(controller: controller, runtime: runtime, menu: menu, documentTitles: titleResolver)
        let now = Date()
        var event = UnifiedCalendarEvent(id: "fixture", title: "Design review", startDate: now,
                                         endDate: now.addingTimeInterval(1800), isAllDay: false, source: .eventKit,
                                         meetingURL: URL(string: "https://meet.google.com/abc-defg-hij"))
        event.documents = CalendarInviteDocument.extract(attachments: [["fileUrl": "https://example.com/brief", "title": "Design brief"]])
        let actions = status.meetingActions(event)
        #expect(actions.items.map(\.title) == ["Join", "Join & Record", "Record Only", "Design brief", "Hide from muesli"])
        let payload = try #require(actions.items[1].representedObject as? CalendarMenuMeetingPayload)
        #expect(payload.calendarOccurrence == event.resolvedCalendarOccurrence)
        #expect(payload.endDate == event.endDate)
        #expect(actions.items[3].image != nil)
        #expect(actions.items[3].representedObject as? URL == event.documents.first?.url)
        var genericEvent = event
        genericEvent.documents = CalendarInviteDocument.extract(text: "<a href='https://docs.google.com/spreadsheets/d/fixture/edit'>Google Sheet</a> https://tel.meet/fixture https://support.google.com/meet/answer/1")
        // Showing a local invite link alone must not contact its provider.
        controller.appState.upcomingCalendarEvents = [genericEvent]
        status.menuNeedsUpdate(menu)
        status.menuWillOpen(menu)
        status.calendarEventsDidRefresh()
        await Task.yield()
        let document = try #require(genericEvent.documents.first)
        #expect(titleResolver.title(for: document) == document.title)
        status.menuDidClose(menu)
        controller.updateConfig { $0.fetchInviteDocumentTitles = true }
        #expect(await titleResolver.resolve(genericEvent.documents))
        #expect(status.meetingActions(genericEvent).items.map(\.title) == ["Join", "Join & Record", "Record Only", "Quarterly plan", "Hide from muesli"])
        let record = actions.items[1]
        let recordOnly = actions.items[2]
        controller.appState.isMeetingStarting = true
        actions.update()
        #expect(!record.isEnabled && !recordOnly.isEnabled)
        controller.appState.isMeetingStarting = false
        actions.update()
        #expect(record.isEnabled && recordOnly.isEnabled)
        event.meetingURL = nil
        #expect(status.meetingActions(event).items.map(\.title) == ["Record Only", "Design brief", "Hide from muesli"])
        controller.updateConfig { $0.showInviteDocuments = false }
        #expect(!status.meetingActions(event).items.contains { $0.title == "Design brief" })
        controller.updateConfig { $0.showInviteDocuments = true }
        controller.appState.upcomingCalendarEvents = [genericEvent]
        status.menuNeedsUpdate(menu)
        let header = try #require(menu.item(withTitle: "Current meeting")?.attributedTitle)
        let row = try #require(menu.items.first { $0.title.hasPrefix(genericEvent.title) })
        let styledRow = try #require(row.attributedTitle)
        #expect(header.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == AppFonts.medium(11))
        #expect(styledRow.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == AppFonts.medium(13))
        #expect(styledRow.attribute(.font, at: styledRow.length - 1, effectiveRange: nil) as? NSFont == AppFonts.regular(11))
        let featured = try #require(row.submenu)
        let expected = ["Join", "Join & Record", "Record Only", "Quarterly plan", "Hide from muesli"]
        #expect(featured.items.map(\.title) == expected)
        #expect(menu.items.allSatisfy { !expected.contains($0.title) })
        // Plain item titles inherit this font, including after a provider title update.
        #expect(featured.font == AppFonts.medium(13))
        let featuredDocument = try #require(featured.item(withTitle: "Quarterly plan"))
        #expect(featuredDocument.image != nil)
        #expect(featuredDocument.indentationLevel == 0)
        let url = try #require(genericEvent.meetingURL)
        let occurrence = genericEvent.resolvedCalendarOccurrence
        controller.openMeetingLink(url, occurrence: occurrence, endDate: genericEvent.endDate, open: { _ in false })
        #expect(controller.joinedCalendarOccurrenceKey == nil)
        controller.openMeetingLink(url, occurrence: occurrence, endDate: genericEvent.endDate, open: { _ in true })
        #expect(status.meetingActions(genericEvent).items.map(\.title) ==
                ["Reopen Meeting Link", "Start Recording", "Quarterly plan", "Hide from muesli"])
        controller.appState.isMeetingStarting = true
        #expect(status.meetingActions(genericEvent).items.map(\.title) ==
                ["Reopen Meeting Link", "Quarterly plan", "Hide from muesli"])
        controller.appState.isMeetingStarting = false
        // Opt-in native visual fixture: never starts the controller, queries calendars,
        // opens conference URLs, or records audio. Snapshot only this process's views.
        if let output = ProcessInfo.processInfo.environment["MUESLI_MENU_SNAPSHOT_DIR"] {
            try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
            controller.updateConfig { $0.showInviteDocuments = true; $0.calendarMeetingLinksOnly = false }
            event.meetingURL = URL(string: "https://meet.google.com/abc-defg-hij")
            let later = UnifiedCalendarEvent(id: "later", title: "Planning", startDate: now.addingTimeInterval(3600),
                endDate: now.addingTimeInterval(5400), isAllDay: false, source: .eventKit,
                meetingURL: event.meetingURL, documents: event.documents)
            controller.appState.upcomingCalendarEvents = [event, later]
            status.menuNeedsUpdate(menu)
            menu.delegate = nil
            captureMenu(menu, output: output, prefix: "menu")
            captureMenu(status.meetingActions(later), output: output, prefix: "agenda-submenu")
            controller.appState.selectedSettingsPane = .appearance
            let view = NSHostingView(rootView: SettingsView(appState: controller.appState, controller: controller))
            view.frame = NSRect(x: 0, y: 0, width: 1000, height: 1200)
            view.layoutSubtreeIfNeeded()
            snapshot(view, path: output + "/appearance.png")
            view.frame = NSRect(x: 0, y: 0, width: 520, height: 1800)
            view.layoutSubtreeIfNeeded()
            snapshot(view, path: output + "/appearance-narrow.png")
        }
    }
}

@MainActor
private func snapshot(_ view: NSView, path: String) {
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}

@MainActor
private func captureMenu(_ menu: NSMenu, output: String, prefix: String) {
    let timer = Timer(timeInterval: 0.5, repeats: false) { _ in
        MainActor.assumeIsolated {
            for (index, window) in NSApplication.shared.windows.filter({ $0.isVisible && $0.frame.height > 100 }).enumerated() {
                if let view = window.contentView { snapshot(view, path: output + "/\(prefix)-\(index).png") }
            }
            menu.cancelTracking()
        }
    }
    RunLoop.main.add(timer, forMode: .common)
    menu.popUp(positioning: nil, at: NSPoint(x: 300, y: 700), in: nil)
}
