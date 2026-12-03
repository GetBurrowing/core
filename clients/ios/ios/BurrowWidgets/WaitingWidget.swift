import SwiftUI
import WidgetKit

/// Waiting on you (task 01a21e75 stage 4; task 01a23870 stage 3, canvas
/// 01a23874 rev 3): everything blocked on the person, plans, reviews and
/// sign-offs first, then agent mentions. One number and at most two rows;
/// a row's line 1 says what it is ("Plan to approve") or who is asking, and
/// it opens its item in its own install. No orange, no colour per kind, and
/// never a 0 the widget did not count. Every string comes from
/// `WaitingWidgetModel`.
struct WaitingWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKinds.waiting, intent: WidgetScopeIntent.self, provider: FeedProvider()) { entry in
            WaitingWidgetView(entry: entry)
        }
        .configurationDisplayName("Waiting on you")
        .description("Plans, reviews and sign-offs waiting on you, and agents waiting for your answer.")
        .supportedFamilies([.systemMedium, .accessoryCircular, .accessoryRectangular])
        .contentMarginsDisabled()
    }
}

struct WaitingWidgetView: View {
    @Environment(\.widgetFamily) private var environmentFamily
    let entry: FeedEntry
    /// Render tests only: `widgetFamily` cannot be set from outside WidgetKit.
    var family: WidgetFamily?

    var body: some View {
        switch family ?? environmentFamily {
        case .accessoryCircular:
            WaitingCircular(model: WaitingWidgetModel(entry: entry))
                .widgetURL(entry.link(path: "/inbox"))
                .containerBackground(for: .widget) { AccessoryWidgetBackground() }
        case .accessoryRectangular:
            WaitingRectangular(model: WaitingWidgetModel(entry: entry))
                .widgetURL(entry.link(path: "/inbox"))
                .containerBackground(for: .widget) { Color.clear }
        default:
            WaitingMedium(entry: entry)
                .padding(16)
                .widgetURL(entry.link(path: "/inbox"))
                .feedBackground()
        }
    }
}

struct WaitingMedium: View {
    static let title = WaitingWidgetModel.title
    static let empty = WaitingWidgetModel.empty
    let entry: FeedEntry

    var body: some View {
        let model = WaitingWidgetModel(entry: entry)
        VStack(alignment: .leading, spacing: 6) {
            switch model.body {
            case .placeholder(let text):
                header(model, model.headerDetail)
                FeedPlaceholder(text: text)
            case .nothingWaiting:
                header(model, model.headerDetail)
                FeedPlaceholder(text: Self.empty)
            case .rows:
                // Two rows, then one when two do not fit; the count says the
                // rest, so there is no "+N more". When only one row fits
                // (larger text), the per-install breakdown is dropped whole
                // first (canvas 01a23874, Larger text).
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 6) {
                        header(model, model.headerDetail)
                        rows(model, 2)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        header(model, model.headerDetailOneRow)
                        rows(model, 1)
                    }
                    // Not even one row fits (the largest text sizes): the
                    // header and count alone, never clipped.
                    header(model, model.headerDetailOneRow)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func header(_ model: WaitingWidgetModel, _ detail: [String]) -> some View {
        FeedHeader(
            title: Self.title, entry: entry, section: .waiting, count: model.count, detailLines: detail,
            spokenOverride: model.headerAccessibility, probedDetail: model.summary.breakdown)
    }

    /// `n` rows; a failure line replaces the last one (or stands alone when
    /// nothing is listed).
    private func rows(_ model: WaitingWidgetModel, _ n: Int) -> some View {
        let all = model.rows
        let failures = model.failures
        let failing = !failures.isEmpty && (n > 1 || all.isEmpty)
        let shown = Array(all.prefix(failing ? max(0, n - 1) : n))
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(shown) { row in
                Link(destination: row.link) { WaitingRowView(row: row) }
            }
            if failing { FeedFailureLine(failures: failures).privacySensitive(model.entry.hasHostLabels) }
        }
    }
}

struct WaitingRowView: View {
    let row: WaitingWidgetModel.Row

    /// Line 1 in the row's strongest type. Kind words never truncate and
    /// are never redacted ("Plan to approve" reveals nothing); an agent's
    /// name is redacted when locked.
    @ViewBuilder private func line1(truncating: Bool) -> some View {
        let text = Text(row.line1).font(FeedType.rowTitle).foregroundStyle(BurrowColor.onSurface.color)
        if row.line1IsKind {
            text.lineLimit(1).fixedSize().neverTruncates("waiting.row.kind").staysInside("waiting.row.\(row.id).kind")
        } else if truncating {
            text.lineLimit(1).privacySensitive()
        } else {
            text.lineLimit(1).fixedSize().privacySensitive().neverTruncates("waiting.row.name.withInstall")
        }
    }

    private func installText(_ text: String) -> some View {
        Secondary(text: text).lineLimit(1).fixedSize().privacySensitive(row.installLabelIsHost).staysInside("waiting.row.\(row.id).install")
    }

    private var time: some View {
        Secondary(text: row.time).lineLimit(1).fixedSize().neverTruncates("waiting.row.time")
    }

    /// Line 2 truncates first. Its ideal width is zero so it never decides
    /// which line 1 fits.
    private func line2(prefix: String? = nil) -> some View {
        HStack(spacing: 0) {
            if let prefix {
                Secondary(text: "\(prefix) · ", font: FeedType.summary).lineLimit(1).fixedSize().privacySensitive(row.installLabelIsHost)
            }
            Secondary(text: row.line2, font: FeedType.summary).lineLimit(1).privacySensitive().staysInside("waiting.row.\(row.id).title")
        }
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        // Truncation order (canvas 01a23874 Rules): line 2 first; then the
        // install label, dropped whole, unless it is a host label telling
        // same-name installs apart (protected); then an agent name. Kind
        // words and the time never truncate. Last resort for a protected
        // label: it moves to the start of line 2.
        ViewThatFits(in: .horizontal) {
            if let label = row.installLabel {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        line1(truncating: false)
                        Spacer(minLength: 4)
                        HStack(spacing: 3) {
                            installText(label)
                            Secondary(text: "·").lineLimit(1).fixedSize()
                            time
                        }
                    }
                    line2()
                }
                if row.installLabelIsHost {
                    if !row.line1IsKind {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                line1(truncating: true)
                                Spacer(minLength: 4)
                                HStack(spacing: 3) {
                                    installText(label).neverTruncates("waiting.row.install.protected")
                                    Secondary(text: "·").lineLimit(1).fixedSize()
                                    time
                                }
                            }
                            line2()
                        }
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            line1(truncating: true)
                            Spacer(minLength: 4)
                            time
                        }
                        line2(prefix: label)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    line1(truncating: true)
                    Spacer(minLength: 4)
                    time
                }
                line2()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.accessibility)
    }
}

/// Lock Screen circular: the count only, no glyph (canvas 01a23874).
struct WaitingCircular: View {
    let model: WaitingWidgetModel

    var body: some View {
        Text(model.circularText)
            .font(.title2.weight(.semibold).monospacedDigit())
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .accessibilityLabel(model.circularAccessibility)
    }
}

/// Lock Screen rectangular: "Waiting on you · 4" / "Plan to approve · 3h" /
/// the title (redacted when locked). Kind words never truncate (canvas
/// 01a23874): the install is dropped whole first, then the time, then the
/// title line. On iPhone 17 the accessory is 162x72 with 148x60 of content
/// (measured on the iOS 27.2 Lock Screen, task 01a23870 stage 4).
struct WaitingRectangular: View {
    let model: WaitingWidgetModel

    /// Past this size "Review requested" cannot fit 148pt whole, so the
    /// accessory's type stops growing here rather than cut the kind words.
    static let largestType = DynamicTypeSize.xLarge

    var body: some View {
        ViewThatFits(in: .vertical) {
            if let row = model.rows.first {
                VStack(alignment: .leading, spacing: 0) {
                    title
                    kindLine(row)
                    Text(row.line2).lineLimit(1).privacySensitive().staysInside("waiting.rect.title")
                }
                VStack(alignment: .leading, spacing: 0) {
                    title
                    kindLine(row)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    title
                    if let status = model.rectangularStatus { Text(status).lineLimit(2) }
                }
            }
            title
        }
        .font(.subheadline)
        .dynamicTypeSize(...Self.largestType)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([model.headerAccessibility, model.rows.first?.accessibility].compactMap { $0 }.joined(separator: " "))
    }

    /// "Waiting on you · 4": the title truncates before the count.
    private var title: some View {
        HStack(spacing: 0) {
            Text(WaitingWidgetModel.title).lineLimit(1)
            if let count = model.count {
                Text(" · \(count)").lineLimit(1).fixedSize().neverTruncates("waiting.rect.count")
            }
        }
        .font(.headline)
    }

    /// Kind words whole, or an agent name (which may truncate, redacted).
    @ViewBuilder private func line1(_ row: WaitingWidgetModel.Row) -> some View {
        if row.line1IsKind {
            Text(row.line1).lineLimit(1).fixedSize().neverTruncates("waiting.rect.kind").staysInside("waiting.rect.kind")
        } else {
            Text(row.line1).lineLimit(1).privacySensitive()
        }
    }

    private func kindLine(_ row: WaitingWidgetModel.Row) -> some View {
        ViewThatFits(in: .horizontal) {
            if let label = row.installLabel {
                HStack(spacing: 0) {
                    line1(row)
                    Text(" · \(label)").privacySensitive(row.installLabelIsHost)
                    Text(" · \(row.time)")
                }
                .lineLimit(1).fixedSize()
            }
            HStack(spacing: 0) {
                line1(row)
                Text(" · \(row.time)")
            }
            .lineLimit(1).fixedSize()
            if row.line1IsKind {
                // The time is dropped whole; the kind words never are.
                line1(row)
            } else {
                HStack(spacing: 0) {
                    line1(row)
                    Text(" · \(row.time)").lineLimit(1).fixedSize()
                }
            }
        }
    }
}
