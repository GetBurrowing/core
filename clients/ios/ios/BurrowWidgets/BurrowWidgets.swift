import SwiftUI
import WidgetKit

// Home Screen count widgets (canvas 01a10887, "Widgets"). My tasks, My
// approvals and the approvals-and-tasks overview were folded into ONE
// widget, My queue (MyQueueWidget.swift), in device rev 5; what is left
// here are the count parts it draws.

/// One count in My queue's small size: the label, then the numeral on a
/// slab, info (cyan) fill ONLY when live, opening its own page.
struct QueueCountSlab: View {
    let kind: SlabKind
    let entry: CountsEntry

    var body: some View {
        let state = entry.state(kind)
        VStack(alignment: .leading, spacing: 0) {
            Text(kind.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if state == .signedOut {
                Image(systemName: "person.crop.circle.badge.exclamationmark").font(.system(size: 18, weight: .semibold))
            } else {
                Text(entry.count(kind).map(String.init) ?? "-")
                    .font(.system(size: 30, weight: .heavy))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .neverTruncates("queue.count.\(kind.title)")
            }
        }
        .padding(.vertical, 6)
        .foregroundColor(state.usesLiveFill ? BurrowColor.onInfo.color : BurrowColor.onSurface.color)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            ContainerRelativeShape().fill(state.usesLiveFill ? BurrowColor.info.color : BurrowColor.surfaceMuted.color)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(kind.title), \(entry.caption(kind))")
        .accessibilityValue(entry.spokenBreakdown(kind) ?? "")
    }
}

/// The All installs line under a count (canvas 01a21e80 "All installs"): a
/// failure line when an install failed or is signed out, else the pinned
/// marker, else the breakdown ("Alpha 5 · Lab 2"), or "2 installs" when it
/// is compact or the breakdown does not fit. Every variant is dropped WHOLE,
/// never truncated. Secondary type, never error red.
struct InstallDetailLine: View {
    let entry: CountsEntry
    let kind: SlabKind
    var compact = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(candidates.enumerated()), id: \.offset) { _, line in
                line.lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            Color.clear.frame(width: 0, height: 0)
        }
        .font(.system(size: 12))
        .opacity(0.8)
    }

    private var candidates: [Text] {
        let failures = entry.failures
        if !failures.isEmpty {
            let glyph = failures.first?.unreachable == true ? Text(Image(systemName: "icloud.slash")) + Text(" ") : Text("")
            return InstallFailure.line(failures).map { glyph + Text($0) }
        }
        if let pinned = entry.pinnedLabel { return [Text(pinned)] }
        var lines: [Text] = []
        if !compact, let breakdown = entry.breakdown(kind) { lines.append(Text(breakdown)) }
        if let count = entry.installCountLine { lines.append(Text(count)) }
        return lines
    }
}
