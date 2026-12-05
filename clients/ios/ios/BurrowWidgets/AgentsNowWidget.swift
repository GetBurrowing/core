import SwiftUI
import WidgetKit

/// Agents now (task 01a21e75 device rev 5): what each agent is doing right
/// now, for the unfolded Duo. One row per agent with a running stage and a
/// sign of life in the last hour: "Brosnan · widgets · 3/5 running", each
/// opening its task in its own install. The label is the app's on-device
/// summary when it has one (`TaskSummaryCache`), else the server's cut
/// title. Medium and large only; refreshes about every 15 minutes.
struct AgentsNowWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKinds.agentsNow, intent: WidgetScopeIntent.self, provider: AgentsNowProvider()) { entry in
            AgentsNowWidgetView(entry: entry)
        }
        .configurationDisplayName("Agents now")
        .description("What each agent is working on right now, and which stage.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

/// The feed provider, with the on-device labels and a 15 minute refresh.
struct AgentsNowProvider: AppIntentTimelineProvider {
    static let refreshInterval: TimeInterval = 15 * 60
    var feed = FeedProvider()
    var summaries = TaskSummaryCache()

    func placeholder(in context: Context) -> FeedEntry { .preview }

    func snapshot(for configuration: WidgetScopeIntent, in context: Context) async -> FeedEntry {
        if context.isPreview { return .preview }
        return labelled(feed.cachedEntry(scope: configuration.widgetScope, now: Date()))
    }

    func timeline(for configuration: WidgetScopeIntent, in context: Context) async -> Timeline<FeedEntry> {
        let entry = labelled(await feed.timeline(for: configuration, in: context).entries.first ?? .preview)
        return Timeline(entries: [entry], policy: .after(entry.date.addingTimeInterval(Self.refreshInterval)))
    }

    /// Each row's cached summary, only while its title is unchanged.
    func labelled(_ entry: FeedEntry) -> FeedEntry {
        var entry = entry
        entry.agentLabels = Self.labels(for: entry, cache: summaries)
        return entry
    }

    static func labels(for entry: FeedEntry, cache: TaskSummaryCache) -> [String: String] {
        var labels: [String: String] = [:]
        for row in entry.agentRows.map(\.row) {
            if let title = row.title, let summary = cache.summary(taskID: row.taskID, title: title) { labels[row.taskID] = summary }
        }
        return labels
    }
}

struct AgentsNowWidgetView: View {
    static let title = "Agents now"
    static let empty = "No agent is working right now"
    static let unsupported = "Not on this Burrow yet"

    @Environment(\.widgetFamily) private var environmentFamily
    let entry: FeedEntry
    /// Render tests only: `widgetFamily` cannot be set from outside WidgetKit.
    var family: WidgetFamily?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(entry.link(path: "/tasks"))
        .feedBackground()
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(Self.title).font(FeedType.header).foregroundStyle(BurrowColor.onSurface.color).lineLimit(1)
            Spacer(minLength: 4)
            if let detail = entry.pinnedLabel ?? entry.updatedLine { Secondary(text: detail).lineLimit(1) }
        }
    }

    private var maxRows: Int { (family ?? environmentFamily) == .systemLarge ? 6 : 3 }

    @ViewBuilder private var content: some View {
        if !entry.signedIn {
            FeedPlaceholder(text: entry.signInLine)
        } else if entry.notLoaded {
            FeedPlaceholder(text: entry.notLoadedLine)
        } else if entry.agentsUnsupported {
            FeedPlaceholder(text: Self.unsupported)
        } else if entry.agentRows.isEmpty {
            FeedPlaceholder(text: Self.empty)
        } else {
            // Rows drop from the bottom when they do not fit (large text).
            ViewThatFits(in: .vertical) {
                ForEach((1...maxRows).reversed(), id: \.self) { n in rows(n) }
            }
        }
    }

    private func rows(_ n: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(entry.agentRows.prefix(n))) { row in
                Link(destination: row.link) { AgentNowRowView(row: row) }.staysInside("agents.row.\(row.id)")
            }
            if !entry.failures.isEmpty { FeedFailureLine(failures: entry.failures).frame(minHeight: 24, alignment: .leading) }
        }
    }
}

/// "Brosnan · widgets" with "3/5 running" on the right; the label truncates
/// first, then the install label is dropped; the progress never truncates.
struct AgentNowRowView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let row: FeedEntry.AgentNow

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
                .frame(width: 20, height: 20)
                .background(Circle().fill(BurrowColor.surfaceMuted.color))
                .accessibilityHidden(true)
            // One line: the label truncates first, then the name.
            (Text(row.row.agent).font(FeedType.rowTitle) + Text(" · \(row.label)").font(FeedType.summary))
                .foregroundStyle(BurrowColor.onSurface.color)
                .lineLimit(1)
                .privacySensitive()
            Spacer(minLength: 4)
            // "3/5 running"; just "3/5" at accessibility text sizes, so the
            // agent's name keeps the room.
            Secondary(text: typeSize.isAccessibilitySize ? row.shortProgress : row.progress).lineLimit(1).fixedSize()
                .neverTruncates("agents.progress.\(row.id)")
        }
        .frame(minHeight: 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken)
    }

    private var spoken: String {
        let install = row.installLabel.map { ", on \($0)" } ?? ""
        let stage = row.row.stage.map { ", stage \($0.position) of \($0.total), \(row.row.stageStatus)" } ?? ", \(row.row.stageStatus)"
        return "\(row.row.agent) is working on \(row.label)\(install)\(stage)"
    }
}
