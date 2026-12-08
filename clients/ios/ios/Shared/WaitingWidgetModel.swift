import Foundation

/// Every string the Waiting on you widget and its Lock Screen accessories
/// draw or speak (task 01a23870 stage 3; canvas 01a23874 rev 3). The views
/// only lay these out, so the copy, the never-zero rules and the redaction
/// decisions are tested here, in AppTests, rather than read off pixels.
struct WaitingWidgetModel {
    static let title = "Waiting on you"
    static let empty = "Nothing waiting on you"

    let entry: FeedEntry
    let summary: FeedEntry.WaitingSummary

    init(entry: FeedEntry) {
        self.entry = entry
        self.summary = entry.waitingSummary
    }

    /// What fills the widget under the header.
    enum Body: Equatable {
        case placeholder(String)
        case nothingWaiting
        /// Rows (possibly none) with the failure line under them.
        case rows
    }

    var body: Body {
        if !entry.signedIn { return .placeholder(entry.signInLine) }
        if entry.notLoaded { return .placeholder(entry.notLoadedLine) }
        if let line = summary.couldNotRefreshLine { return .placeholder(line) }
        if summary.nothingWaiting { return .nothingWaiting }
        return .rows
    }

    /// The 28pt count: drawn only when it is a fact and not zero. Never a 0
    /// beside a dash (`WaitingSummary.total` is nil then).
    var count: Int? {
        guard entry.signedIn, !entry.notLoaded, let total = summary.total, total > 0 else { return nil }
        return total
    }

    /// The header's second line, best first, each shown whole or dropped
    /// whole: "<install> only", else the breakdown, else "Updated 2h ago".
    /// Never "3 installs": it tells nothing apart (canvas, larger text).
    var headerDetail: [String] {
        guard entry.signedIn, !entry.notLoaded, summary.couldNotRefreshLine == nil else { return [] }
        var lines: [String] = []
        if let pinned = entry.pinnedLabel {
            lines.append(pinned)
        } else if let breakdown = summary.breakdown {
            lines.append(breakdown)
        }
        if let updated = entry.updatedLine { lines.append(updated) }
        return lines
    }

    /// The header's second line when only one row fits (larger text): the
    /// per-install breakdown is dropped whole first (canvas 01a23874, Larger
    /// text); "<install> only" and "Updated 2h ago" stay.
    var headerDetailOneRow: [String] {
        guard let breakdown = summary.breakdown else { return headerDetail }
        return headerDetail.filter { $0 != breakdown }
    }

    /// "Waiting on you, 4: one 4, two 0, Lab 0." An unknown count is read as
    /// not counted; "Nothing waiting on you" is spoken only when drawn.
    var headerAccessibility: String {
        var line = Self.title
        if let count { line += ", \(count)" }
        if let spoken = summary.spokenBreakdown { line += ": \(spoken)" }
        if let pinned = entry.pinnedLabel { line += ", \(pinned)" }
        line += "."
        if body == .nothingWaiting { line += " \(Self.empty)." }
        return line
    }

    /// "Can't reach Lab", "Signed out of Lab", "Some items on two weren't
    /// counted": two share one line joined by " · ", the second dropped
    /// whole when it does not fit (`InstallFailure.line`).
    var failures: [InstallFailure] {
        let partial = summary.partialLines.map { InstallFailure(text: $0, unreachable: false) }
        return entry.failures + partial
    }

    // MARK: Rows

    struct Row: Equatable, Identifiable {
        let id: String
        let link: URL
        /// "Plan to approve", or a mention's agent name.
        let line1: String
        /// Line 1 is kind words: never truncated, never redacted.
        let line1IsKind: Bool
        /// The task title (approvals) or the one-line summary (mentions):
        /// truncates first, always redacted when locked.
        let line2: String
        /// Only with several installs signed in.
        let installLabel: String?
        /// A host label: redacted when locked like a title (it can name a
        /// client), and protected on line 1 (it is what tells the installs
        /// apart), so the agent name truncates before it.
        let installLabelIsHost: Bool
        /// "3h", or "Updated 2h ago" when nothing is fresh. Never truncates.
        let time: String
        /// "Plan to approve, on one, 3 hours ago: <title>".
        let accessibility: String

        /// Rectangular accessory line 2, unlocked: "Plan to approve · one · 3h".
        var accessoryLine: String { [line1, installLabel, time].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }
        /// The same with the install dropped whole: "Plan to approve · 3h".
        var accessoryLineShort: String { [line1, time].filter { !$0.isEmpty }.joined(separator: " · ") }
    }

    var rows: [Row] {
        entry.waitingRows.map { waiting in
            let feedRow = waiting.row
            let kind = feedRow.rowKind.words
            let line1 = kind ?? feedRow.asker ?? "An agent"
            let line2 = kind != nil ? (feedRow.title ?? feedRow.summary) : feedRow.summary
            let time = entry.updatedLine ?? FeedEntry.shortAgo(feedRow.date, now: entry.date)
            let install = waiting.installLabel.map { ", on \($0)" } ?? ""
            let when = feedRow.date.map { ", \(CountsEntry.agoSpoken($0, now: entry.date))" } ?? ""
            return Row(
                id: waiting.id, link: waiting.link, line1: line1, line1IsKind: kind != nil, line2: line2, installLabel: waiting.installLabel,
                installLabelIsHost: waiting.hostLabeled, time: time, accessibility: "\(line1)\(install)\(when): \(line2)")
        }
    }

    // MARK: Lock Screen accessories

    /// Circular: the count only. No mention glyph: the count now includes
    /// plans, so "someone tagged you" is no longer true. A dash when the
    /// count is not a fact.
    var circularText: String {
        guard entry.signedIn, !entry.notLoaded, let total = summary.total else { return "—" }
        return "\(total)"
    }

    /// The circular accessory's glyph: none (canvas 01a23874, revised from
    /// 01a21e75's mention glyph).
    var circularGlyph: String? { nil }

    var circularAccessibility: String {
        guard entry.signedIn, !entry.notLoaded, let total = summary.total else { return "\(Self.title), not counted" }
        return "\(Self.title), \(total)"
    }

    /// Rectangular line 1: "Waiting on you · 4".
    var rectangularTitle: String { count.map { "\(Self.title) · \($0)" } ?? Self.title }

    /// Rectangular line 2 when there is no row to show.
    var rectangularStatus: String? {
        switch body {
        case .placeholder(let text): return text
        case .nothingWaiting: return Self.empty
        case .rows: return rows.isEmpty ? InstallFailure.line(failures).first : nil
        }
    }
}
