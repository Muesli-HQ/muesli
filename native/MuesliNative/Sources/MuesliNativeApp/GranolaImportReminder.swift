import Foundation
import MuesliCore

/// Local-only persistence and delivery policy for the 24-hour Granola import reminder.
/// Only schedules or delivers when Granola is detected on this Mac.
enum GranolaImportReminder {
    static let defaultDelay: TimeInterval = 24 * 60 * 60
    static let promptID = "granola-import-reminder"
    static let notificationTitle = "Import from Granola"
    static let notificationSubtitle = "Hey, do you want to import your Granola meetings?"
    static let notificationActionLabel = "Import"

    struct Schedule: Codable, Equatable, Sendable {
        let scheduledAt: Date
        let dueAt: Date
    }

    enum DeliveryDecision: Equatable, Sendable {
        case none
        case wait(TimeInterval)
        case deliver
        case clearUnavailable
    }

    static var defaultFileURL: URL {
        AppIdentity.supportDirectoryURL.appendingPathComponent("granola-import-reminder.json")
    }

    static func makeSchedule(now: Date = Date(), delay: TimeInterval = defaultDelay) -> Schedule {
        Schedule(scheduledAt: now, dueAt: now.addingTimeInterval(delay))
    }

    static func decision(
        for schedule: Schedule?,
        now: Date = Date(),
        granolaDetected: Bool,
        onboardingCompleted: Bool,
        canPresentNow: Bool
    ) -> DeliveryDecision {
        guard let schedule else { return .none }
        guard granolaDetected else { return .clearUnavailable }

        let remaining = schedule.dueAt.timeIntervalSince(now)
        if !onboardingCompleted {
            return .wait(max(60, remaining))
        }
        if remaining > 0 {
            return .wait(remaining)
        }
        if !canPresentNow {
            return .wait(30)
        }
        return .deliver
    }

    static func save(_ schedule: Schedule, to fileURL: URL = defaultFileURL) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(schedule)
            try data.write(to: fileURL, options: [.atomic])
        } catch {
            fputs("[muesli-native] failed to save Granola import reminder: \(error)\n", stderr)
        }
    }

    static func load(from fileURL: URL = defaultFileURL) -> Schedule? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let schedule = try? decoder.decode(Schedule.self, from: data) else {
            clear(at: fileURL)
            return nil
        }
        return schedule
    }

    static func clear(at fileURL: URL = defaultFileURL) {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
