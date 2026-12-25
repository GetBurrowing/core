import XCTest

@testable import App

/// Native sign-out and the stored-bearer launch, against the real shared
/// Keychain (a random host per test) and a stubbed URLSession.
final class InstallSessionTests: XCTestCase {
    private let store = KeychainTokenStore.shared
    private var host = ""

    override func setUp() {
        super.setUp()
        StubURLProtocol.begin(self)
        host = "s-\(UUID().uuidString.lowercased()).test.invalid"
    }

    override func tearDown() {
        store.remove(for: host)
        super.tearDown()
    }

    private func client() -> BurrowAPIClient {
        BurrowAPIClient(session: StubURLProtocol.session(), tokens: store)
    }

    private func calls() -> [String] {
        StubURLProtocol.requests.map { "\($0.httpMethod ?? "?") \($0.url?.host ?? "") \($0.url?.path ?? "")" }
    }

    // MARK: B. Sign-out

    func testSignOutDeletesTheDeviceThenTheSessionAndForgetsTheBearer() {
        XCTAssertTrue(store.store("bearer-so", for: host))
        StubURLProtocol.respond = { _ in (204, Data()) }

        let done = expectation(description: "signed out")
        NativeSignOut(client: client(), tokens: store, appInstallID: "install-1").run(host: host) { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(calls(), ["DELETE \(host) /api/app/devices/install-1", "DELETE \(host) /api/app/session"])
        XCTAssertEqual(
            StubURLProtocol.requests.map { $0.value(forHTTPHeaderField: "Authorization") },
            ["Bearer bearer-so", "Bearer bearer-so"])
        XCTAssertNil(store.token(for: host), "the Keychain entry is removed")
    }

    func testSignOutForgetsTheBearerEvenWhenTheServerFails() {
        XCTAssertTrue(store.store("bearer-so", for: host))
        StubURLProtocol.respond = { _ in (500, Data()) }

        let done = expectation(description: "signed out")
        NativeSignOut(client: client(), tokens: store, appInstallID: "install-1").run(host: host) { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(calls().count, 2)
        XCTAssertNil(store.token(for: host))
    }

    func testLogoutLinkIsTakenOverByTheNativeSignOut() {
        let policy = NavigationPolicy(installHost: "burrow.example.com")
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.com/auth/logout"), isMainFrame: true), .signOut)
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.com/auth/logout"), isMainFrame: false), .allow)
        XCTAssertEqual(policy.decide(url: URL(string: "https://other.example/auth/logout"), isMainFrame: true), .openExternally)
    }

    // MARK: C. Stored bearer on launch

    private func launch(destination: URL?) -> LaunchStep? {
        var step: LaunchStep?
        let done = expectation(description: "launch")
        InstallLauncher(client: client(), tokens: store)
            .start(install: Install(host: host), destination: destination) {
                step = $0
                done.fulfill()
            }
        wait(for: [done], timeout: 5)
        return step
    }

    func testStoredBearerLoadsTheHandoffWithoutTheAuthSession() {
        XCTAssertTrue(store.store("bearer-l", for: host))
        let handoff = "https://\(host)/auth/app/handoff?code=c1&to=%2Fchat%2Fs1"
        StubURLProtocol.respond = { _ in (200, Data("{\"handoff_url\":\"\(handoff)\"}".utf8)) }

        let step = launch(destination: URL(string: "https://\(host)/chat/s1"))

        XCTAssertEqual(step, .load(URL(string: handoff)!), "no .signIn: the auth session never starts")
        XCTAssertEqual(calls(), ["POST \(host) /api/app/handoff"])
        XCTAssertEqual(StubURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer bearer-l")
        XCTAssertEqual(store.token(for: host), "bearer-l")
    }

    func testRevokedBearerFallsBackToSignInAndIsRemoved() {
        XCTAssertTrue(store.store("bearer-old", for: host))
        StubURLProtocol.respond = { _ in (401, Data("{\"error\":\"unauthorized\"}".utf8)) }

        XCTAssertEqual(launch(destination: nil), .signIn)
        XCTAssertEqual(calls(), ["POST \(host) /api/app/handoff"])
        XCTAssertNil(store.token(for: host), "the stale bearer is removed")
    }

    /// In memory, so these run unsigned (CI) as well.
    private final class Tokens: MutableTokenStore {
        var bearer: String?
        init(_ bearer: String?) { self.bearer = bearer }
        func token(for host: String) -> String? { bearer }
        func remove(for host: String) { bearer = nil }
    }

    private func launch(_ tokens: Tokens, destination: URL? = nil) -> LaunchStep? {
        var step: LaunchStep?
        let done = expectation(description: "launch")
        let client = BurrowAPIClient(session: StubURLProtocol.session(), tokens: tokens)
        InstallLauncher(client: client, tokens: tokens).start(install: Install(host: host), destination: destination) {
            step = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        return step
    }

    /// Task 01a2acb1: loading the page without a cookie sent a signed-in
    /// person to the sign-in window.
    func testEveryFailureButA401KeepsTheBearerAndNeitherSignsInNorLoadsThePage() {
        let tokens = Tokens("bearer-k")
        for status in [400, 403, 404, 429, 500, 502, 503, 504] {
            StubURLProtocol.respond = { _ in (status, Data()) }
            XCTAssertEqual(launch(tokens, destination: URL(string: "https://\(host)/chat/s1")), .cantReach, "\(status)")
            XCTAssertEqual(tokens.bearer, "bearer-k", "\(status) keeps the bearer")
        }
        for code in [URLError.Code.notConnectedToInternet, .timedOut, .cannotConnectToHost, .networkConnectionLost] {
            StubURLProtocol.fail = { _ in URLError(code) }
            XCTAssertEqual(launch(tokens), .cantReach, "\(code)")
            XCTAssertEqual(tokens.bearer, "bearer-k", "\(code) keeps the bearer")
        }
    }

    func testA401ForgetsTheBearerAndSignsIn() {
        let tokens = Tokens("bearer-old")
        StubURLProtocol.respond = { _ in (401, Data("{\"error\":\"unauthorized\"}".utf8)) }
        XCTAssertEqual(launch(tokens), .signIn)
        XCTAssertNil(tokens.bearer)
    }

    func testTheHandoffDoesNotWaitAMinuteForAnAnswer() {
        StubURLProtocol.respond = { _ in (503, Data()) }
        _ = launch(Tokens("bearer-t"))
        XCTAssertEqual(StubURLProtocol.requests.first?.timeoutInterval, 15)
    }

    func testNoBearerSignsInWithNoRequest() {
        XCTAssertEqual(launch(destination: nil), .signIn)
        XCTAssertEqual(calls(), [])
    }

    func testHandoffOnAnotherHostIsRefused() {
        XCTAssertTrue(store.store("bearer-l", for: host))
        StubURLProtocol.respond = { _ in (200, Data("{\"handoff_url\":\"https://evil.example/x\"}".utf8)) }
        XCTAssertEqual(launch(destination: nil), .cantReach, "neither loaded nor taken for a sign-out")
        XCTAssertEqual(store.token(for: host), "bearer-l")
    }

    func testHandoffPathIsTheLocalPathAndQuery() {
        let h = "burrow.example.com"
        XCTAssertEqual(InstallLauncher.localPath(of: URL(string: "https://\(h)/chat/s1?message=m1"), on: h), "/chat/s1?message=m1")
        XCTAssertNil(InstallLauncher.localPath(of: URL(string: "https://\(h)/"), on: h))
        XCTAssertNil(InstallLauncher.localPath(of: URL(string: "https://\(h)"), on: h))
        XCTAssertNil(InstallLauncher.localPath(of: URL(string: "https://other.example/chat"), on: h))
        XCTAssertNil(InstallLauncher.localPath(of: nil, on: h))
    }
}

/// Opening an install that can't be reached (task 01a2acb1), with the clock
/// and the answers in the test's hands.
final class InstallOpenerTests: XCTestCase {
    private let install = Install(host: "burrow.example.com")
    private let page = URL(string: "https://burrow.example.com/chat/s1?message=m1")!
    private let handoff = URL(string: "https://burrow.example.com/auth/app/handoff?code=c")!

    private var time = Date(timeIntervalSince1970: 0)
    private var asked: [URL?] = []
    private var answers: [(LaunchStep) -> Void] = []
    private var timers: [(at: Date, run: () -> Void)] = []
    private var loaded: [URL] = []
    private var signIns: [URL?] = []
    private var cantReach = 0
    private var opener: InstallOpener!

    override func setUp() {
        super.setUp()
        opener = InstallOpener(
            start: { [unowned self] _, destination, completion in
                asked.append(destination)
                answers.append(completion)
            },
            schedule: { [unowned self] delay, block in timers.append((time.addingTimeInterval(delay), block)) },
            now: { [unowned self] in time })
        opener.onLoad = { [unowned self] in loaded.append($0) }
        opener.onSignIn = { [unowned self] _, url in signIns.append(url) }
        opener.onCantReach = { [unowned self] _ in cantReach += 1 }
    }

    private func answer(_ step: LaunchStep, after seconds: TimeInterval = 0) {
        time += seconds
        answers.last?(step)
    }

    /// Moves the clock on; every timer that is due runs, and each new try is
    /// answered at once with `step`.
    private func pass(_ seconds: TimeInterval, answering step: LaunchStep) {
        let end = time + seconds
        while let next = timers.indices.filter({ timers[$0].at <= end }).min(by: { timers[$0].at < timers[$1].at }) {
            let timer = timers.remove(at: next)
            time = max(time, timer.at)
            let tries = asked.count
            timer.run()
            if asked.count > tries { answer(step) }
        }
        time = end
    }

    func testOneFailureHealsQuietlyOnThePageThatWasAskedFor() {
        opener.open(install, at: page)
        answer(.cantReach)
        XCTAssertEqual(cantReach, 0, "a single quick failure shows nothing")
        pass(1, answering: .load(handoff))
        XCTAssertEqual(asked, [page, page])
        XCTAssertEqual(loaded, [handoff])
        XCTAssertEqual(cantReach, 0)
        XCTAssertTrue(signIns.isEmpty)
    }

    func testTwoMinutesAwayShowsCantReachNeverSignsInAndThenOpensThePage() {
        opener.open(install, at: page)
        answer(.cantReach)
        pass(119, answering: .cantReach)
        XCTAssertGreaterThan(cantReach, 0)
        XCTAssertTrue(signIns.isEmpty, "the sign-in window never opens by itself")
        XCTAssertTrue(loaded.isEmpty, "nor is a page loaded without a cookie")
        XCTAssertEqual(asked.count, 8, "at 0, 1, 3, 7, 15, 30, 60 and 90 s")

        pass(30, answering: .load(handoff))
        XCTAssertEqual(loaded, [handoff], "it opens by itself")
        XCTAssertEqual(Set(asked), [page], "the page from the notification is not forgotten")
        opener.pageFinished()
        let tries = asked.count
        pass(600, answering: .cantReach)
        XCTAssertEqual(asked.count, tries, "opened: nothing keeps asking")
    }

    func testAnAnswerThatTakesLongShowsCantReachAtOnce() {
        opener.open(install, at: nil)
        answer(.cantReach, after: 15)
        XCTAssertEqual(cantReach, 1)
    }

    func testA401SignsInAtOnceAlsoAfterFailures() {
        opener.open(install, at: page)
        answer(.signIn)
        XCTAssertEqual(signIns, [page])
        XCTAssertEqual(cantReach, 0)

        opener.open(install, at: page)
        answer(.cantReach)
        pass(1, answering: .signIn)
        XCTAssertEqual(signIns, [page, page])
        pass(600, answering: .cantReach)
        XCTAssertEqual(asked.count, 3, "the retries end there")
    }

    func testTryAgainAsksNowAndDropsTheWaitingTimer() {
        opener.open(install, at: page)
        answer(.cantReach)
        pass(1, answering: .cantReach)
        opener.retryNow()
        XCTAssertEqual(asked.count, 3)
        opener.retryNow()
        XCTAssertEqual(asked.count, 3, "one try at a time")
        answer(.load(handoff))
        opener.retryNow()
        pass(600, answering: .cantReach)
        XCTAssertEqual(asked.count, 3)
        XCTAssertEqual(loaded, [handoff])
    }

    func testAnotherOpenReplacesTheOneThatWaits() {
        opener.open(install, at: nil)
        let first = answers[0]
        opener.open(install, at: page)
        first(.load(handoff))
        XCTAssertTrue(loaded.isEmpty, "a late answer to the older try is dropped")
        answer(.cantReach)
        pass(1, answering: .load(handoff))
        XCTAssertEqual(asked, [nil, page, page])
    }

    func testCancelEndsTheRetries() {
        opener.open(install, at: page)
        answer(.cantReach)
        opener.cancel()
        pass(600, answering: .load(handoff))
        opener.retryNow()
        XCTAssertEqual(asked.count, 1)
        XCTAssertTrue(loaded.isEmpty)
    }

    func testAOneTimeURLThatIsRefusedIsAskedForAgain() {
        opener.open(install, at: page)
        answer(.load(handoff))
        XCTAssertTrue(opener.handoffFailed())
        XCTAssertEqual(asked.count, 1, "after a pause, not at once")
        pass(1, answering: .load(handoff))
        XCTAssertEqual(asked, [page, page])
        opener.pageFinished()
        XCTAssertFalse(opener.handoffFailed(), "nothing is being opened any more")
    }

    func testALostCookieReturnsToThePage() {
        opener.signInRequested(install, page: page)
        XCTAssertEqual(asked, [page])
        XCTAssertTrue(signIns.isEmpty)
    }

    func testALoginRequestWhileATryWaitsChangesNothing() {
        opener.open(install, at: page)
        answer(.cantReach)
        opener.signInRequested(install, page: nil)
        XCTAssertEqual(asked.count, 1)
        pass(1, answering: .load(handoff))
        opener.signInRequested(install, page: nil)
        XCTAssertTrue(signIns.isEmpty, "the old page asked, before the new session existed")
        XCTAssertEqual(asked, [page, page])
    }

    func testAHandoffThatDoesNotTakeTriesTheStartPageThenSignsIn() {
        opener.open(install, at: page)
        answer(.load(handoff))
        opener.handoffRedeemed()
        opener.signInRequested(install, page: page)
        XCTAssertEqual(asked, [page, nil])
        XCTAssertTrue(signIns.isEmpty)
        answer(.load(handoff))
        opener.handoffRedeemed()
        opener.signInRequested(install, page: nil)
        XCTAssertEqual(asked.count, 2, "no loop")
        XCTAssertEqual(signIns, [nil])
    }

    func testWantedPageIsTheLastPageOfTheInstallNeverASignInPage() {
        let h = "burrow.example.com"
        func next(_ current: URL?, _ seen: String?) -> URL? { WantedPage.next(current, seen: seen.flatMap(URL.init(string:)), host: h) }
        XCTAssertEqual(next(nil, page.absoluteString), page)
        for other in ["https://\(h)/auth/login", "https://\(h)/auth/app/handoff?code=c", "https://other.example/x", "capacitor://localhost/", nil] {
            XCTAssertEqual(next(page, other), page, other ?? "nil")
        }
    }

    func testOnlyAnErrorOnTheOneTimeURLItselfIsRefused() {
        func refused(_ path: String, _ status: Int, main: Bool = true) -> Bool {
            let response = HTTPURLResponse(url: URL(string: "https://h.example\(path)")!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return WebLoadTracingDelegate.isRefusedHandoff(response, isMainFrame: main)
        }
        XCTAssertTrue(refused("/auth/app/handoff?code=c", 503))
        XCTAssertTrue(refused("/auth/app/handoff?code=c", 401), "used up or expired")
        XCTAssertFalse(refused("/auth/app/handoff?code=c", 200))
        XCTAssertFalse(refused("/chat", 503))
        XCTAssertFalse(refused("/auth/app/handoff", 503, main: false))
    }

    /// The tap that launches the app comes between `viewDidLoad` and
    /// `viewDidAppear`. Its page must wait there, not be opened and then
    /// replaced by the start page.
    @MainActor
    func testATapThatLaunchesTheAppWaitsUntilTheShellHasStarted() {
        let router = NotificationRouter.shared
        let (handler, openWeb, intents) = (router.openHandler, CallController.shared.openWeb, IntentNavigator.handler)
        defer {
            router.openHandler = handler
            CallController.shared.openWeb = openWeb
            IntentNavigator.handler = intents
        }
        router.openHandler = nil
        let shell = BurrowBridgeViewController()
        shell.loadViewIfNeeded()
        XCTAssertNil(router.openHandler, "loaded, not started: the router keeps the tap")
    }
}
