import XCTest

@testable import App

final class BurrowAPIClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.begin(self)
    }

    private func client(_ tokens: [String: String]) -> BurrowAPIClient {
        BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: tokens))
    }

    private func spacesJSON() -> Data {
        Data(
            """
            {"spaces":[{"id":"s1","name":"Internal Legacy Globex","slug":"globex","kind":"channel",
              "agents":[{"id":"a1","name":"Saru","slug":"saru"}]}]}
            """.utf8)
    }

    // MARK: Not signed in: no network

    func testMissingTokenGivesNotSignedInWithNoRequest() {
        let install = Install(host: "burrow.example.net")
        let defaultsName = "ShareSheetModelTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: defaultsName) }
        let model = ShareSheetModel(install: install, client: client([:]), lastSpace: UserDefaults(suiteName: defaultsName))

        model.start()

        XCTAssertEqual(model.phase, .notSignedIn)
        XCTAssertFalse(model.canSend)
        // Give any stray task a chance to reach the stub before counting.
        let settle = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settle.fulfill() }
        wait(for: [settle], timeout: 2)
        XCTAssertEqual(StubURLProtocol.requests.count, 0, "a signed-out share sheet makes no network call")
        XCTAssertEqual(
            ShareSheetModel.notSignedInText,
            "Sign in to Burrow first. Open the Burrow app, sign in, then share again.")
    }

    func testNoSelectedInstallIsNotSignedIn() {
        let model = ShareSheetModel(install: nil, client: client(["burrow.example.net": "tok"]))
        model.start()
        XCTAssertEqual(model.phase, .notSignedIn)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testEveryRouteRefusesWithoutATokenAndSendsNothing() {
        let api = client([:])
        let group = expectation(description: "all")
        group.expectedFulfillmentCount = 4
        api.spaces(host: "b.example.com") { if case .failure(BurrowAPIClient.Failure.notSignedIn) = $0 { group.fulfill() } }
        api.counts(host: "b.example.com") { if case .failure(BurrowAPIClient.Failure.notSignedIn) = $0 { group.fulfill() } }
        api.postJSON(host: "b.example.com", path: "/api/app/devices", json: [:]) {
            if case .failure(BurrowAPIClient.Failure.notSignedIn) = $0 { group.fulfill() }
        }
        api.sendMessage(host: "b.example.com", spaceID: "s1", form: SharePayload.text("hi").form(message: "", agentID: nil)) {
            if case .failure(BurrowAPIClient.Failure.notSignedIn) = $0 { group.fulfill() }
        }
        wait(for: [group], timeout: 5)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    // MARK: Install isolation

    /// A token for install A is never sent to install B: with only A signed
    /// in, every call to B is refused before a request exists; with both
    /// signed in, B's requests carry B's token and only B's.
    func testInstallATokenIsNeverSentToInstallB() {
        let a = "a.example.com"
        let b = "b.example.com"

        // A is used FIRST, so a client that remembered "the" session (a
        // static, a cached last token, a current-install field) would have
        // A's bearer in hand when B is asked for. Without this call the
        // refusal below passes against exactly that bug (mutation b,
        // stage 4 evidence).
        let onlyA = client([a: "token-for-a"])
        let usedA = expectation(description: "A used")
        onlyA.counts(host: a) { _ in usedA.fulfill() }
        wait(for: [usedA], timeout: 5)
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url?.host }, [a])

        let refused = expectation(description: "B refused")
        refused.expectedFulfillmentCount = 2
        onlyA.counts(host: b) { if case .failure(BurrowAPIClient.Failure.notSignedIn) = $0 { refused.fulfill() } }
        onlyA.spaces(host: b) { if case .failure(BurrowAPIClient.Failure.notSignedIn) = $0 { refused.fulfill() } }
        wait(for: [refused], timeout: 5)
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url?.host }, [a], "nothing goes to B without B's own token")
        StubURLProtocol.reset()

        StubURLProtocol.respond = { request in
            request.url?.path == "/api/app/spaces"
                ? (200, self.spacesJSON()) : (200, Data(#"{"approvals":1,"tasks":2,"as_of":"2026-10-04T23:00:00.123456Z"}"#.utf8))
        }
        let both = client([a: "token-for-a", b: "token-for-b"])
        let sent = expectation(description: "sent")
        sent.expectedFulfillmentCount = 4
        both.counts(host: b) { _ in sent.fulfill() }
        both.spaces(host: a) { _ in sent.fulfill() }
        both.sendMessage(host: b, spaceID: "s1", form: SharePayload.text("hi").form(message: "", agentID: nil)) { _ in sent.fulfill() }
        both.postJSON(host: a, path: "/api/app/devices", json: ["x": 1]) { _ in sent.fulfill() }
        wait(for: [sent], timeout: 5)

        let requests = StubURLProtocol.requests
        XCTAssertEqual(requests.count, 4)
        for request in requests {
            let host = request.url?.host
            let auth = request.value(forHTTPHeaderField: "Authorization")
            XCTAssertEqual(auth, host == b ? "Bearer token-for-b" : "Bearer token-for-a", "\(String(describing: request.url)) got the wrong bearer")
        }
        XCTAssertEqual(requests.filter { $0.url?.host == b }.count, 2)
    }

    // MARK: Decoding

    func testSpacesAndCountsDecode() {
        StubURLProtocol.respond = { request in
            request.url?.path == "/api/app/spaces"
                ? (200, self.spacesJSON())
                : (200, Data(#"{"approvals":3,"tasks":12,"as_of":"2026-10-04T23:00:00.123456Z"}"#.utf8))
        }
        let api = client(["a.example.com": "tok"])
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let done = expectation(description: "decoded")
        done.expectedFulfillmentCount = 2
        api.spaces(host: "a.example.com") { result in
            XCTAssertEqual(try? result.get().first?.agents.first?.name, "Saru")
            done.fulfill()
        }
        let now = { fetched }
        api.counts(host: "a.example.com", now: now) { result in
            // `as_of` is read too since task 01a1261e (no `unread` from this server).
            XCTAssertEqual(
                try? result.get(),
                BurrowCounts(
                    approvals: 3, tasks: 12, fetchedAt: fetched, unread: nil,
                    asOf: InstallUnreadStore.parseDate("2026-10-04T23:00:00.123456Z")))
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(
            StubURLProtocol.requests.compactMap { $0.url?.absoluteString }.sorted(),
            ["https://a.example.com/api/app/counts", "https://a.example.com/api/app/spaces"])
    }

    // MARK: Share sheet states

    private func signedInModel(_ defaultsName: String) -> ShareSheetModel {
        ShareSheetModel(
            install: Install(host: "a.example.com"), client: client(["a.example.com": "tok"]),
            lastSpace: UserDefaults(suiteName: defaultsName))
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeout: TimeInterval = 5) {
        let exp = expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)
        wait(for: [exp], timeout: timeout)
    }

    func testLoadingThenReadyThenFailedKeepsEverything() {
        let name = "ShareSheetModelTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: name) }
        StubURLProtocol.respond = { request in
            request.url?.path == "/api/app/spaces" ? (200, self.spacesJSON()) : (500, Data())
        }
        let model = signedInModel(name)
        model.payload = .url(URL(string: "https://example.com")!)
        model.start()
        XCTAssertEqual(model.phase, .loadingSpaces)
        XCTAssertFalse(model.canSend, "Send is disabled while spaces load")

        waitFor { model.phase == .ready }
        model.selectedSpaceID = "s1"
        model.selectedAgentID = "a1"
        model.message = "look"
        XCTAssertTrue(model.canSend)

        model.send {}
        XCTAssertEqual(model.phase, .sending)
        XCTAssertTrue(model.fieldsLocked)
        waitFor { model.banner == .sendFailed }

        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.message, "look", "nothing the person entered is cleared")
        XCTAssertEqual(model.selectedSpaceID, "s1")
        XCTAssertEqual(model.selectedAgentID, "a1")
        XCTAssertEqual(model.payload, .url(URL(string: "https://example.com")!))
        XCTAssertEqual(model.banner?.text, "Couldn't send. Your item is still here. Try again.")
    }

    /// Task 01a1934d: the server refuses a share to an agent before the
    /// person has seen the AI disclosure; the sheet says to open the app and
    /// keeps everything the person entered.
    func testAIDisclosureRefusalSaysOpenTheApp() {
        let name = "ShareSheetModelTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: name) }
        StubURLProtocol.respond = { request in
            request.url?.path == "/api/app/spaces"
                ? (200, self.spacesJSON()) : (403, Data(#"{"error":"ai_disclosure_required"}"#.utf8))
        }
        let model = signedInModel(name)
        model.payload = .text("hello")
        model.start()
        waitFor { model.phase == .ready }
        model.selectedSpaceID = "s1"
        model.message = "look"

        model.send {}
        waitFor { model.banner == .openAppFirst }

        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.message, "look")
        XCTAssertEqual(
            model.banner?.text,
            "Open Burrow to continue. Before your first message to an agent, Burrow shows how agents use what you send.")
    }

    /// Any other refusal keeps its old shape, so existing status matches hold.
    func testOtherRefusalsStayPlainStatuses() {
        StubURLProtocol.respond = { _ in (403, Data(#"{"error":"forbidden"}"#.utf8)) }
        let done = expectation(description: "done")
        client(["a.example.com": "tok"]).sendMessage(
            host: "a.example.com", spaceID: "s1", form: SharePayload.text("hi").form(message: "", agentID: nil)
        ) { result in
            if case .failure(BurrowAPIClient.Failure.status(403)) = result { done.fulfill() }
        }
        wait(for: [done], timeout: 5)
    }

    func testSentShowsTheSpaceThenCloses() {
        let name = "ShareSheetModelTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: name) }
        StubURLProtocol.respond = { request in
            request.url?.path == "/api/app/spaces" ? (200, self.spacesJSON()) : (201, Data("{}".utf8))
        }
        let model = signedInModel(name)
        model.payload = .text("hello")
        model.start()
        waitFor { model.phase == .ready }
        model.selectedSpaceID = "s1"

        let closed = expectation(description: "closed")
        model.send { closed.fulfill() }
        waitFor { model.phase == .sent(spaceName: "Internal Legacy Globex") }
        wait(for: [closed], timeout: ShareSheetModel.sentDwell + 2)

        let post = StubURLProtocol.requests.last
        XCTAssertEqual(post?.url?.path, "/api/app/spaces/s1/messages")
        XCTAssertEqual(post?.httpMethod, "POST")
        XCTAssertTrue(post?.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)

        // The space is remembered for the next share to this install.
        let again = signedInModel(name)
        again.start()
        waitFor { again.phase == .ready }
        XCTAssertEqual(again.selectedSpaceID, "s1")
    }
}
