import AppIntents
import SwiftUI
import WidgetKit

// My queue (task 01a21e75 device rev 5): ONE widget in place of My tasks,
// My approvals and the approvals-and-tasks overview. It keeps My approvals'
// kind, so a placed My approvals widget becomes My queue; the other two
// kinds are gone. Small: both counts, each opening its own page. Medium and
// large: the approval rows first (Approve still takes two taps), then the
// open tasks assigned to the person, each opening its item.
//
// Colour: Approve is the only primary (orange) in a row; Reject and Cancel
// are a border outline; a count is `info` (cyan) only when live and above
// zero; failure tone is on the icon only.

struct MyQueueWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKinds.approvals, intent: ApprovalsWidgetIntent.self, provider: ApprovalsProvider()) { entry in
            MyQueueWidgetView(entry: entry)
        }
        .configurationDisplayName("My queue")
        .description("Approvals waiting on you, then your open tasks, across your Burrow installs or in one. Approve takes two taps.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

enum ApprovalsLayout {
    static let rowSpacing: CGFloat = 8
    static let buttonSpacing: CGFloat = 8
    static let padding: CGFloat = 12

    /// Approval rows: 2 medium, 4 large. Task rows fill what is left.
    static func approvalRows(_ family: WidgetFamily) -> Int { family == .systemLarge ? 4 : 2 }
    static func taskRows(_ family: WidgetFamily) -> Int { family == .systemLarge ? 6 : 3 }
}

struct MyQueueWidgetView: View {
    static let title = "My queue"
    static let empty = "Nothing in your queue"

    @Environment(\.widgetFamily) private var environmentFamily
    let entry: ApprovalsEntry
    /// Render tests only: `widgetFamily` cannot be set from outside WidgetKit.
    var family: WidgetFamily?

    /// Both counts, as the old counts widget read them (`/api/app/counts`,
    /// with its install breakdown and diagnosis); the approvals list's own
    /// count before they load.
    private var counts: CountsEntry { entry.queueCounts ?? entry.countsEntry }

    var body: some View {
        let family = family ?? environmentFamily
        if family == .systemSmall {
            VStack(spacing: 8) {
                Link(destination: counts.link(.approvals)) { QueueCountSlab(kind: .approvals, entry: counts) }
                Link(destination: counts.link(.tasks)) { QueueCountSlab(kind: .tasks, entry: counts) }
            }
            .padding(8)
            .containerBackground(BurrowColor.surface.color, for: .widget)
        } else {
            list(family)
                .padding(ApprovalsLayout.padding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .containerBackground(BurrowColor.surface.color, for: .widget)
        }
    }

    private func list(_ family: WidgetFamily) -> some View {
        VStack(alignment: .leading, spacing: ApprovalsLayout.rowSpacing) {
            QueueHeader(entry: entry, counts: counts)
            if entry.countsEntry.isMultiInstall || !entry.countsEntry.failures.isEmpty {
                InstallDetailLine(entry: entry.countsEntry, kind: .approvals).foregroundStyle(BurrowColor.muted.color)
            }
            if !entry.signedIn {
                Link(destination: entry.inboxURL) { placeholder(SlabKind.approvals.caption(for: .signedOut, fetchedAt: nil)) }
            } else if entry.rows.isEmpty && entry.tasks.isEmpty {
                Link(destination: entry.inboxURL) { placeholder(Self.empty) }
            } else {
                let approvals = Array(entry.rows.prefix(ApprovalsLayout.approvalRows(family)))
                ForEach(approvals) { row in ApprovalRowView(entry: entry, row: row, showsSummary: false) }
                if entry.slab == .stale, !approvals.isEmpty {
                    Text(SlabKind.approvals.caption(for: .stale, fetchedAt: entry.fetchedAt))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(BurrowColor.muted.color)
                }
                // Task rows drop from the bottom when they do not fit.
                let most = max(0, ApprovalsLayout.taskRows(family) - approvals.count)
                if most > 0, !entry.tasks.isEmpty {
                    ViewThatFits(in: .vertical) {
                        ForEach((0...most).reversed(), id: \.self) { n in
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(entry.tasks.prefix(n))) { task in
                                    Link(destination: task.link) { QueueTaskRow(task: task) }.staysInside("queue.task.\(task.id)")
                                }
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(BurrowColor.onSurface.color)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// "My queue" left; the install pill (pinned or one of several) and the
/// two counts right: approvals in a cyan block when live, then tasks.
struct QueueHeader: View {
    let entry: ApprovalsEntry
    let counts: CountsEntry

    var body: some View {
        HStack(spacing: 8) {
            Text(MyQueueWidgetView.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let install = entry.installName {
                // Dropped whole, never truncated (task 01a21e75 stage 7).
                ViewThatFits(in: .horizontal) {
                    Text(install)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BurrowColor.onSurface.color)
                        .lineLimit(1)
                        .fixedSize()
                        .neverTruncates("approvals.install")
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(BurrowColor.surfaceMuted.color))
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            if entry.slab != .signedOut {
                badge("\(entry.count)", live: entry.slab.usesLiveFill, id: "approvals.count")
                    .accessibilityLabel("\(entry.count) approvals")
                if let tasks = counts.counts?.tasks {
                    badge("\(tasks)", live: false, id: "tasks.count").accessibilityLabel("\(tasks) tasks")
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func badge(_ text: String, live: Bool, id: String) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .heavy))
            .monospacedDigit()
            .fixedSize()
            .neverTruncates(id)
            .foregroundStyle(live ? BurrowColor.onInfo.color : BurrowColor.onSurface.color)
            .frame(minWidth: 28, minHeight: 24)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(live ? BurrowColor.info.color : BurrowColor.surfaceMuted.color))
    }
}

/// An open task: a checklist mark, its title, and its install with several.
struct QueueTaskRow: View {
    let task: ApprovalsEntry.QueueTask

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checklist")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
                .frame(width: 20, height: 20)
                .background(Circle().fill(BurrowColor.surfaceMuted.color))
                .accessibilityHidden(true)
            Text(task.task.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
                .lineLimit(1)
                .privacySensitive()
            Spacer(minLength: 4)
            if let label = task.installLabel {
                Text(label).font(.system(size: 12)).foregroundStyle(BurrowColor.muted.color).lineLimit(1).fixedSize()
            }
        }
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
    }
}

struct ApprovalRowView: View {
    let entry: ApprovalsEntry
    let row: ApprovalsEntry.Row
    let showsSummary: Bool

    var body: some View {
        HStack(spacing: ApprovalsLayout.buttonSpacing) {
            switch row.display {
            case .confirming:
                Text("Approve \(row.approval.title)?")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(BurrowColor.onSurface.color)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Confirm makes this prompt out of date until Approving draws.
                    .invalidatableContent()
                Button(intent: ConfirmApprovalIntent(approvalID: row.id)) { Text("Confirm").burrowApproveChrome() }
                    .buttonStyle(.plain)
                Button(intent: CancelArmIntent(approvalID: row.id)) { Text("Cancel").burrowRejectChrome() }
                    .buttonStyle(.plain)
            case .failed:
                Link(destination: entry.taskURL(row)) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(BurrowColor.destructive.color)
                            .accessibilityHidden(true)
                        titleBlock(note: "Couldn't approve. Tap to open.")
                    }
                }
            default:
                Link(destination: entry.taskURL(row)) { titleBlock(note: nil) }
                trailing
            }
        }
        .frame(minHeight: SnippetMetrics.buttonHeight)
    }

    @ViewBuilder private var trailing: some View {
        switch row.display {
        case .live:
            Button(intent: ArmApprovalIntent(approvalID: row.id)) { Text("Approve").burrowApproveChrome() }
                .buttonStyle(.plain)
            // A rejection needs a note: Reject opens the task in the app.
            Link(destination: entry.taskURL(row)) { Text("Reject").burrowRejectChrome() }
        case .approving:
            // A widget cannot animate; a static symbol stands for the spinner.
            status(Image(systemName: "hourglass").foregroundStyle(BurrowColor.onSurface.color), "Approving")
        case .approved:
            status(Image(systemName: "checkmark.circle.fill").foregroundStyle(BurrowColor.onSurface.color), "Approved")
        case .alreadyHandled(let by):
            Text(IntentCopy.alreadyHandled(by: by))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        case .stale, .confirming, .failed:
            // A stale row cannot be acted on: no buttons.
            EmptyView()
        }
    }

    private func status<Icon: View>(_ icon: Icon, _ text: String) -> some View {
        HStack(spacing: 6) {
            icon.accessibilityHidden(true)
            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
        }
    }

    /// "<install> · <space>" with several installs, else the space.
    private var detailLine: String? {
        switch (row.installLabel, row.approval.spaceName) {
        case (let label?, let space?): return "\(label) · \(space)"
        case (let label?, nil): return label
        case (nil, let space): return space
        }
    }

    private func titleBlock(note: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(row.approval.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(BurrowColor.onSurface.color)
                .lineLimit(1)
            if let note {
                Text(note)
                    .font(.system(size: 13))
                    .foregroundStyle(BurrowColor.onSurface.color)
                    .lineLimit(1)
            } else if let detail = detailLine {
                // The install label is dropped whole before the space name
                // truncates (canvas 01a21e80 "All installs").
                ViewThatFits(in: .horizontal) {
                    Text(detail).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                    Text(row.approval.spaceName ?? detail).lineLimit(1)
                }
                .font(.system(size: 13))
                .foregroundStyle(BurrowColor.muted.color)
                .accessibilityLabel(detail)
            }
            if showsSummary, note == nil, let summary = row.approval.summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 13))
                    .foregroundStyle(BurrowColor.muted.color)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
