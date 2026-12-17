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

    override func setUp() async throws {
        try XCTSkipIf(CallController.shared.meetingID != nil, "a call is up in the host app")
        savedOpenWeb = controller.openWeb
        savedOnCallEnded = controller.onCallEnded
        savedAPI = controller.api
        ended = []
        controller.openWeb = { _, _ in }
        controller.onCallEnded = { [weak self] in self?.ended.append($0) }
        StubURLProtocol.reset()
    }

    override func tearDown() async throws {
        if controller.meetingID != nil { controller.endCallForTesting() }
        controller.dismissEnded()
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

        // The Lock Screen Burrow button / app switcher: back from the background.
        controller.enteredForeground()
        controller.reopen()
        XCTAssertTrue(controller.presented)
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
    /// didBecomeActive observer, so everything else that observer does
    /// (VoIP re-registration, task 01a28136-cc8a) runs on EVERY becoming
    /// active. Before cc8a lands the observer calls only `reopen()`; the
    /// scan still holds it to having no condition at all. Once cc8a's
    /// `VoIPRegistrar.reregisterInterval` exists, the register call is
    /// required in the observer too.
    func testBecomingActiveAlwaysReRegistersVoIP() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(contentsOf: app.appendingPathComponent("App/BurrowBridgeViewController.swift"), encoding: .utf8)
        let registrar = try String(contentsOf: app.appendingPathComponent("App/Meetings/VoIPRegistrar.swift"), encoding: .utf8)
        let controllerSource = try String(contentsOf: app.appendingPathComponent("App/Meetings/CallController.swift"), encoding: .utf8)

        let block = try XCTUnwrap(Self.observerBlock(in: bridge, notification: "UIApplication.didBecomeActiveNotification"))
        XCTAssertTrue(block.contains("CallController.shared.reopen()"), block)
        XCTAssertFalse(block.contains("hiddenByUser"), "the gate belongs in reopen(), not the observer:\n\(block)")
        for keyword in ["if ", "guard ", "switch ", "? "] {
            XCTAssertFalse(block.contains(keyword), "the didBecomeActive observer must stay unconditional (\(keyword)):\n\(block)")
        }
        XCTAssertTrue(controllerSource.contains("guard !hiddenByUser else { return }"), "reopen() holds the gate")

        if registrar.contains("reregisterInterval") {
            XCTAssertTrue(
                block.contains("VoIPRegistrar.shared.registerWithSignedInInstalls()"),
                "cc8a is in: the observer re-registers VoIP on every becoming active:\n\(block)")
        }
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
                Thread.sleep(forTimeInterval: 4)
                return (500, Data("{}".utf8))
            }
            return (200, Data("{}".utf8))
        }

        XCTAssertEqual(controller.start(host: host, meetingID: "m1", donates: false), .starting)
        controller.leave()
        XCTAssertEqual(ended, ["m1"])
        XCTAssertEqual(controller.start(host: host, meetingID: "m2", donates: false), .starting)

        // m1's join fails while m2 is the call.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(controller.meetingID, "m2", "m1's late failure ended the new call")
        XCTAssertEqual(ended, ["m1"])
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
