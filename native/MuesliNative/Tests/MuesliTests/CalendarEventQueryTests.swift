import AppKit
import Foundation
import MuesliCore
import Testing
@testable import MuesliNativeApp

@Suite("Calendar event background queries")
@MainActor
struct CalendarEventQueryTests {
    /// A controllable synchronous query, independent of calendar accounts and permissions.
    private final class Gate: @unchecked Sendable {
        let started: AsyncStream<Void>
        let signal: AsyncStream<Void>.Continuation
        let release = DispatchSemaphore(value: 0)
        init() {
            (started, signal) = AsyncStream<Void>.makeStream()
        }
        func read() -> [UnifiedCalendarEvent] {
            #expect(!Thread.isMainThread)
            signal.yield(())
            #expect(release.wait(timeout: .now() + 10) == .success)
            return []
        }
        func waitUntilStarted() async {
            var iterator = started.makeAsyncIterator()
            _ = await iterator.next()
        }
    }

    @Test("query work runs off the main thread and returns events")
    func backgroundRead() async {
        let query = CalendarEventQuery()
        let result = await query.load {
            #expect(!Thread.isMainThread)
            return [UnifiedCalendarEvent(id: "new", title: "Meeting", startDate: .distantPast,
                                         endDate: .distantFuture, isAllDay: false, source: .eventKit)]
        }
        #expect(result?.events.map(\.id) == ["new"])
    }

    @Test("an older overlapping query cannot replace the newest result")
    func overlappingReads() async {
        let query = CalendarEventQuery()
        let gate = Gate()
        let older = Task { await query.load { gate.read() } }
        await gate.waitUntilStarted()
        let latest = await query.load {
            [UnifiedCalendarEvent(id: "latest", title: "Updated", startDate: .distantPast,
                                  endDate: .distantFuture, isAllDay: false, source: .eventKit)]
        }
        gate.release.signal()
        #expect(await older.value == nil)
        #expect(latest?.events.map(\.id) == ["latest"])
    }

    @Test("Opening the menu preserves an in-flight refresh and resolves newly published documents")
    func menuDuringCalendarChange() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = RuntimePaths(repoRoot: directory, menuIcon: nil, appIcon: nil, bundlePath: nil)
        let controller = MuesliController(runtime: runtime,
            dictationStore: DictationStore(databaseURL: directory.appendingPathComponent("test.db")),
            configStore: makeTestConfigStore(supportDirectory: directory))
        let now = Date()
        controller.updateConfig { $0.fetchInviteDocumentTitles = true }
        let document = try #require(CalendarInviteDocument.extract(text: "https://docs.google.com/document/d/test/edit").first)
        let event = UnifiedCalendarEvent(id: "fresh", title: "Fixture", startDate: now, endDate: now.addingTimeInterval(1800),
            isAllDay: false, source: .eventKit, meetingURL: URL(string: "https://meet.google.com/abc-defg-hij"), documents: [document])
        let gate = Gate()
        let change = Task {
            await controller.refreshUpcomingCalendarEvents { _, _, _, _ in
                _ = gate.read()
                return [event]
            }
        }
        await gate.waitUntilStarted()
        let cachedDoc = try #require(CalendarInviteDocument.extract(text: "https://docs.google.com/document/d/cached/edit").first)
        var cachedEvent = event
        cachedEvent.documents = [cachedDoc]
        controller.appState.upcomingCalendarEvents = [cachedEvent]
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let (release, didRelease) = AsyncStream<Void>.makeStream()
        defer { didRelease.finish() }
        let resolver = CalendarDocumentTitleResolver(fetch: { url in
            if url == cachedDoc.url {
                didStart.yield(())
                for await _ in release { break }
            }
            return "Updated title"
        })
        let menu = NSMenu()
        let status = StatusBarController(controller: controller, runtime: runtime, menu: menu, documentTitles: resolver)
        status.menuNeedsUpdate(menu)
        status.menuWillOpen(menu)
        var startedIterator = started.makeAsyncIterator()
        _ = await startedIterator.next()
        let initialItem = try #require(menu.items.first)
        let pollPublished = await controller.refreshUpcomingCalendarEvents(reusingPendingRead: true) { _, _, _, _ in
            Issue.record("A timer tick replaced the pending calendar-change read")
            return []
        }
        #expect(!pollPublished)
        gate.release.signal()
        #expect(await change.value)
        #expect(controller.appState.upcomingCalendarEvents.map(\.id) == ["fresh"])
        status.calendarEventsDidRefresh()
        let deadline = ContinuousClock.now + .seconds(3)
        while resolver.title(for: document) != "Updated title" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(resolver.title(for: document) == "Updated title")
        #expect(menu.items.first === initialItem)
        status.menuDidClose(menu)
        status.menuNeedsUpdate(menu)
        let submenu = try #require(menu.items.first { $0.title.hasPrefix("Fixture") }?.submenu)
        #expect(submenu.item(withTitle: "Updated title") != nil)
    }

    @Test("a completed result becomes stale before delayed publication")
    func delayedPublication() async throws {
        let query = CalendarEventQuery()
        let earlier = try #require(await query.load { [] })
        #expect(query.isCurrent(earlier))
        let latest = try #require(await query.load { [] })
        #expect(!query.isCurrent(earlier))
        #expect(query.isCurrent(latest))
    }

    @Test("cancelled or invalidated reads cannot publish their result", arguments: [false, true])
    func cancelledReads(invalidate: Bool) async {
        let query = CalendarEventQuery()
        let gate = Gate()
        let task = Task { await query.load { gate.read() } }
        await gate.waitUntilStarted()
        if invalidate { query.invalidate() } else { task.cancel() }
        gate.release.signal()
        #expect(await task.value == nil)
        #expect(await query.load { [] } != nil)
    }
}
