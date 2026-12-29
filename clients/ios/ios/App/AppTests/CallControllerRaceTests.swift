import XCTest

@testable import App

/// Task 01a28136 stage 2: the call controller's races and the hidden call
/// screen. Drives `CallController.shared` without CallKit or LiveKit, so
/// each test skips when the host app has a real call up.
@MainActor
final class CallControllerRaceTests: XCTestCase {
    private var controller: CallController { CallController.shared }
    private var savedOpenWeb: ((String, String) -> Void)?
    private var savedOnCallEnded: ((String) -> Void)?
    private var savedAPI = MeetingAPI()
    private var ended: [String] = []

    private let host = "race.example.com"
    private let dm = MeetingJoin.Meeting(
        id: "c1", slug: "call-abc123", name: "Call", spaceID: "s-dm", status: "live", kind: "dm_call", chatPath: "/chat/dm-seg")
    private let meeting = MeetingJoin.Meeting(
        id: "m1", slug: "design-review", name: "Design review", spaceID: "s1", status: "live", kind: "meeting")

    override func setUp() async throws {
        try XCTSkipIf(CallController.shared.meetingID != nil, "a call is up in the host app")
        savedOpenWeb = controller.openWeb
        savedOnCallEnded = controller.onCallEnded
        savedAPI = controller.api
        ended = []
        // The shell's web view: the page openWeb asks for is the page it shows.
        controller.openWeb = { [weak self] host, path in self?.navigate(host, path) }
        controller.onCallEnded = { [weak self] in self?.ended.append($0) }
        StubURLProtocol.begin(self)
    }

    override func tearDown() async throws {
        if controller.meetingID != nil { controller.endCallForTesting() }
        controller.dismissEnded()
        controller.webPageChanged(nil)
        controller.enteredForeground()
        controller.openWeb = savedOpenWeb
        controller.onCallEnded = savedOnCallEnded
        controller.api = savedAPI
        StubURLProtocol.respond = { _ in (200, Data("{}".utf8)) }
    }

    // MARK: Item 1: "Open chat" then becoming active

    func testBecomingActiveAfterOpenChatDoesNotReopen() {
        controller.setCallForTesting(meetingID: "c1", callUUID: nil)
        controller.remember(dm, host: host)
        controller.reopen()
        XCTAssertTrue(controller.presented, "control: becoming active with a call up shows it")

        controller.openCallPage()
        XCTAssertFalse(controller.presented)
        XCTAssertTrue(controller.hiddenByUser)

        // Control Center opened and closed while in the chat.
        controller.reopen()
        XCTAssertFalse(controller.presented, "becoming active must not undo Open chat")

        // The Lock Screen Burrow button / app switcher, after moving on to
        // another chat: back from the background shows the call. (Task
        // 01a2bd9f: still on the call's own chat, it does not; see below.)
        navigate(host, "/chat/elsewhere")
        controller.enteredForeground()
        controller.reopen()
        XCTAssertTrue(controller.presented)
    }

    private func navigate(_ host: String, _ path: String) {
        controller.webPageChanged(URL(string: "https://\(host)\(path)"))
    }

    // MARK: Task 01a2bd9f: back from the background, still on the call's page

    func testBackFromBackgroundOnTheMeetingPageDoesNotReopen() {
        controller.setCallForTesting(meetingID: "m1", callUUID: nil)
        controller.remember(meeting, host: host)
        controller.reopen()
        controller.openCallPage()
        XCTAssertEqual(controller.webPage?.path, "/meetings/design-review", "control: Open full meeting opened the page")

        controller.enteredForeground()
        controller.reopen()
        XCTAssertFalse(controller.presented, "still on the meeting page: the native screen must not come back over it")
        XCTAssertTrue(controller.hiddenByUser)
    }

    func testBackFromBackgroundAfterLeavingTheMeetingPageReopens() {
        controller.setCallForTesting(meetingID: "m1", callUUID: nil)
        controller.remember(meeting, host: host)
        controller.openCallPage()
        navigate(host, "/chat")

        controller.enteredForeground()
        controller.reopen()
        XCTAssertTrue(controller.presented, "navigated elsewhere in Burrow: back from the background shows the call")
    }

    func testTheSamePathOnAnotherInstallIsNotTheCallPage() {
        controller.setCallForTesting(meetingID: "m1", callUUID: nil)
        controller.remember(meeting, host: host)
        controller.openCallPage()
        navigate("other.example.com", "/meetings/design-review")

        controller.enteredForeground()
        controller.reopen()
        XCTAssertTrue(controller.presented, "another install's page is not this call's page")
    }

    func testBackFromBackgroundOnTheDMChatDoesNotReopen() {
        controller.setCallForTesting(meetingID: "c1", callUUID: nil)
        controller.remember(dm, host: host)
        controller.openCallPage()
        XCTAssertEqual(controller.webPage?.path, "/chat/dm-seg", "control: Open chat opened the DM's chat")

        controller.enteredForeground()
        controller.reopen()
        XCTAssertFalse(controller.presented, "still on the DM's chat: Open chat is not undone")
    }

    func testARingBannerShowsACallHiddenOnItsPage() {
        controller.setCallForTesting(meetingID: "m1", callUUID: nil)
        controller.remember(meeting, host: host)
        controller.openCallPage()
        controller.enteredForeground()
        controller.show()
        XCTAssertTrue(controller.presented)
        XCTAssertFalse(controller.hiddenByUser)
    }

    func testARingBannerShowsAHiddenCall() {
        controller.setCallForTesting(meetingID: "c1", callUUID: nil)
        controller.remember(dm, host: host)
        controller.openCallPage()
        controller.show()
        XCTAssertTrue(controller.presented)
        XCTAssertFalse(controller.hiddenByUser)
    }

    /// Moore's binding note: the gate lives in `reopen()`, never in the
    /// didBecomeActive path, so everything else it does (VoIP
    /// re-registration, task 01a28136-cc8a) runs on EVERY becoming active.
    /// Since cc8a the observer hands off to `handleBecameActive`, which
    /// re-registers VoIP and then calls `reopen()`; the scan follows that
    /// hand-off and holds both the observer and that function to having no
    /// condition at all. Before cc8a the observer called `reopen()` itself.
    func testBecomingActiveAlwaysReRegistersVoIP() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(contentsOf: app.appendingPathComponent("App/BurrowBridgeViewController.swift"), encoding: .utf8)
        let registrar = try String(contentsOf: app.appendingPathComponent("App/Meetings/VoIPRegistrar.swift"), encoding: .utf8)
        let controllerSource = try String(contentsOf: app.appendingPathComponent("App/Meetings/CallController.swift"), encoding: .utf8)

        let observer = try XCTUnwrap(Self.observerBlock(in: bridge, notification: "UIApplication.didBecomeActiveNotification"))
        var paths = [observer]
        if observer.contains("Self.handleBecameActive()") {
            let handler = try XCTUnwrap(
                Self.functionSource(in: bridge, signature: "static func handleBecameActive("), "handleBecameActive not found")
            XCTAssertTrue(
                handler.signature.contains("reopenCall: @MainActor () -> Void = { CallController.shared.reopen() }"),
                "handleBecameActive reopens the call by default:\n\(handler.signature)")
            XCTAssertTrue(handler.body.contains("reopenCall()"), handler.body)
            if registrar.contains("reregisterInterval") {
                XCTAssertTrue(handler.signature.contains("registrar: VoIPRegistrar = .shared"), handler.signature)
                XCTAssertTrue(
                    handler.body.contains("registrar.registerWithSignedInInstalls()"),
                    "cc8a is in: becoming active re-registers VoIP every time:\n\(handler.body)")
            }
            paths.append(handler.body)
        } else {
            XCTAssertTrue(observer.contains("CallController.shared.reopen()"), observer)
            if registrar.contains("reregisterInterval") {
                XCTAssertTrue(
                    observer.contains("VoIPRegistrar.shared.registerWithSignedInInstalls()"),
                    "cc8a is in: the observer re-registers VoIP on every becoming active:\n\(observer)")
            }
        }
        for block in paths {
            XCTAssertFalse(block.contains("hiddenByUser"), "the gate belongs in reopen(), not the observer:\n\(block)")
            for keyword in ["if ", "guard ", "switch ", "? "] {
                XCTAssertFalse(block.contains(keyword), "becoming active must stay unconditional (\(keyword)):\n\(block)")
            }
        }
        XCTAssertTrue(controllerSource.contains("guard !hiddenByUser else { return }"), "reopen() holds the gate")
    }

    /// A function's parameter list and body, found by its `signature`
    /// prefix: the parameters run to the matching `)`, the body is the
    /// first brace block after them (default-argument closures included in
    /// the parameters, not mistaken for the body).
    static func functionSource(in source: String, signature: String) -> (signature: String, body: String)? {
        guard let start = source.range(of: signature) else { return nil }
        var depth = 1
        var index = start.upperBound
        while index < source.endIndex, depth > 0 {
            switch source[index] {
            case "(": depth += 1
            case ")": depth -= 1
            default: break
            }
            index = source.index(after: index)
        }
        guard depth == 0 else { return nil }
        let parameters = String(source[start.lowerBound..<index])
        guard let body = observerBlock(in: source, notification: parameters) else { return nil }
        return (parameters, body)
    }

    /// The body of the `addObserver(forName: <notification>, ...)` closure.
    static func observerBlock(in source: String, notification: String) -> String? {
        guard let name = source.range(of: notification),
            let open = source.range(of: "{", range: name.upperBound..<source.endIndex)
        else { return nil }
        var depth = 0
        var index = open.lowerBound
        while index < source.endIndex {
            switch source[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(source[open.upperBound..<index]) }
            default: break
            }
            index = source.index(after: index)
        }
        return nil
    }

    // MARK: Item 2: a late deactivate from the previous call

    func testLateDeactivateFromPreviousCallIsIgnored() {
        let previous = UUID()
        let next = UUID()

        controller.setCallForTesting(meetingID: "a", callUUID: previous)
        XCTAssertTrue(controller.audioSessionActivated())
        XCTAssertTrue(controller.audioActive)
        controller.endCallForTesting()
        XCTAssertFalse(controller.audioActive, "finish resets the audio flag")

        // The next call is up before CallKit's deactivation of the last one lands.
        controller.setCallForTesting(meetingID: "b", callUUID: next)
        XCTAssertFalse(controller.audioSessionDeactivated(), "the ended call's deactivation must not touch the new call")

        // Control: the new call's own activate/deactivate apply.
        XCTAssertTrue(controller.audioSessionActivated())
        XCTAssertTrue(controller.audioSessionDeactivated())
        XCTAssertFalse(controller.audioActive)
    }

    // MARK: Item 3: a stale start failure

    func testStaleStartFailureDoesNotFinishNewCall() async throws {
        controller.api = MeetingAPI(
            client: BurrowAPIClient(session: StubURLProtocol.session(), tokens: MemoryTokenStore(tokens: [host: "t"])))
        StubURLProtocol.respond = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/m1/join") {
                Thread.sleep(forTimeInterval: 0.3)
                return (500, Data("{}".utf8))
            }
            if path.hasSuffix("/m2/join") {
                Thread.sleep(forTimeInterval: 3)
                return (500, Data("{}".utf8))
            }
            return (200, Data("{}".utf8))
        }

        XCTAssertEqual(controller.start(host: host, meetingID: "m1", donates: false), .starting)
        controller.leave()
        XCTAssertEqual(ended, ["m1"])
        // Stub answers can share one loading thread (a sleeping answer
        // holds up the rest), so m2 starts only once m1's join is in: its
        // 0.3 s answer is then first in line, and lands while m2 is the call.
        try await waitForRequest("/m1/join")
        XCTAssertEqual(controller.start(host: host, meetingID: "m2", donates: false), .starting)

        // m1's join fails while m2 is the call.
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertEqual(controller.meetingID, "m2", "m1's late failure ended the new call")
        XCTAssertEqual(ended, ["m1"])

        // Every request this test made is in, and m2's own failure (3 s)
        // ends m2, before the test hands the stub to the next one.
        try await waitForRequest("/m1/leave")
        try await waitForRequest("/m2/join")
        let deadline = Date().addingTimeInterval(10)
        while controller.meetingID != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(controller.meetingID, "m2's own join failure ends m2")
    }

    /// Waits (up to 10 s) until a stub request whose path ends with
    /// `suffix` has been made.
    private func waitForRequest(_ suffix: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !StubURLProtocol.requests.contains(where: { ($0.url?.path ?? "").hasSuffix(suffix) }), Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(
            StubURLProtocol.requests.contains(where: { ($0.url?.path ?? "").hasSuffix(suffix) }),
            "no request to \(suffix)", file: file, line: line)
    }

    // MARK: Item 4: the first mute update after publishing

    func testFirstMuteUpdateAfterPublishIsLocal() throws {
        var expiries: [() -> Void] = []
        let tokens = LocalMuteTokens { _, work in expiries.append(work) }

        // connect(): the first publish takes a token before asking the SDK.
        let publish = tokens.begin()
        XCTAssertTrue(tokens.consume(), "the first update after publishing is ours, not a host mute")
        tokens.expire(publish)
        XCTAssertFalse(tokens.consume(), "a later update with nothing in flight is the host's")

        // Overlapping changes: the first one failing keeps the second's token.
        let first = tokens.begin()
        let second = tokens.begin()
        tokens.end(first)
        XCTAssertTrue(tokens.consume())
        tokens.expire(second)

        // A change whose update never arrives stops counting once it expires.
        let silent = tokens.begin()
        tokens.expire(silent)
        for expiry in expiries { expiry() }
        XCTAssertFalse(tokens.consume(), "an expired change must not swallow a host mute")

        // And connect() takes that token BEFORE the first publish.
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let session = try String(contentsOf: app.appendingPathComponent("App/Meetings/MeetingSession.swift"), encoding: .utf8)
        let connect = try XCTUnwrap(session.range(of: "func connect("))
        let begin = try XCTUnwrap(session.range(of: "localMute.begin()", range: connect.upperBound..<session.endIndex))
        let firstPublish = try XCTUnwrap(session.range(of: "setMicrophone(enabled: true)", range: connect.upperBound..<session.endIndex))
        XCTAssertLessThan(begin.lowerBound, firstPublish.lowerBound)
    }
}
