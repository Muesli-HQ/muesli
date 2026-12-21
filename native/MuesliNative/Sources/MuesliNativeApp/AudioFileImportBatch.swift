import Foundation

/// Process one recording at a time so imports share the transcription runtime
/// without keeping multiple decoded recordings or transcripts in memory.
struct AudioFileImportBatch {
    struct Item {
        let id = UUID()
        let url: URL
        let number: Int
        let total: Int

        var title: String {
            let filename = url.deletingPathExtension().lastPathComponent
            return filename.isEmpty ? "Imported Recording" : filename
        }

        func progressLabel(_ stage: String) -> String {
            total > 1 ? "\(number) of \(total) · \(stage)" : stage
        }
    }

    private(set) var meetingIDs: [Int64] = []
    private var failures: [(filename: String, message: String)] = []

    var failureMessage: String? {
        guard let first = failures.first else { return nil }
        let total = meetingIDs.count + failures.count
        if total == 1 { return first.message }
        var lines = ["Imported \(meetingIDs.count) of \(total) files."]
        for failure in failures.prefix(5) {
            lines.append("\(failure.filename) — \(failure.message)")
        }
        if failures.count > 5 { lines.append("And \(failures.count - 5) more.") }
        return lines.joined(separator: "\n")
    }

    @MainActor
    static func run(_ urls: [URL], importFile: (Item) async throws -> Int64) async -> Self {
        var result = Self()
        for (index, url) in urls.enumerated() {
            guard !Task.isCancelled else { break }
            let item = Item(url: url, number: index + 1, total: urls.count)
            do {
                let meetingID = try await importFile(item)
                result.meetingIDs.append(meetingID)
            } catch is CancellationError {
                break
            } catch {
                guard !Task.isCancelled else { break }
                result.failures.append((url.lastPathComponent, error.localizedDescription))
            }
        }
        return result
    }
}
