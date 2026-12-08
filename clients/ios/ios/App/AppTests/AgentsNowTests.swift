import XCTest

@testable import App

/// Agents now (task 01a21e75 device rev 5): the feed section, the merged
/// rows and the on-device summaries.
final class AgentsNowTests: XCTestCase {
    private var suite = ""
    private var cache: TaskSummaryCache!

    override func setUp() {
        super.setUp()
        suite = "agents-now-\(UUID().uuidString)"
        cache = TaskSummaryCache(defaults: UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    /// A model that answers from a script and counts its calls.
    private final class Model: TaskSummaryModel {
        var isAvailable = true
        var answer = "Widgets."
        var fails = false
        private(set) var calls: [(title: String, brief: String?)] = []

        func summarize(title: String, brief: String?) async throws -> String {
            calls.append((title, brief))
            if fails { throw CancellationError() }
            return answer
        }
    }

    private let input = TaskSummaryInput(taskID: "t1", title: "iOS widgets: Waiting on you, Voice mic", brief: String(repeating: "d", count: 500))

    func testAMissIsSummarisedAndCachedAndAHitIsNotAskedAgain() async {
        let model = Model()
        let first = await TaskSummarizer(model: model, cache: cache).run([input])
        XCTAssertEqual(first, .init(cached: 0, written: 1, failed: 0, unavailable: false))
        XCTAssertEqual(cache.summary(taskID: "t1", title: input.title), "widgets")
        XCTAssertEqual(model.calls.first?.brief?.count, TaskSummarizer.briefLimit, "at most 300 characters of the description")

        let second = await TaskSummarizer(model: model, cache: cache).run([input])
        XCTAssertEqual(second, .init(cached: 1, written: 0, failed: 0, unavailable: false))
        XCTAssertEqual(model.calls.count, 1, "a cache hit never runs the model")
    }

    func testANewTitleIsAMissAndIsSummarisedAgain() async {
        let model = Model()
        _ = await TaskSummarizer(model: model, cache: cache).run([input])
        let renamed = TaskSummaryInput(taskID: "t1", title: "Calendar landscape tab bar", brief: nil)
        XCTAssertNil(cache.summary(taskID: "t1", title: renamed.title), "the old summary does not stand for the new title")
        model.answer = "calendar tab bar"
        _ = await TaskSummarizer(model: model, cache: cache).run([renamed])
        XCTAssertEqual(cache.summary(taskID: "t1", title: renamed.title), "calendar tab bar")
        XCTAssertNil(cache.summary(taskID: "t1", title: input.title))
    }

    func testWithoutTheModelNothingIsWrittenAndTheServerLabelStands() async {
        let model = Model()
        model.isAvailable = false
        let outcome = await TaskSummarizer(model: model, cache: cache).run([input])
        XCTAssertTrue(outcome.unavailable)
        XCTAssertEqual(outcome.written, 0)
        XCTAssertTrue(model.calls.isEmpty)
        XCTAssertNil(cache.summary(taskID: "t1", title: input.title))

        let none = await TaskSummarizer(model: NoTaskSummaryModel(), cache: cache).run([input])
        XCTAssertTrue(none.unavailable)

        let entry = Self.entry(rows: [Self.row("t1", title: input.title)])
        XCTAssertEqual(entry.agentRows.first?.label, "iOS widgets: Waiting on…", "the server's cut title")
    }

    func testAFailedAnswerCountsAndWritesNothing() async {
        let model = Model()
        model.fails = true
        let outcome = await TaskSummarizer(model: model, cache: cache).run([input])
        XCTAssertEqual(outcome.failed, 1)
        XCTAssertNil(cache.summary(taskID: "t1", title: input.title))
    }

    func testTheLabelIsCleanedToFourLowercaseWords() {
        XCTAssertEqual(TaskSummarizer.clean("Widgets."), "widgets")
        XCTAssertEqual(
            TaskSummarizer.clean("  Calendar Landscape, Tab-Bar fix now please\nmore"), "calendar landscape tab-bar",
            "4 words, then cut to 28 characters on a word")
        XCTAssertNil(TaskSummarizer.clean("..."))
        XCTAssertLessThanOrEqual(TaskSummarizer.clean(String(repeating: "abcdefghij ", count: 4))!.count, 28)
    }

    /// The widget reads `cachedSummary ?? serverLabel`, and only while the
    /// row's title still matches what was summarised.
    func testTheWidgetLabelIsTheSummaryOnlyForTheSameTitle() {
        cache.store("widgets", taskID: "t1", title: "iOS widgets: Waiting on you, Voice mic")
        var entry = Self.entry(rows: [Self.row("t1", title: "iOS widgets: Waiting on you, Voice mic"), Self.row("t2", title: "Other")])
        entry.agentLabels = Self.labels(entry, cache)
        XCTAssertEqual(entry.agentRows.map(\.label), ["widgets", "Other"])

        var renamed = Self.entry(rows: [Self.row("t1", title: "Something else entirely now")])
        renamed.agentLabels = Self.labels(renamed, cache)
        XCTAssertEqual(renamed.agentRows.first?.label, "iOS widgets: Waiting on…")
    }

    func testAFeedWithoutAnAgentsSectionDecodesAndReadsUnsupported() throws {
        let json =
            #"{"as_of":null,"waiting":{"count":0,"rows":[]},"blocked":{"count":0,"rows":[]},"recent":{"rows":[]},"shipped":{"count":0,"newest_title":null}}"#
        let feed = try JSONDecoder().decode(WidgetFeed.self, from: Data(json.utf8))
        XCTAssertNil(feed.agents)
        XCTAssertTrue(Self.entry(feed: feed).agentsUnsupported)
        XCTAssertFalse(Self.entry(rows: []).agentsUnsupported)
    }

    func testRowsDecodeMergeNewestFirstAndShowProgress() throws {
        let json = #"""
            {"agent_id":"g1","agent":"Brosnan","task_id":"t1","label":"iOS widgets: Waiting on…","title":"iOS widgets: Waiting on you",
             "task_status":"in_progress","stage":{"position":3,"total":5},"stage_status":"running","brief":"x","active_at":"2026-11-28T18:00:00Z"}
            """#
        let row = try JSONDecoder().decode(WidgetFeed.AgentRow.self, from: Data(json.utf8))
        XCTAssertEqual(row.stage, .init(position: 3, total: 5))
        let older = Self.row("t2", title: "Older", at: "2026-11-28T17:00:00Z")
        let entry = Self.entry(rows: [older, row])
        XCTAssertEqual(entry.agentRows.map(\.row.taskID), ["t1", "t2"])
        XCTAssertEqual(entry.agentRows.first?.progress, "3/5 running")
        XCTAssertEqual(entry.agentRows.last?.progress, "review")
    }

    func testTheRefreshAsksForEachTaskOnceWithItsTitle() {
        let feed = Self.feed(rows: [Self.row("t1", title: "A"), Self.row("t1", title: "A"), Self.row("t2", title: nil)])
        XCTAssertEqual(AgentsNowRefresh.inputs([feed]).map(\.taskID), ["t1"])
    }

    // MARK: Fixtures

    private static func labels(_ entry: FeedEntry, _ cache: TaskSummaryCache) -> [String: String] {
        var labels: [String: String] = [:]
        for row in entry.agentRows.map(\.row) {
            if let title = row.title, let summary = cache.summary(taskID: row.taskID, title: title) { labels[row.taskID] = summary }
        }
        return labels
    }

    private static func row(_ id: String, title: String?, at: String? = nil) -> WidgetFeed.AgentRow {
        let label = title.map { $0.count > 24 ? "iOS widgets: Waiting on…" : $0 } ?? "Task"
        return .init(
            agentID: "g-\(id)", agent: "Brosnan", taskID: id, label: label, title: title, taskStatus: "in_review", stage: nil,
            stageStatus: "review", brief: nil, activeAt: at)
    }

    private static func feed(rows: [WidgetFeed.AgentRow]?) -> WidgetFeed {
        WidgetFeed(
            asOf: nil, waiting: .init(count: 0, rows: []), blocked: .init(count: 0, rows: []), recent: .init(rows: []),
            shipped: .init(count: 0, newestTitle: nil), agents: rows.map { .init(rows: $0) })
    }

    private static func entry(rows: [WidgetFeed.AgentRow]) -> FeedEntry { entry(feed: feed(rows: rows)) }

    private static func entry(feed: WidgetFeed) -> FeedEntry {
        FeedEntry(
            date: Date(),
            installs: [FeedInstall(host: "app.example.test", label: "Burrow", status: .ok, cached: CachedWidgetFeed(feed: feed, fetchedAt: Date()))])
    }
}
