import CallKit
import SwiftUI
import XCTest

@testable import App

/// The in-call screen's model and style (task 01a10db7 stage 4): the ring,
/// the row order, the copy and states of design canvas 01a11166.
final class InCallModelTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_791_000_000)
    private let saru = CallParticipant(id: "agent:saru", name: "Saru", isAgent: true)
    private let ada = CallParticipant(id: "user:ada", name: "Ada", isAgent: false)
    private let bo = CallParticipant(id: "user:bo", name: "Bo", isAgent: false)

    private func state(_ people: [CallParticipant], _ phase: CallPhase = .connected) -> CallState {
        var s = CallState()
        s.phase = phase
        s.meetingName = "Design review"
        s.participants = people
        s.hasConnected = true
        return s
    }

    private func speaking(_ p: CallParticipant, _ on: Bool = true) -> CallParticipant {
        var p = p
        p.isSpeaking = on
        return p
    }

    // MARK: The ring

    func testTheRingIsOnExactlyTheActiveSpeaker() {
        let m = InCallModel.make(state: state([saru, speaking(ada), bo]), elapsed: 12)
        XCTAssertEqual(m.ringed, ["user:ada"])
        XCTAssertEqual(m.people.filter(\.isSpeaking).map(\.name), ["Ada"])
    }

    func testNobodyIsRingedWhenTheRoomIsSilent() {
        XCTAssertEqual(InCallModel.make(state: state([saru, ada, bo]), elapsed: 12).ringed, [])
    }

    func testASpeakingAgentIsRingedAndAnswering() {
        let m = InCallModel.make(state: state([speaking(saru), ada]), elapsed: 12)
        XCTAssertEqual(m.ringed, ["agent:saru"])
        XCTAssertEqual(m.agents.first?.answering, "Saru is answering")
        XCTAssertNil(m.people.first { $0.name == "Ada" }?.answering, "people never read 'answering'")
    }

    // MARK: The "you" row (task 01a13c62 stage 1)

    /// The SFU's speaker update says WE speak: the "you" row rings, exactly
    /// as a remote speaker's does. It used to be hard-coded off.
    func testLocalSpeakingRingsYou() {
        var s = state([saru, ada])
        s.localSpeaking = true
        let m = InCallModel.make(state: s, elapsed: 12)
        XCTAssertEqual(m.ringed, ["you"])
        XCTAssertEqual(m.people.first?.isYou, true)
        XCTAssertEqual(m.people.first?.isSpeaking, true)
    }

    /// Reduced from the session's event, not set by hand: the same path the
    /// device takes.
    func testTheLocalSpeakingEventRingsYouAlongsideARemoteSpeaker() {
        var s = state([saru, speaking(ada)])
        s = CallState.reduce(s, .localParticipantChanged(identity: "user:me", isSpeaking: true))
        let m = InCallModel.make(state: s, elapsed: 12)
        XCTAssertEqual(Set(m.ringed), ["you", "user:ada"])
        // The ring moves; the list stays still.
        XCTAssertEqual(m.people.map(\.id), ["you", "user:ada"])
    }

    func testAMutedYouIsNotRinged() {
        var s = state([ada])
        s.localSpeaking = true
        s.isMuted = true
        let m = InCallModel.make(state: s, elapsed: 12)
        XCTAssertEqual(m.ringed, [])
        XCTAssertEqual(m.people.first?.isMuted, true)
    }

    func testASilentYouIsNotRinged() {
        let s = CallState.reduce(state([ada]), .localParticipantChanged(identity: "user:me", isSpeaking: false))
        XCTAssertEqual(InCallModel.make(state: s, elapsed: 12).ringed, [])
    }

    func testTheRingIsTheInfoSlotAtTwoPoints() {
        XCTAssertEqual(InCallStyle.ring, .info, "cyan marks live state; iOS primary is orange")
        XCTAssertNotEqual(InCallStyle.ring, .primary)
        XCTAssertEqual(InCallStyle.ringWidth, 2)
    }

    // MARK: Order

    /// The ring moves; the list stays still. Whoever speaks, the rows keep
    /// the participants' order: agents first, then You, then people.
    func testRowOrderIsStableAcrossSpeakerChanges() {
        let base = [saru, ada, bo]
        let silent = InCallModel.make(state: state(base), elapsed: 1)
        let expectedPeople = ["you", "user:ada", "user:bo"]
        XCTAssertEqual(silent.agents.map(\.id), ["agent:saru"])
        XCTAssertEqual(silent.people.map(\.id), expectedPeople)
        for speaker in base.indices {
            var people = base
            people[speaker].isSpeaking = true
            let m = InCallModel.make(state: state(people), elapsed: 1)
            XCTAssertEqual(m.agents.map(\.id), ["agent:saru"], "speaker \(speaker)")
            XCTAssertEqual(m.people.map(\.id), expectedPeople, "speaker \(speaker)")
        }
        // Bo speaking alone must not lift Bo above Ada.
        let m = InCallModel.make(state: state([saru, ada, speaking(bo)]), elapsed: 1)
        XCTAssertEqual(m.people.map(\.name), ["You", "Ada", "Bo"])
    }

    // MARK: States and copy

    func testConnectingShowsYouOnly() {
        var s = state([saru, ada], .connecting)
        s.hasConnected = false
        let m = InCallModel.make(state: s, elapsed: nil)
        XCTAssertEqual(m.status, "Connecting")
        XCTAssertEqual(m.statusKind, .connecting)
        XCTAssertEqual(m.agents, [])
        XCTAssertEqual(m.people.map(\.name), ["You"])
    }

    func testConnectedStatusIsTheClockAndTheHeadCount() {
        let m = InCallModel.make(state: state([saru, ada]), elapsed: 75)
        XCTAssertEqual(m.status, "1:15  ·  3 in meeting")
        XCTAssertEqual(m.title, "Design review")
        XCTAssertNil(m.aloneText)
        XCTAssertNil(m.recovery)
        XCTAssertFalse(m.dimsList)
    }

    func testAlone() {
        let m = InCallModel.make(state: state([], .alone), elapsed: 5)
        XCTAssertEqual(m.aloneText, "You're the only one here")
        XCTAssertEqual(m.status, "0:05  ·  1 in meeting")
    }

    func testReconnectingDimsTheList() {
        let m = InCallModel.make(state: state([ada], .reconnecting), elapsed: 30)
        XCTAssertEqual(m.status, "Reconnecting")
        XCTAssertTrue(m.dimsList)
        XCTAssertFalse(m.lostConnection)
        XCTAssertNil(m.recovery)
    }

    func testCouldNotReconnectOffersTryAgain() {
        let m = InCallModel.make(state: state([ada], .couldNotReconnect), elapsed: 30)
        XCTAssertTrue(m.lostConnection)
        XCTAssertEqual(m.recovery, .tryAgain)
        XCTAssertEqual(InCallCopy.lostConnection, "Lost connection to the meeting.")
        XCTAssertEqual(InCallCopy.tryAgain, "Try again")
    }

    func testOnHoldOffersResume() {
        var s = state([ada], .onHold)
        s.isMuted = true
        let m = InCallModel.make(state: s, elapsed: 30)
        XCTAssertEqual(m.status, "On hold")
        XCTAssertEqual(m.recovery, .resume)
        XCTAssertTrue(m.isMuted)
        XCTAssertTrue(m.people[0].isMuted, "the You row shows the slashed mic")
    }

    func testPoorConnectionKeepsTheClock() {
        let m = InCallModel.make(state: state([ada], .poorConnection), elapsed: 61)
        XCTAssertEqual(m.status, "1:01  ·  Poor connection")
    }

    func testMutedByHostNote() {
        var s = state([ada])
        s = CallState.reduce(s, .hostMuted(true))
        let m = InCallModel.make(state: s, elapsed: 3)
        XCTAssertTrue(m.isMuted)
        XCTAssertEqual(m.mutedByHostNote, "The host muted you. Tap Mute to talk.")
        XCTAssertNil(InCallModel.make(state: CallState.reduce(s, .setMuted(false)), elapsed: 3).mutedByHostNote)
    }

    func testEnded() {
        XCTAssertEqual(
            EndedModel.make(reason: .remoteEnded, elapsed: 1_234),
            EndedModel(title: "Meeting ended", duration: "20:34", showsOpenSpace: true))
        XCTAssertEqual(
            EndedModel.make(reason: .removed, elapsed: 60),
            EndedModel(title: "You were removed from the meeting", duration: "1:00", showsOpenSpace: false))
    }

    func testClock() {
        XCTAssertEqual(InCallCopy.clock(0), "0:00")
        XCTAssertEqual(InCallCopy.clock(59.9), "0:59")
        XCTAssertEqual(InCallCopy.clock(3_725), "1:02:05")
        XCTAssertEqual(InCallCopy.routeMoved("AirPods Pro"), "Audio moved to AirPods Pro")
    }

    // MARK: The call clock (CallState)

    func testTheClockRunsWhileConnectedAndPausesWhileReconnecting() {
        var s = CallState.reduce(CallState(), .startConnecting(meetingName: "x"))
        XCTAssertNil(s.elapsed(at: t0))
        s = CallState.reduce(s, .connected)
        s = CallState.reduce(s, .tick(t0))
        XCTAssertEqual(s.elapsed(at: t0.addingTimeInterval(10)), 10)
        s = CallState.reduce(s, .reconnecting(at: t0.addingTimeInterval(10)))
        s = CallState.reduce(s, .tick(t0.addingTimeInterval(10)))
        XCTAssertEqual(s.elapsed(at: t0.addingTimeInterval(25)), 10, "paused while reconnecting")
        s = CallState.reduce(s, .connected)
        s = CallState.reduce(s, .tick(t0.addingTimeInterval(25)))
        XCTAssertEqual(s.elapsed(at: t0.addingTimeInterval(30)), 15)
    }

    // MARK: Companions (task 01a13ca2 stage 4)

    /// What the reducer leaves after a `participantsChanged` from the room.
    private func fromRoom(_ remote: [CallParticipant]) -> CallState {
        let events: [CallEvent] = [.startConnecting(meetingName: "Design review"), .connected, .participantsChanged(remote)]
        return events.reduce(CallState(), CallState.reduce)
    }

    private func companion(_ id: String, name: String) -> CallParticipant {
        CallParticipant(id: "video:user:" + id, name: name, isAgent: false)
    }

    /// `user:bo`, Bo's companion and OUR companion: two people in the
    /// meeting, Bo and us.
    func testCompanionsAreNotCountedInTheHeadCount() {
        let s = fromRoom([bo, companion("bo", name: "Bo"), companion("me", name: "Me")])
        XCTAssertEqual(s.phase, .connected)
        let m = InCallModel.make(state: s, elapsed: 5)
        XCTAssertEqual(m.status, "0:05  ·  " + InCallCopy.inMeeting(2))
        XCTAssertEqual(m.people.map(\.id), ["you", "user:bo"], "Bo once, no companion row")
        XCTAssertNil(m.aloneText)
    }

    /// Only our own companion in the room: we are alone.
    func testOurOwnCompanionAloneReadsAlone() {
        let s = fromRoom([companion("me", name: "Me")])
        XCTAssertEqual(s.phase, .alone)
        let m = InCallModel.make(state: s, elapsed: 5)
        XCTAssertEqual(m.aloneText, "You're the only one here")
        XCTAssertEqual(m.status, "0:05  ·  " + InCallCopy.inMeeting(1))
        XCTAssertEqual(m.people.map(\.id), ["you"])
    }

    func testASpeakingCompanionIsNeverAnActiveSpeaker() {
        var talking = companion("bo", name: "Bo")
        talking.isSpeaking = true
        let s = fromRoom([bo, talking])
        XCTAssertEqual(s.activeSpeakers, [])
        XCTAssertEqual(s.speakingIdentities, [])
        XCTAssertEqual(InCallModel.make(state: s, elapsed: 5).ringed, [])
    }

    // MARK: The open button's label (task 01a27cea)

    func testADMCallsButtonReadsOpenChat() {
        XCTAssertEqual(InCallCopy.openChat, "Open chat")
        XCTAssertEqual(InCallCopy.openFull(chat: true), "Open chat")
        XCTAssertEqual(InCallCopy.openFull(chat: false), "Open full meeting")
        let dm = MeetingJoin.Meeting(id: "c1", slug: "call-abc123", name: "Call", spaceID: "s-dm", status: "live", kind: "dm_call")
        let meeting = MeetingJoin.Meeting(id: "m1", slug: "design-review", name: "Design review", spaceID: "s1", status: "live", kind: "meeting")
        let older = MeetingJoin.Meeting(id: "m1", slug: "design-review", name: "Design review", spaceID: "s1", status: "live")
        XCTAssertEqual(InCallCopy.openFull(chat: dm.opensChat), "Open chat")
        XCTAssertEqual(InCallCopy.openFull(chat: meeting.opensChat), "Open full meeting")
        XCTAssertEqual(InCallCopy.openFull(chat: older.opensChat), "Open full meeting")
    }

    /// The screen threads the controller's DM flag into the view, and the
    /// button keeps its accessibility id for scripts and UI tests.
    func testTheScreenThreadsTheChatFlagAndKeepsTheButtonsID() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Meetings")
        let screen = try String(contentsOf: dir.appendingPathComponent("InCallScreen.swift"), encoding: .utf8)
        let view = try String(contentsOf: dir.appendingPathComponent("InCallView.swift"), encoding: .utf8)
        XCTAssertTrue(screen.contains("opensChat: controller.fullPageIsChat"))
        XCTAssertTrue(view.contains("Text(InCallCopy.openFull(chat: opensChat))"))
        XCTAssertTrue(view.contains(#".accessibilityIdentifier("incall-open-full")"#))
    }

    // MARK: Forced dark

    func testTheInCallScreenIsForcedDark() {
        let host = InCallHostingController(rootView: Text("x"))
        XCTAssertEqual(host.overrideUserInterfaceStyle, .dark)
        host.loadViewIfNeeded()
        XCTAssertEqual(host.traitCollection.userInterfaceStyle, .dark)
    }

    /// The shell presents the screen through the forced-dark host.
    func testTheShellPresentsTheScreenInTheDarkHost() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("App/BurrowBridgeViewController.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("InCallHostingController(rootView: InCallScreen("))
        XCTAssertFalse(source.contains("UIHostingController(rootView: InCallScreen("))
    }
}

// MARK: Call audio (task 01a28136 stage 3)

/// Thread-safe event log for the session seams, which run off the main actor.
private final class AudioEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func add(_ event: String) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }
    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
    func count(_ event: String) -> Int { all.filter { $0 == event }.count }
}

/// Holds the seam's room connect open until the test releases it.
private actor ConnectGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        open = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

@MainActor
final class MeetingAudioTests: XCTestCase {
    private let join = MeetingJoin(
        token: "t", url: "wss://livekit.example", roomName: "room", identity: "probe",
        meeting: .init(id: "probe", slug: "probe", name: "Probe", spaceID: "probe", status: "live"))

    /// A controller whose sessions run on seams: no LiveKit room, no engine.
    private func controller(_ log: AudioEventLog, gate: ConnectGate) -> CallController {
        let controller = CallController()
        controller.makeSession = { join, onEvent in
            let session = MeetingSession(join: join, onEvent: onEvent)
            session.setEngine = { log.add($0 ? "engine on" : "engine off") }
            session.connectRoom = { _ in
                log.add("connect start")
                await gate.wait()
                log.add("connect done")
            }
            session.publishMic = { log.add("publish mic") }
            return session
        }
        return controller
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    /// I1: `connect` turns the engine off first, so enabling it before the
    /// connect returned left a non-CallKit call with no audio.
    func testNonCallKitConnectEnablesAudioAfterConnect() async {
        let log = AudioEventLog()
        let gate = ConnectGate()
        let controller = controller(log, gate: gate)
        controller.adoptCallForTesting(meetingID: "probe", host: "host.example", callUUID: nil)
        controller.prepare(join)
        controller.connectWithoutCallKit()

        await waitUntil { log.all.contains("connect start") }
        XCTAssertEqual(log.count("engine on"), 0, "the engine came on before the connect returned")

        await gate.release()
        await waitUntil { log.all.contains("engine on") }
        let events = log.all
        XCTAssertEqual(events.last { $0.hasPrefix("engine") }, "engine on")
        XCTAssertLessThan(events.firstIndex(of: "connect done")!, events.firstIndex(of: "engine on")!)
        controller.leave()
    }

    /// I4: a mute chosen while connecting is honoured: the mic is not
    /// published by the connect.
    func testMuteDuringConnectIsHonoured() async {
        let log = AudioEventLog()
        let gate = ConnectGate()
        let controller = controller(log, gate: gate)
        controller.adoptCallForTesting(meetingID: "probe", host: "host.example", callUUID: nil)
        controller.prepare(join)
        controller.connectWithoutCallKit()

        await waitUntil { log.all.contains("connect start") }
        controller.setMuted(true)
        XCTAssertTrue(controller.state.isMuted)
        await gate.release()
        await waitUntil { log.all.contains("engine on") }
        XCTAssertEqual(log.count("publish mic"), 0, "the connect published a mic muted while connecting")
        controller.leave()

        // Control: unmuted, the same connect publishes it.
        let log2 = AudioEventLog()
        let gate2 = ConnectGate()
        let unmuted = self.controller(log2, gate: gate2)
        unmuted.adoptCallForTesting(meetingID: "probe", host: "host.example", callUUID: nil)
        unmuted.prepare(join)
        unmuted.connectWithoutCallKit()
        await gate2.release()
        await waitUntil { log2.all.contains("engine on") }
        XCTAssertEqual(log2.count("publish mic"), 1)
        unmuted.leave()
    }

    /// I2: CallKit allows one call, so Try again ends the old CallKit call
    /// and starts the new one only once CallKit has answered.
    func testTryAgainEndsTheOldCallKitCallBeforeStarting() async {
        let controller = CallController()
        var transactions: [CXTransaction] = []
        var answer: ((Error?) -> Void)?
        controller.requestCallKit = { transaction, completion in
            transactions.append(transaction)
            answer = completion
        }
        let old = UUID()
        controller.adoptCallForTesting(meetingID: "m-1", host: "host.invalid", callUUID: old)

        controller.tryAgain()

        XCTAssertEqual(transactions.count, 1)
        let end = transactions.first?.actions.first as? CXEndCallAction
        XCTAssertEqual(end?.callUUID, old)
        XCTAssertFalse(controller.presented, "the new call started before CallKit ended the old one")

        answer?(nil)
        await waitUntil { controller.presented }
    }

    /// I3: a route change that left the call's category is put back on any
    /// route, a headset included.
    func testRouteChangeReassertsCategory() {
        XCTAssertEqual(
            CallAudioRoute.onRouteChange(reason: .other, preferSpeaker: true, outputs: [.external], isCallCategory: false),
            .reassertCategory)
        XCTAssertEqual(
            CallAudioRoute.onRouteChange(reason: .override, preferSpeaker: true, outputs: [.speaker], isCallCategory: false),
            .reassertCategory)
        // Control: in the call's category a headset is still left alone.
        XCTAssertEqual(
            CallAudioRoute.onRouteChange(reason: .other, preferSpeaker: true, outputs: [.external], isCallCategory: true), .none)
    }
}
