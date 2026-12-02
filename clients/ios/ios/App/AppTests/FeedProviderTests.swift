import XCTest

@testable import App

/// Task 01a21e75 stage 4: the feed widgets' data. Decoded from the stage 1
/// JSON, fetched from every install with its own bearer, reused for 5
/// minutes, merged with a failed install's last-known feed kept and marked
/// stale. Fixture installs are example.test hosts; people "Test Person",
/// agents "Build agent".
final class FeedProviderTests: XCTestCase {
    private let a = "app.example.test"
    private let b = "lab.example.test"
    private var defaultsName = ""
    private var cache: WidgetFeedCache!

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        defaultsName = "feed-\(UUID().uuidString)"
        cache = WidgetFeedCache(defaults: UserDefaults(suiteName: defaultsName))
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: defaultsName)
        StubURLProtocol.reset()
        super.tearDown()
    }

    private var saved: [Install] { [Install(host: a, name: "Alpha"), Install(host: b, name: "Lab")] }

    private func client(_ tokens: [String: String]) -> BurrowAPIClient {
        BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: tokens))
    }

    /// The stage 1 response shape, microsecond times and all.
    /// `counted: false` is build 23's core: no `counted` key, no `kind`.
    private func body(waiting: Int, rows: Int = 2, prefix: String = "x", minutesAgo: Int = 4, counted: Bool = true) -> Data {
        let waitingRows = (0..<rows).map { i in
            let kind = counted ? #","kind":"mention","task_id":null,"title":null"# : ""
            let row = #""item_id":"\#(prefix)w\#(i)","space_path_segment":"seg-\#(prefix)\#(i)","asker":"Build agent","summary":"Needs a yes \#(i)""#
            return #"{\#(row),"at":"\#(iso(minutesAgo + i))"\#(kind)}"#
        }.joined(separator: ",")
        let countedKey = counted ? #","counted":["mention","plan","review","sign_off"]"# : ""
        return Data(
            #"""
            {"as_of":"2026-11-27T12:00:00.123456Z",
             "waiting":{"count":\#(waiting),"rows":[\#(waitingRows)]\#(countedKey)},
             "blocked":{"count":1,"rows":[{"id":"0b000000-0000-4000-8000-00000000000\#(prefix == "x" ? "1" : "2")","title":"Widget feed","reason":"Waiting on a device test"}]},
             "recent":{"rows":[{"space_id":"s-\#(prefix)","path_segment":"agents-\#(prefix)","kind":"dm","name":"Test Person","counterpart":{"type":"user","id":"u1"},"unread":true}]},
             "shipped":{"count":2,"newest_title":"Calendar landscape fix"}}
            """#.utf8)
    }

    private func iso(_ minutesAgo: Int) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date().addingTimeInterval(TimeInterval(-60 * minutesAgo))).replacingOccurrences(of: "Z", with: "123Z")
    }

    func testDecodesTheServerShape() throws {
        let feed = try JSONDecoder().decode(WidgetFeed.self, from: body(waiting: 7))
        XCTAssertEqual(feed.waiting.count, 7)
        XCTAssertEqual(feed.waiting.rows.first?.asker, "Build agent")
        XCTAssertNotNil(feed.waiting.rows.first?.date, "microsecond ISO-8601 parses")
        XCTAssertEqual(feed.recent.rows.first?.counterpart, WidgetFeed.Counterpart(type: "user", id: "u1"))
        XCTAssertEqual(feed.shipped.newestTitle, "Calendar landscape fix")
    }

    func testMergesAcrossInstallsWithEachBearerAndRowsKeepTheirHost() async {
        StubURLProtocol.respond = { request in (200, self.body(waiting: request.url?.host == self.a ? 5 : 2, prefix: request.url?.host == self.a ? "a" : "b")) }
        let tokens = [a: "token-for-a", b: "token-for-b"]
        let results = await WidgetFeedLoader.load(installs: saved, client: client(tokens), cache: cache)
        let entry = FeedEntry.merged(date: Date(), results: results, saved: saved, scope: .all)

        for request in StubURLProtocol.requests {
            XCTAssertEqual(request.url?.path, "/api/app/widgets")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(tokens[request.url?.host ?? ""] ?? "?")")
        }
        XCTAssertEqual(entry.count(.waiting), 7, "totals summed")
        XCTAssertEqual(entry.breakdown(.waiting), "Alpha 5 · Lab 2")
        XCTAssertEqual(entry.waitingRows.count, 4)
        XCTAssertEqual(Set(entry.waitingRows.map(\.installLabel)), ["Alpha", "Lab"])
        for row in entry.waitingRows {
            XCTAssertEqual(DeepLink(url: row.link)?.host, row.host, "a row opens its own install")
            XCTAssertEqual(DeepLink(url: row.link)?.path, "/chat/\(row.row.spacePathSegment)")
        }
        for row in entry.blockedRows { XCTAssertEqual(DeepLink(url: row.link)?.host, row.host) }
        for row in entry.recentRows { XCTAssertEqual(DeepLink(url: row.link)?.host, row.host) }
        XCTAssertEqual(entry.count(.shipped), 4)
        XCTAssertFalse(entry.couldNotRefresh)
    }

    func testWaitingRowsAreNewestFirstAndTheViewShowsAtMostTwo() async {
        StubURLProtocol.respond = { request in
            let isA = request.url?.host == self.a
            return (200, self.body(waiting: 9, rows: 5, prefix: isA ? "a" : "b", minutesAgo: isA ? 1 : 30))
        }
        let results = await WidgetFeedLoader.load(installs: saved, client: client([a: "t", b: "t"]), cache: cache)
        let entry = FeedEntry.merged(date: Date(), results: results, saved: saved, scope: .all)
        let dates = entry.waitingRows.compactMap(\.row.date)
        XCTAssertEqual(dates, dates.sorted(by: >))
        XCTAssertEqual(entry.waitingRows.prefix(2).map(\.host), [a, a])
        XCTAssertEqual(entry.count(.waiting), 18, "the count says the rest; no +N more row")
    }

    /// Task 01a23870 (canvas 01a23874): a failed install is a dash in
    /// Waiting on you, never its stale count, and no total is drawn.
    func testAFailedInstallIsADashAndNoTotalIsDrawn() async {
        cache.write(
            CachedWidgetFeed(
                feed: try! JSONDecoder().decode(WidgetFeed.self, from: body(waiting: 2, prefix: "b")), fetchedAt: Date().addingTimeInterval(-7200)),
            for: b)
        StubURLProtocol.respond = { request in request.url?.host == self.b ? (500, Data()) : (200, self.body(waiting: 5, prefix: "a")) }
        let results = await WidgetFeedLoader.load(installs: saved, client: client([a: "t", b: "t"]), cache: cache)
        let entry = FeedEntry.merged(date: Date(), results: results, saved: saved, scope: .all)

        XCTAssertNil(entry.waitingSummary.total, "a total beside a dash would be a claim the widget can't make")
        XCTAssertEqual(entry.breakdown(.waiting), "Alpha 5 · Lab —")
        XCTAssertEqual(entry.failures.map(\.text), ["Can't reach Lab"])
        XCTAssertFalse(entry.couldNotRefresh)
    }

    func testEveryInstallFailingIsCouldNotRefreshWithTheLastData() async {
        let old = Date().addingTimeInterval(-7200)
        for (host, prefix) in [(a, "a"), (b, "b")] {
            cache.write(CachedWidgetFeed(feed: try! JSONDecoder().decode(WidgetFeed.self, from: body(waiting: 1, prefix: prefix)), fetchedAt: old), for: host)
        }
        StubURLProtocol.respond = { _ in (500, Data()) }
        let results = await WidgetFeedLoader.load(installs: saved, client: client([a: "t", b: "t"]), cache: cache)
        let entry = FeedEntry.merged(date: Date(), results: results, saved: saved, scope: .all)

        XCTAssertTrue(entry.couldNotRefresh)
        XCTAssertEqual(entry.updatedLine, "Updated 2h ago")
        XCTAssertEqual(entry.count(.waiting), 2, "never blank")
        XCTAssertEqual(entry.waitingSummary.total, 2, "every install failed: the last (complete, non-empty) data")
        XCTAssertNil(entry.waitingSummary.couldNotRefreshLine)
    }

    func testSignedOutIsNeverRequestedAndReadsSignedOut() async {
        let results = await WidgetFeedLoader.load(installs: [saved[0]], client: client([:]), cache: cache)
        let entry = FeedEntry.merged(date: Date(), results: results, saved: [saved[0]], scope: .all)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        XCTAssertFalse(entry.signedIn)
        XCTAssertEqual(entry.link(path: "/inbox"), FeedEntry.appURL, "signed out opens the app")
    }

    func testAFeedUnderFiveMinutesOldIsReusedWithNoSecondRequest() async {
        StubURLProtocol.respond = { _ in (200, self.body(waiting: 3)) }
        let client = client([a: "t"])
        _ = await WidgetFeedLoader.load(installs: [saved[0]], client: client, cache: cache)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)

        // Three more feed widgets refreshing in the same window.
        for _ in 0..<3 { _ = await WidgetFeedLoader.load(installs: [saved[0]], client: client, cache: cache) }
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "four placed widgets, one request per install")

        let later = Date().addingTimeInterval(WidgetFeedLoader.reuseAfter + 1)
        _ = await WidgetFeedLoader.load(installs: [saved[0]], client: client, cache: cache, now: { later })
        XCTAssertEqual(StubURLProtocol.requests.count, 2, "older than 5 minutes: fetched again")
    }

    func testPinnedToOneOfSeveralSaysInstallOnly() async {
        StubURLProtocol.respond = { _ in (200, self.body(waiting: 3)) }
        let results = await WidgetFeedLoader.load(installs: WidgetScope.pinned(b).installs(from: saved), client: client([a: "t", b: "t"]), cache: cache)
        let entry = FeedEntry.merged(date: Date(), results: results, saved: saved, scope: .pinned(b))
        XCTAssertEqual(entry.pinnedLabel, "Lab only")
        XCTAssertEqual(StubURLProtocol.requests.map(\.url?.host), [b])
        XCTAssertNil(entry.breakdown(.waiting))
        XCTAssertNil(entry.waitingRows.first?.installLabel)
    }

    func testShortTimes() {
        let now = Date()
        XCTAssertEqual(FeedEntry.shortAgo(now.addingTimeInterval(-240), now: now), "4m")
        XCTAssertEqual(FeedEntry.shortAgo(now.addingTimeInterval(-7300), now: now), "2h")
        XCTAssertEqual(FeedEntry.shortAgo(now.addingTimeInterval(-20), now: now), "now")
    }

    // MARK: Task 01a23870: approvals in Waiting on you, never a zero it didn't count

    private let planTask = "0a000000-0000-4000-8000-0000000000a1"
    private let signOffTask = "0a000000-0000-4000-8000-0000000000a2"

    /// A feed whose waiting section is `waitingJSON` (rows + optional counted).
    private func feed(_ waitingJSON: String) -> WidgetFeed {
        try! JSONDecoder().decode(
            WidgetFeed.self,
            from: Data(
                #"{"as_of":null,"waiting":\#(waitingJSON),"blocked":{"count":0,"rows":[]},"recent":{"rows":[]},"shipped":{"count":0,"newest_title":null}}"#
                    .utf8))
    }

    private let allKinds = #""counted":["mention","plan","review","sign_off"]"#

    private func zero(counted: Bool = true) -> WidgetFeed {
        feed(counted ? #"{"count":0,"rows":[],\#(allKinds)}"# : #"{"count":0,"rows":[]}"#)
    }

    private func part(_ host: String, _ label: String, _ status: InstallCounts.Status, _ feed: WidgetFeed?, at: Date = Date()) -> FeedInstall {
        FeedInstall(host: host, label: label, status: status, cached: feed.map { CachedWidgetFeed(feed: $0, fetchedAt: at) })
    }

    func testDecodesKindTaskIDTitleAndCounted() {
        let decoded = feed(
            #"{"count":2,"rows":[{"item_id":"i1","space_path_segment":"","asker":"Plan to approve","summary":"Ship it","at":"2026-12-02T20:00:00.123456Z","kind":"plan","task_id":"\#(planTask)","title":"Ship it"},{"item_id":"i2","space_path_segment":"","asker":"Sign-off needed","summary":"UI","at":"2026-12-02T20:01:00.123456Z","kind":"sign_off","task_id":"\#(signOffTask)","title":"UI"}],\#(allKinds)}"#
        )
        XCTAssertEqual(decoded.waiting.rows.map(\.rowKind), [.plan, .signOff])
        XCTAssertEqual(decoded.waiting.rows.first?.taskID, planTask)
        XCTAssertEqual(decoded.waiting.rows.first?.title, "Ship it")
        XCTAssertEqual(decoded.waiting.rows.map { $0.rowKind.words }, ["Plan to approve", "Sign-off needed"])
        XCTAssertTrue(decoded.waiting.countsEveryKind)
    }

    /// Build 23's core: no `kind`, no `counted`. Still decodes; its rows are
    /// mentions and its count is PARTIAL (a dash), never a 0.
    func testBuild23ShapedFeedDecodesAndIsPartialNeverZero() throws {
        let old = try JSONDecoder().decode(WidgetFeed.self, from: body(waiting: 0, rows: 1, counted: false))
        XCTAssertEqual(old.waiting.rows.first?.rowKind, .mention)
        XCTAssertNil(old.waiting.counted)
        XCTAssertFalse(old.waiting.countsEveryKind)

        let entry = FeedEntry(date: Date(), installs: [part(a, "Alpha", .ok, old)])
        let summary = entry.waitingSummary
        XCTAssertEqual(summary.parts.map(\.count), [.partial])
        XCTAssertNil(summary.total)
        XCTAssertFalse(summary.nothingWaiting)
        XCTAssertEqual(summary.partialLines, ["Some items on Alpha weren't counted"])
        XCTAssertEqual(summary.spokenHeader, "Waiting on you: Alpha, not counted")
    }

    /// Never-zero (i): one of three installs failed (with a cached zero), the
    /// others answered 0.
    func testOneOfThreeFailedIsADashNoTotalAndNotNothingWaiting() {
        let entry = FeedEntry(
            date: Date(),
            installs: [part("x.example.test", "X", .ok, zero()), part("y.example.test", "Y", .ok, zero()), part("z.example.test", "Z", .unreachable, zero())])
        let summary = entry.waitingSummary
        XCTAssertEqual(summary.breakdown, "X 0 · Y 0 · Z —")
        XCTAssertFalse(summary.nothingWaiting)
        XCTAssertNil(summary.total)
        XCTAssertEqual(summary.spokenHeader, "Waiting on you: X 0, Y 0, Z, not counted")
        XCTAssertEqual(entry.breakdown(.waiting), summary.breakdown, "the widget line reads the same summary")
    }

    /// Never-zero (ii): every install failed and the cached data was empty.
    func testEveryInstallFailedWithAnEmptyCacheIsCouldNotRefreshWithNoCount() {
        let old = Date().addingTimeInterval(-7200)
        let entry = FeedEntry(date: Date(), installs: [part(a, "Alpha", .unreachable, zero(), at: old), part(b, "Lab", .unreachable, zero(), at: old)])
        let summary = entry.waitingSummary
        XCTAssertEqual(summary.couldNotRefreshLine, "Couldn't refresh · Updated 2h ago")
        XCTAssertNil(summary.total)
        XCTAssertFalse(summary.nothingWaiting, "a cached zero is never redrawn as a fact")
        XCTAssertEqual(summary.breakdown, "Alpha — · Lab —")
    }

    /// Never-zero (iii): an older core among current ones.
    func testAPartialInstallIsADashWithAWerentCountedLine() {
        let entry = FeedEntry(date: Date(), installs: [part(a, "Alpha", .ok, zero()), part(b, "Lab", .ok, zero(counted: false))])
        let summary = entry.waitingSummary
        XCTAssertEqual(summary.breakdown, "Alpha 0 · Lab —")
        XCTAssertEqual(summary.partialLines, ["Some items on Lab weren't counted"])
        XCTAssertNil(summary.total)
        XCTAssertFalse(summary.nothingWaiting)
    }

    func testNothingWaitingOnlyWhenEveryInstallAnsweredAndCountedEveryKind() {
        let entry = FeedEntry(date: Date(), installs: [part(a, "Alpha", .ok, zero()), part(b, "Lab", .ok, zero())])
        let summary = entry.waitingSummary
        XCTAssertTrue(summary.nothingWaiting)
        XCTAssertEqual(summary.total, 0)
        XCTAssertEqual(summary.breakdown, "Alpha 0 · Lab 0", "the breakdown stays as proof of what was checked")
        XCTAssertTrue(summary.partialLines.isEmpty)
        XCTAssertNil(summary.couldNotRefreshLine)
    }

    func testOnlyApprovalsWaitingCountsThemAndOrdersOldestFirst() {
        let plans = feed(
            #"{"count":4,"rows":[{"item_id":"p1","space_path_segment":"","asker":"Plan to approve","summary":"Older","at":"2026-12-02T17:00:00.123456Z","kind":"plan","task_id":"\#(planTask)","title":"Older"},{"item_id":"p2","space_path_segment":"","asker":"Plan to approve","summary":"Newer","at":"2026-12-02T19:00:00.123456Z","kind":"plan","task_id":"\#(signOffTask)","title":"Newer"}],\#(allKinds)}"#
        )
        let entry = FeedEntry(date: Date(), installs: [part(a, "Alpha", .ok, plans), part(b, "Lab", .ok, zero())])
        XCTAssertEqual(entry.waitingSummary.total, 4)
        XCTAssertEqual(entry.waitingSummary.breakdown, "Alpha 4 · Lab 0")
        XCTAssertFalse(entry.waitingSummary.nothingWaiting)
        XCTAssertEqual(entry.waitingRows.map(\.row.title), ["Older", "Newer"])
    }

    /// Approvals before mentions across installs; approvals oldest first,
    /// mentions newest first. A plan row opens its task on its own host; a
    /// mention opens its thread.
    func testApprovalsBeforeMentionsAndAPlanRowOpensItsTaskOnItsOwnHost() {
        let one = feed(
            #"{"count":2,"rows":[{"item_id":"p1","space_path_segment":"","asker":"Plan to approve","summary":"Plan","at":"2026-12-02T18:00:00.123456Z","kind":"plan","task_id":"\#(planTask)","title":"Plan"},{"item_id":"m1","space_path_segment":"agents","asker":"Build agent","summary":"Newest mention","at":"2026-12-02T20:00:00.123456Z","kind":"mention","task_id":null,"title":null}],\#(allKinds)}"#
        )
        let two = feed(
            #"{"count":2,"rows":[{"item_id":"s1","space_path_segment":"","asker":"Sign-off needed","summary":"Sign","at":"2026-12-02T19:00:00.123456Z","kind":"sign_off","task_id":"\#(signOffTask)","title":"Sign"},{"item_id":"m2","space_path_segment":"ops","asker":"Build agent","summary":"Older mention","at":"2026-12-02T19:30:00.123456Z","kind":"mention","task_id":null,"title":null}],\#(allKinds)}"#
        )
        let entry = FeedEntry(date: Date(), installs: [part(a, "Alpha", .ok, one), part(b, "Lab", .ok, two)])
        XCTAssertEqual(entry.waitingRows.map(\.row.itemID), ["p1", "s1", "m1", "m2"])
        XCTAssertEqual(entry.waitingSummary.total, 4)

        let plan = entry.waitingRows[0]
        XCTAssertEqual(DeepLink(url: plan.link)?.host, a)
        XCTAssertEqual(DeepLink(url: plan.link)?.path, "/tasks/\(planTask)")
        let signOff = entry.waitingRows[1]
        XCTAssertEqual(DeepLink(url: signOff.link)?.host, b)
        XCTAssertEqual(DeepLink(url: signOff.link)?.path, "/tasks/\(signOffTask)")
        let mention = entry.waitingRows[2]
        XCTAssertEqual(DeepLink(url: mention.link)?.path, "/chat/agents")
    }
}
