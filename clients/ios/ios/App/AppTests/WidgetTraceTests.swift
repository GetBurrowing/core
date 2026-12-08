import XCTest

@testable import App

/// Task 01a21e75 plan v2 stage 2: the Debug-only per-install widget trace.
/// A line carries ids and statuses only: never a token, a host, a name or
/// server text.
final class WidgetTraceTests: XCTestCase {
    private let sentinelToken = "token-sentinel"
    private let a = Install(host: "app.example.test", name: "Alpha")
    private let b = Install(host: "lab.example.test", name: "Lab")
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent(WidgetTrace.fileName) }
    private var cacheName = ""

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("trace-\(UUID().uuidString)", isDirectory: true)
        cacheName = "trace-feed-\(UUID().uuidString)"
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        UserDefaults().removePersistentDomain(forName: cacheName)
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func traceLines() -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Everything after the timestamp.
    private func fields(_ line: String) -> String { line.split(separator: " ", maxSplits: 1).last.map(String.init) ?? "" }

    private func loadFeed(saved: [Install], tokens: [String: String]) async {
        let client = BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: tokens))
        let cache = WidgetFeedCache(defaults: UserDefaults(suiteName: cacheName))
        let diagnosis = WidgetDiagnosisStore(defaults: UserDefaults(suiteName: cacheName))
        _ = await WidgetTrace.measure(
            kind: "feed", saved: saved, covered: saved, client: client, cached: { cache.feed(for: $0) != nil }, to: file,
            fetch: { await WidgetFeedLoader.load(installs: saved, client: client, cache: cache, diagnosis: diagnosis) })
    }

    func testALineHoldsNoTokenHostNameOrServerText() async {
        // The server's answer carries all three sentinels too.
        StubURLProtocol.respond = { _ in
            (401, Data(#"{"error":"token-sentinel app.example.test Alpha"}"#.utf8))
        }
        await loadFeed(saved: [a], tokens: [a.host: sentinelToken])

        let lines = traceLines()
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(fields(lines[0]), "kind=feed appgroup=yes install=0 bearer=yes http=401 decode=- cache=miss")
        for secret in [sentinelToken, a.host, "Alpha", "example"] {
            XCTAssertFalse(lines[0].contains(secret), "the line must not carry \(secret)")
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "the request did go out with the sentinel bearer")
    }

    func testEachLinkHasItsOwnField() async {
        let body =
            #"{"as_of":null,"waiting":{"count":0,"rows":[]},"blocked":{"count":0,"rows":[]},"#
            + #""recent":{"rows":[]},"shipped":{"count":0,"newest_title":null}}"#
        StubURLProtocol.respond = { request in
            request.url?.host == "app.example.test" ? (200, Data(body.utf8)) : (200, Data("not json".utf8))
        }
        let c = Install(host: "off.example.test", name: "Off")
        await loadFeed(saved: [a, b, c], tokens: [a.host: "t-a", b.host: "t-b"])
        XCTAssertEqual(
            traceLines().map(fields),
            [
                "kind=feed appgroup=yes install=0 bearer=yes http=200 decode=ok cache=miss",
                "kind=feed appgroup=yes install=1 bearer=yes http=200 decode=fail cache=miss",
                "kind=feed appgroup=yes install=2 bearer=no http=skipped decode=- cache=miss",
            ])

        // A second fetch inside the reuse window: no request, served from the cache.
        await loadFeed(saved: [a], tokens: [a.host: "t-a"])
        XCTAssertEqual(traceLines().last.map(fields), "kind=feed appgroup=yes install=0 bearer=yes http=skipped decode=- cache=hit")
    }

    func testNoSavedInstallIsOneLine() async {
        await loadFeed(saved: [], tokens: [:])
        XCTAssertEqual(traceLines().map(fields), ["kind=feed appgroup=no install=none bearer=no http=skipped decode=- cache=miss"])
    }

    func testCountsGoThroughTheCompletionPathWithTheirStatus() async {
        StubURLProtocol.respond = { _ in (404, Data(#"{"errors":{"detail":"Not Found"}}"#.utf8)) }
        let client = BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: [a.host: "t-a"]))
        _ = await WidgetTrace.measure(
            kind: "counts", saved: [a], covered: [a], client: client, cached: { _ in true }, to: file,
            fetch: { await InstallFanout.fetch(installs: [a], client: client, fetch: { host in try await client.fetchCounts(host: host) }) })
        XCTAssertEqual(traceLines().map(fields), ["kind=counts appgroup=yes install=0 bearer=yes http=404 decode=- cache=hit"])
    }

    func testAnInstallThatTimesOutSaysSo() async {
        let client = BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: [a.host: "t-a"]))
        let slow: @Sendable (String) async throws -> Int = { _ in
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return 1
        }
        _ = await WidgetTrace.measure(
            kind: "approvals", saved: [b, a], covered: [a], client: client, cached: { _ in false }, to: file,
            fetch: { await InstallFanout.fetch(installs: [a], client: client, timeout: 0.05, fetch: slow) })
        XCTAssertEqual(traceLines().map(fields), ["kind=approvals appgroup=yes install=1 bearer=yes http=timeout decode=- cache=miss"])
    }

    /// A signed-in install the fan-out left no outcome for was given up on.
    func testASignedInInstallWithNoOutcomeReadsAsTimeout() {
        let lines = WidgetTrace.lines(
            kind: "counts", appGroupReadable: true, saved: [a, b], covered: [a, b], signedIn: { $0 == self.a.host }, cacheHit: { _ in false },
            outcomes: [:])
        XCTAssertEqual(lines.map(\.outcome), [.timedOut, .skipped])
        XCTAssertEqual(lines.map(\.bearer), [true, false])
    }

    func testTheFileKeepsTheNewestLines() {
        let line = WidgetTrace.Line(kind: "feed", appGroup: true, install: 0, bearer: true, outcome: .skipped, cacheHit: true)
        for _ in 0..<(WidgetTrace.maxLines + 30) {
            WidgetTrace.append([line], to: file)
        }
        XCTAssertEqual(traceLines().count, WidgetTrace.maxLines)
    }

    func testOutcomesNameTheStep() {
        XCTAssertEqual(WidgetTrace.Outcome.failure(URLError(.notConnectedToInternet)).http, "network -1009")
        XCTAssertEqual(WidgetTrace.Outcome.failure(URLError(.timedOut)), .timedOut)
        XCTAssertEqual(WidgetTrace.Outcome.failure(InstallFanout.TimedOut()), .timedOut)
        XCTAssertEqual(WidgetTrace.Outcome.failure(BurrowAPIClient.Failure.notSignedIn), .skipped)
        XCTAssertEqual(WidgetTrace.Outcome.ok(status: nil), .skipped)
    }
}
