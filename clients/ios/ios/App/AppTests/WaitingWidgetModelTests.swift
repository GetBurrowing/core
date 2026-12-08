import XCTest

@testable import App

/// Task 01a23870 stage 3 (canvas 01a23874 rev 3): the exact strings the
/// Waiting on you widget and its Lock Screen accessories draw and speak, one
/// test per canvas inventory row. Hosts are example.test only; two installs
/// share the display name "Burrow" so their labels are host labels.
final class WaitingWidgetModelTests: XCTestCase {
    /// A whole second. `iso(_:)` writes whole seconds and ISO8601DateFormatter
    /// rounds a time within ~0.3 ms of the next second UP, so with a raw
    /// `Date()` a row 180 minutes old could read 179 minutes ("2h", not "3h").
    private let now = Date(timeIntervalSinceReferenceDate: Date().timeIntervalSinceReferenceDate.rounded(.down))
    private let one = "app.one.example.test"
    private let two = "app.two.example.test"
    private let lab = "lab.example.test"
    private var saved: [Install] { [Install(host: one, name: "Burrow"), Install(host: two, name: "Burrow"), Install(host: lab, name: "Lab")] }
    private let allKinds = ["mention", "plan", "review", "sign_off"]

    private func iso(_ minutesAgo: Double) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
    }

    private func approval(_ kind: String, _ title: String, task: Int, minutesAgo: Double) -> WidgetFeed.WaitingRow {
        let words = WidgetFeed.WaitingKind(rawValue: kind)?.words ?? ""
        return .init(
            itemID: "\(kind)-\(task)", spacePathSegment: "", asker: words, summary: title, at: iso(minutesAgo), kind: kind,
            taskID: String(format: "0a000000-0000-4000-8000-%012d", task), title: title)
    }

    private func mention(_ summary: String, minutesAgo: Double) -> WidgetFeed.WaitingRow {
        .init(itemID: "m-\(summary.count)", spacePathSegment: "agents", asker: "Build agent", summary: summary, at: iso(minutesAgo), kind: "mention")
    }

    private func feed(_ count: Int, _ rows: [WidgetFeed.WaitingRow] = [], counted: Bool = true) -> WidgetFeed {
        WidgetFeed(
            asOf: nil, waiting: .init(count: count, rows: rows, counted: counted ? allKinds : nil), blocked: .init(count: 0, rows: []),
            recent: .init(rows: []), shipped: .init(count: 0, newestTitle: nil))
    }

    private func ok(_ f: WidgetFeed) -> InstallResult<CachedWidgetFeed> { .ok(CachedWidgetFeed(feed: f, fetchedAt: now.addingTimeInterval(-60))) }

    private func failed(_ f: WidgetFeed?, minutesOld: Double = 120) -> InstallResult<CachedWidgetFeed> {
        .unreachable(lastKnown: f.map { CachedWidgetFeed(feed: $0, fetchedAt: now.addingTimeInterval(-minutesOld * 60)) }, fetchedAt: nil)
    }

    private func model(_ results: [InstallResult<CachedWidgetFeed>]) -> WaitingWidgetModel {
        WaitingWidgetModel(
            entry: FeedEntry.merged(date: now, results: zip(saved, results).map { (install: $0.0, result: $0.1) }, saved: saved, scope: .all))
    }

    private var fourPlans: WidgetFeed {
        feed(
            4,
            [
                approval("plan", "Mac app: Start hides the window", task: 1, minutesAgo: 180),
                approval("plan", "iOS widget counts approvals", task: 2, minutesAgo: 60),
            ])
    }

    // (1) Medium, two installs share "Burrow", 4 plans.
    func testInventory1FourPlansAcrossSameNameInstalls() {
        let m = model([ok(fourPlans), ok(feed(0)), ok(feed(0))])
        XCTAssertEqual(m.count, 4)
        XCTAssertEqual(m.headerDetail, ["one 4 · two 0 · Lab 0"])
        XCTAssertEqual(m.body, .rows)
        let row = m.rows[0]
        XCTAssertEqual(row.line1, "Plan to approve")
        XCTAssertTrue(row.line1IsKind)
        XCTAssertEqual(row.installLabel, "one")
        XCTAssertTrue(row.installLabelIsHost)
        XCTAssertEqual(row.time, "3h")
        XCTAssertEqual(row.line2, "Mac app: Start hides the window")
        XCTAssertEqual(row.accessibility, "Plan to approve, on one, 3 hours ago: Mac app: Start hides the window")
        XCTAssertEqual(m.headerAccessibility, "Waiting on you, 4: one 4, two 0, Lab 0.")
        XCTAssertEqual(m.rows.map(\.line2), ["Mac app: Start hides the window", "iOS widget counts approvals"], "oldest-waiting first")
    }

    // (2) Approvals and mentions: approvals first.
    func testInventory2ApprovalsBeforeMentions() {
        let m = model([
            ok(feed(2, [mention("Can you check the test inbox?", minutesAgo: 10), approval("plan", "Ship the fix", task: 3, minutesAgo: 300)])),
            ok(feed(0)), ok(feed(1, [approval("sign_off", "UI stage", task: 4, minutesAgo: 120)])),
        ])
        XCTAssertEqual(m.count, 3)
        XCTAssertEqual(m.rows.map(\.line1), ["Plan to approve", "Sign-off needed", "Build agent"])
        XCTAssertEqual(m.rows.map(\.line1IsKind), [true, true, false])
        XCTAssertEqual(m.rows[2].line2, "Can you check the test inbox?")
        XCTAssertEqual(m.rows[1].installLabel, "Lab")
        XCTAssertFalse(m.rows[1].installLabelIsHost, "a unique display name is not a host label")
    }

    // (3) Nothing waiting, every install counted.
    func testInventory3NothingWaitingOnlyWhenAllCounted() {
        let m = model([ok(feed(0)), ok(feed(0)), ok(feed(0))])
        XCTAssertEqual(m.body, .nothingWaiting)
        XCTAssertNil(m.count)
        XCTAssertEqual(m.headerDetail, ["one 0 · two 0 · Lab 0"])
        XCTAssertEqual(m.headerAccessibility, "Waiting on you: one 0, two 0, Lab 0. Nothing waiting on you.")
        XCTAssertEqual(m.circularText, "0")
    }

    // (4) One install unreachable, the rest 0: a dash, no count, no Nothing waiting.
    func testInventory4OneUnreachableIsADashNeverZero() {
        let m = model([ok(feed(0)), ok(feed(0)), failed(feed(0))])
        XCTAssertNil(m.count, "no 0 beside a dash")
        XCTAssertNotEqual(m.body, .nothingWaiting)
        XCTAssertEqual(m.headerDetail, ["one 0 · two 0 · Lab —"])
        XCTAssertEqual(InstallFailure.line(m.failures), ["Can't reach Lab"])
        XCTAssertEqual(m.headerAccessibility, "Waiting on you: one 0, two 0, Lab, not counted.")
        XCTAssertEqual(m.circularText, "—")
        XCTAssertEqual(m.rectangularTitle, "Waiting on you")
        XCTAssertEqual(m.rectangularStatus, "Can't reach Lab")
        XCTAssertFalse(m.headerDetail.joined().contains("Lab 0"))
    }

    // (5) Partial count from an older core, joined to a second failure line.
    func testInventory5PartialCountIsADashWithAWerentCountedLine() {
        let m = model([ok(fourPlans), ok(feed(0, counted: false)), failed(nil)])
        XCTAssertNil(m.count)
        XCTAssertEqual(m.headerDetail, ["one 4 · two — · Lab —"])
        XCTAssertEqual(InstallFailure.line(m.failures), ["Can't reach Lab · Some items on two weren't counted", "Can't reach Lab"])
        XCTAssertEqual(m.rows.first?.line1, "Plan to approve")
    }

    // (6) Couldn't refresh with an empty cache.
    func testInventory6CouldNotRefreshWithAnEmptyCache() {
        let m = model([failed(feed(0)), failed(feed(0)), failed(feed(0))])
        XCTAssertEqual(m.body, .placeholder("Couldn't refresh · Updated 2h ago"))
        XCTAssertNil(m.count)
        XCTAssertEqual(m.headerDetail, [])
        XCTAssertEqual(m.circularText, "—")
    }

    // (7) Larger text, one row: the breakdown drops whole (render test); the
    // colliding install label is protected, a unique one is not; the last
    // resort carries it to line 2.
    func testInventory7ProtectedLabelAndLastResortLine() {
        let m = model([ok(fourPlans), ok(feed(0)), ok(feed(1, [mention("One question", minutesAgo: 5)]))])
        XCTAssertTrue(m.rows.first { $0.installLabel == "one" }!.installLabelIsHost)
        XCTAssertFalse(m.rows.first { $0.installLabel == "Lab" }!.installLabelIsHost)
        XCTAssertFalse(m.headerDetail.contains("3 installs"), "'3 installs' tells nothing apart")
    }

    // (8) Locked / StandBy: kind words visible; titles and host labels redacted.
    func testInventory8RedactionKeepsKindWordsAndHidesHostLabels() {
        let m = model([ok(fourPlans), ok(feed(0)), ok(feed(0))])
        let row = m.rows[0]
        XCTAssertTrue(row.line1IsKind, "kind words are not redacted")
        XCTAssertTrue(row.installLabelIsHost, "a host label is redacted when locked")
        XCTAssertTrue(m.entry.hasHostLabels, "the breakdown and failure lines are redacted when they carry host labels")
        let unique = model([ok(feed(0)), .signedOut, ok(feed(1, [approval("review", "Docs", task: 5, minutesAgo: 30)]))])
        XCTAssertFalse(unique.rows[0].installLabelIsHost, "a chosen display name stays visible")
    }

    // (9) Lock Screen circular: the count only, no mention glyph.
    func testInventory9CircularIsTheCountWithNoGlyph() {
        let m = model([ok(fourPlans), ok(feed(0)), ok(feed(0))])
        XCTAssertEqual(m.circularText, "4")
        XCTAssertNil(m.circularGlyph)
        XCTAssertEqual(m.circularAccessibility, "Waiting on you, 4")
    }

    // (10) Rectangular: "Waiting on you · 4" / "Plan to approve · 3h" / title;
    // the install is dropped whole first.
    func testInventory10RectangularLines() {
        let m = model([ok(fourPlans), ok(feed(0)), ok(feed(0))])
        XCTAssertEqual(m.rectangularTitle, "Waiting on you · 4")
        XCTAssertEqual(m.rows[0].accessoryLine, "Plan to approve · one · 3h")
        XCTAssertEqual(m.rows[0].accessoryLineShort, "Plan to approve · 3h")
        XCTAssertEqual(m.rows[0].line2, "Mac app: Start hides the window")
    }

    /// Never "pending_review", "gate" or "manual_approval" in any drawn line.
    func testNoInternalWordsAreDrawn() {
        let m = model([ok(fourPlans), ok(feed(0)), ok(feed(1, [approval("sign_off", "UI", task: 6, minutesAgo: 60)]))])
        let drawn = m.rows.flatMap { [$0.line1, $0.line2, $0.accessibility] } + m.headerDetail + [m.headerAccessibility]
        for text in drawn {
            for word in ["pending_review", "gate", "manual_approval", "sign_off"] { XCTAssertFalse(text.contains(word), text) }
        }
        for label in m.rows.compactMap(\.installLabel) { XCTAssertFalse(label.contains("…"), label) }
    }
}
