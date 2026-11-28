import CryptoKit
import Foundation

/// Agents now's on-device task summaries (device rev 5), in the App Group:
/// the app writes them (`TaskSummarizer`), the widget reads them. Keyed by
/// task id, each with a hash of the title it summarised, so a renamed task
/// reads as a miss and falls back to the server's label until the app
/// summarises it again. Holds 2 to 4 word labels, never a title or a
/// description; nothing here logs.
struct TaskSummaryCache {
    private static let key = "burrow.agents.summaries.v1"
    /// Entries kept; the oldest go first.
    static let limit = 64

    let defaults: UserDefaults

    init(defaults: UserDefaults? = UserDefaults(suiteName: InstallStore.appGroup)) {
        self.defaults = defaults ?? .standard
    }

    struct Entry: Codable, Equatable {
        let titleHash: String
        let summary: String
        let at: Date
    }

    static func hash(_ title: String) -> String {
        SHA256.hash(data: Data(title.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The summary for `taskID`, only while its title is unchanged.
    func summary(taskID: String, title: String) -> String? {
        guard let entry = all()[taskID], entry.titleHash == Self.hash(title) else { return nil }
        return entry.summary
    }

    func store(_ summary: String, taskID: String, title: String, now: Date = Date()) {
        var entries = all()
        entries[taskID] = Entry(titleHash: Self.hash(title), summary: summary, at: now)
        if entries.count > Self.limit {
            for (id, _) in entries.sorted(by: { $0.value.at < $1.value.at }).prefix(entries.count - Self.limit) {
                entries.removeValue(forKey: id)
            }
        }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.key) }
    }

    func all() -> [String: Entry] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }
}
