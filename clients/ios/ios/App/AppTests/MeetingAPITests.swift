import XCTest

@testable import App

final class MeetingAPITests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.begin(self)
    }

    private func api(_ tokens: [String: String]) -> MeetingAPI {
        MeetingAPI(client: BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: tokens)))
    }

    private let joinJSON = Data(
        """
        {"token":"lk-jwt-sentinel","url":"wss://lk.example.com","room_name":"space-s1","identity":"user:u1",
         "meeting":{"id":"m1","slug":"design-review","name":"Design review","space_id":"s1","status":"live",
                    "started_at":"2026-10-06T14:00:00Z"}}
        """.utf8)

    func testJoinPostsWithTheHostsBearerAndDecodes() async throws {
        StubURLProtocol.respond = { _ in (200, self.joinJSON) }
        let join = try await api(["a.example.com": "bearer-a", "b.example.com": "bearer-b"])
            .join(host: "b.example.com", meetingID: "m1")

        XCTAssertEqual(join.token, "lk-jwt-sentinel")
        XCTAssertEqual(join.url, "wss://lk.example.com")
        XCTAssertEqual(join.roomName, "space-s1")
        XCTAssertEqual(join.identity, "user:u1")
        XCTAssertEqual(join.meeting, .init(id: "m1", slug: "design-review", name: "Design review", spaceID: "s1", status: "live"))

        let request = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://b.example.com/api/app/meetings/m1/join")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer bearer-b", "B's bearer, never A's")
    }

    func testTheJoinNeverDescribesItsToken() async throws {
        StubURLProtocol.respond = { _ in (200, self.joinJSON) }
        let join = try await api(["a.example.com": "t"]).join(host: "a.example.com", meetingID: "m1")
        XCTAssertFalse("\(join)".contains("lk-jwt-sentinel"))
        XCTAssertFalse(String(reflecting: join).contains("lk-jwt-sentinel"))
        XCTAssertTrue("\(join)".contains("space-s1"))
    }

    func testSignedOutMakesNoRequest() async {
        do {
            _ = try await api([:]).join(host: "a.example.com", meetingID: "m1")
            XCTFail("expected notSignedIn")
        } catch {
            XCTAssertEqual(error as? BurrowAPIClient.Failure, .notSignedIn)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 0)
    }

    func testRefusalsMapToFailures() async {
        let cases: [(Int, String, MeetingAPI.Failure)] = [
            (404, #"{"error":"not_found"}"#, .notFound),
            (409, #"{"error":"meeting_over"}"#, .meetingOver),
            (503, #"{"error":"meetings_unavailable"}"#, .unavailable),
            (422, #"{"error":"join_failed"}"#, .other(status: 422)),
        ]
        for (status, body, expected) in cases {
            StubURLProtocol.respond = { _ in (status, Data(body.utf8)) }
            do {
                _ = try await api(["a.example.com": "t"]).join(host: "a.example.com", meetingID: "m1")
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? MeetingAPI.Failure, expected)
            }
        }
    }

    func testLeavePostsToTheLeaveRoute() async throws {
        StubURLProtocol.respond = { _ in (204, Data()) }
        try await api(["a.example.com": "bearer-a"]).leave(host: "a.example.com", meetingID: "m 1")
        let request = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://a.example.com/api/app/meetings/m%201/leave")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer bearer-a")
        XCTAssertNil(StubURLProtocol.json(at: 0)?["disconnect_reason"], "an ordinary leave names no reason")
    }

    /// Task 01a2391c stage 6: a connection LiveKit dropped for the same
    /// person's newer one says so, so the server keeps their row open.
    func testAReplacedConnectionsLeaveNamesTheDuplicateIdentity() async throws {
        StubURLProtocol.respond = { _ in (204, Data()) }
        try await api(["a.example.com": "bearer-a"]).leave(host: "a.example.com", meetingID: "m1", replaced: true)
        XCTAssertEqual(StubURLProtocol.json(at: 0)?["disconnect_reason"] as? String, "duplicate_identity")
    }

    // MARK: Which page "Open full meeting" opens (task 01a27cea)

    private func meeting(_ json: String) throws -> MeetingJoin.Meeting {
        let body = #"{"token":"t","url":null,"room_name":"r","identity":"user:u1","meeting":"# + json + "}"
        return try JSONDecoder().decode(MeetingJoin.self, from: Data(body.utf8)).meeting
    }

    /// (1) A DM call opens its chat: the server's chat_path.
    func testADMCallOpensItsChatPath() throws {
        let m = try meeting(
            #"{"id":"c1","slug":"call-abc123","name":"Call","space_id":"s-dm","status":"live","kind":"dm_call","chat_path":"/chat/dm-seg"}"#)
        XCTAssertEqual(m.kind, "dm_call")
        XCTAssertEqual(m.chatPath, "/chat/dm-seg")
        XCTAssertTrue(m.opensChat)
        XCTAssertEqual(m.webPagePath, "/chat/dm-seg")
    }

    /// (2) A meeting still opens its meeting page.
    func testAMeetingOpensItsMeetingPage() throws {
        let m = try meeting(
            #"{"id":"m1","slug":"design-review","name":"Design review","space_id":"s1","status":"live","kind":"meeting","chat_path":"/chat/s1-seg"}"#)
        XCTAssertFalse(m.opensChat)
        XCTAssertEqual(m.webPagePath, "/meetings/design-review")
    }

    /// (3) An older server sends neither key: the join still decodes and
    /// the button keeps today's meeting page (it is not hidden).
    func testAJoinWithoutKindStillDecodesAndOpensTheMeetingPage() throws {
        let join = try JSONDecoder().decode(MeetingJoin.self, from: joinJSON)
        XCTAssertNil(join.meeting.kind)
        XCTAssertNil(join.meeting.chatPath)
        XCTAssertFalse(join.meeting.opensChat)
        XCTAssertEqual(join.meeting.webPagePath, "/meetings/design-review")
    }

    /// (4) A DM call without a chat_path (or one that is not a /chat/ path)
    /// opens the space by id, as "Open the space" does.
    func testADMCallWithoutAChatPathOpensTheSpaceByID() throws {
        let missing = try meeting(#"{"id":"c1","slug":"call-abc123","name":"Call","space_id":"s-dm","status":"live","kind":"dm_call"}"#)
        XCTAssertTrue(missing.opensChat)
        XCTAssertEqual(missing.webPagePath, "/chat/s-dm")
        let null = try meeting(
            #"{"id":"c1","slug":"call-abc123","name":"Call","space_id":"s-dm","status":"live","kind":"dm_call","chat_path":null}"#)
        XCTAssertEqual(null.webPagePath, "/chat/s-dm")
        let elsewhere = try meeting(
            #"{"id":"c1","slug":"call-abc123","name":"Call","space_id":"s-dm","status":"live","kind":"dm_call","chat_path":"/settings"}"#)
        XCTAssertEqual(elsewhere.webPagePath, "/chat/s-dm", "a server value never steers the shell off /chat/")
    }

    /// The controller hands the chat path to the shell for a DM call and the
    /// meeting page for a meeting, and only hides the screen.
    @MainActor
    func testOpenFullMeetingHandsTheShellTheCallsPage() throws {
        let controller = CallController.shared
        try XCTSkipIf(controller.meetingID != nil, "a call is up in the host app")
        let savedOpenWeb = controller.openWeb
        defer { controller.openWeb = savedOpenWeb }
        var opened: [String] = []
        controller.openWeb = { host, path in opened.append("\(host)\(path)") }

        controller.remember(
            .init(id: "c1", slug: "call-abc123", name: "Call", spaceID: "s-dm", status: "live", kind: "dm_call", chatPath: "/chat/dm-seg"),
            host: "a.example.com")
        XCTAssertTrue(controller.fullPageIsChat)
        controller.openFullMeeting()

        controller.remember(.init(id: "m1", slug: "design-review", name: "Design review", spaceID: "s1", status: "live", kind: "meeting"))
        XCTAssertFalse(controller.fullPageIsChat)
        controller.openFullMeeting()

        XCTAssertEqual(opened, ["a.example.com/chat/dm-seg", "a.example.com/meetings/design-review"])
        XCTAssertFalse(controller.presented)
    }
}
