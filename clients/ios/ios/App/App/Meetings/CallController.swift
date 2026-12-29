import AVFoundation
import CallKit
import Combine
import Foundation
import LiveKit
import os

/// The app's one native call (task 01a10db7 stage 3): one `CXProvider`, one
/// `CXCallController`, at most one `MeetingSession`.
///
/// Every state change the person can cause from outside the app (Lock
/// Screen, AirPods, Control Center, a cellular call) arrives as a CallKit
/// action, and the app's own controls REQUEST the same actions rather than
/// acting directly, so CallKit and our surface never disagree:
///
///   * start  -> `CXStartCallAction` (handle = the meeting's NAME, never an id)
///   * mute   -> `CXSetMutedCallAction`
///   * hold   -> `CXSetHeldCallAction` (mic off, `onHold`, no auto-resume)
///   * leave  -> `CXEndCallAction` -> disconnect + `POST .../leave`
///
/// What the surface draws is `state`, produced only by `CallState.reduce`.
@MainActor
final class CallController: NSObject, ObservableObject, MeetingMediaControl {
    static let shared = CallController()

    private static let log = Logger(subsystem: "com.kobo-ai.burrow", category: "meetings")

    @Published private(set) var state = CallState()
    /// The meeting the current call is for; nil when there is no call.
    @Published private(set) var meetingID: String?
    /// Whether the system accepted our CallKit transaction for this call.
    /// Nil before the first call; false means the call runs without CallKit
    /// (measured on the simulator, see the stage 3 notes).
    @Published private(set) var callKitAccepted: Bool?
    /// The last CallKit refusal, for the DEBUG measurement. No secrets.
    private(set) var lastCallKitError: String?

    /// Whether the in-call screen should be on screen. It stays up through
    /// the ended screen until Done; "Open full meeting" hides it while the
    /// call keeps the audio.
    @Published private(set) var presented = false
    /// "Open chat" / "Open full meeting" hid the screen on purpose, so
    /// becoming active again (Control Center, the notification shade) must
    /// not bring it back. Cleared by an explicit return: Recents, the Lock
    /// Screen Burrow button or the app switcher (`enteredForeground()`), a
    /// ring banner (`show()`), or a new call (task 01a28136). A return from
    /// the background while the web view still shows the call's own page
    /// keeps it (task 01a2bd9f).
    @Published private(set) var hiddenByUser = false
    /// The page the shell's web view is on (set by the shell as it
    /// navigates), so a return from the background can tell whether the
    /// person is still on the call's page.
    private(set) var webPage: (host: String, path: String)?
    /// The call's duration when it ended, for the ended screen.
    @Published private(set) var endedElapsed: TimeInterval?

    /// The plugin's `callEnded` event and the web hand-off listen here.
    var onCallEnded: ((String) -> Void)?
    /// Opens `path` on `host` in the shell's web view (set by the shell).
    var openWeb: ((_ host: String, _ path: String) -> Void)?

    /// The last call's install, meeting slug and space, kept past its end
    /// for "Open the space" and "Open full meeting".
    private(set) var lastHost: String?
    private(set) var meetingSlug: String?
    private(set) var spaceID: String?
    /// The page "Open full meeting" loads: the meeting's page, or for a DM
    /// call (which has none) its chat (`MeetingJoin.Meeting.webPagePath`).
    private(set) var fullPagePath: String?
    /// The call is a DM call, so the button reads "Open chat".
    @Published private(set) var fullPageIsChat = false

    var api = MeetingAPI()

    private let provider: CXProvider
    /// Rings report through this (RingCenter holds it weakly).
    private let ringReporter: ProviderCallReporter
    private let callKit = CXCallController()
    /// CallKit has activated the audio session (an answered ring can
    /// activate it before the join returns).
    private(set) var audioActive = false
    /// The CallKit call whose audio session CallKit last activated. CallKit's
    /// activate/deactivate callbacks carry no call, so a deactivation that
    /// arrives after that call ended (and a new one began) is told apart by
    /// this (task 01a28136).
    private var audioSessionCall: UUID?
    /// One per call attempt (`beginCall`): an async failure from an earlier
    /// attempt, even of the same meeting (Try again), must not end this one.
    private var attempt = UUID()
    /// Whether the call should play through the loudspeaker when no headset,
    /// Bluetooth device or car is connected. On by default for every call;
    /// the page's Speaker button, the native route picker and Control
    /// Center change it (`CallAudioRoute`).
    @Published private(set) var speakerPreferred = true
    /// "Switch" from the invite banner: join this once the current call ends.
    private var pendingSwitch: (host: String, meetingID: String)?
    private var callUUID: UUID?
    private var host: String?
    private var session: MeetingSession?
    private var ticker: Timer?
    /// `requestMuted` callers waiting for the SDK's confirmation.
    private var micWaiters: [UUID: CheckedContinuation<Bool, Error>] = [:]
    private var observers: [NSObjectProtocol] = []
    /// Test seams (task 01a28136 stage 3): how a session is made, and how a
    /// CallKit transaction is requested. Nil uses the real ones.
    var makeSession: ((MeetingJoin, @escaping (CallEvent) -> Void) -> MeetingSession)?
    var requestCallKit: ((CXTransaction, @escaping (Error?) -> Void) -> Void)?
    #if DEBUG
        /// DEBUG measurement: run the probe call without CallKit.
        private var probeSkipsCallKit = false
    #endif

    enum StartOutcome: Equatable {
        case starting
        /// A call for this same meeting is already up ("Open full meeting").
        case alreadyInCall
        /// A call for ANOTHER meeting is up; one call at a time.
        case busy
    }

    override init() {
        provider = CXProvider(configuration: Self.providerConfiguration())
        ringReporter = ProviderCallReporter(provider: provider)
        super.init()
        provider.setDelegate(self, queue: nil)
        RingCenter.shared.reporter = ringReporter
        // CallKit owns the audio session; the SDK must not configure or
        // activate it on its own.
        AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false
    }

    /// The app's one provider configuration. `supportsVideo` (task 01a13ca2
    /// stage 4): the meeting page's companion connection publishes the
    /// camera, and the call reports `hasVideo` once that camera is
    /// confirmed. Calls still start, answer and ring with `hasVideo` false.
    static func providerConfiguration() -> CXProviderConfiguration {
        let config = CXProviderConfiguration()
        config.supportsVideo = true
        config.includesCallsInRecents = true
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.generic]
        // No ringtone file and no icon template until the arch mark merges
        // (design canvas): the system defaults stand.
        return config
    }

    /// The update reporting whether the call has video. Only `hasVideo` is
    /// set, so CallKit leaves every other property of the call as it was.
    static func videoUpdate(_ hasVideo: Bool) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.hasVideo = hasVideo
        return update
    }

    // MARK: Requests (our surface, the plugin, the intents)

    /// The page's CONFIRMED companion camera (`BurrowMeetingsPlugin.setVideoActive`):
    /// tells CallKit the call has video, or no longer has. Video itself never
    /// goes through this call; the page's own connection carries it. A call
    /// running without CallKit has nothing to report.
    func setVideoActive(_ active: Bool) {
        guard meetingID != nil, let uuid = callUUID else { return }
        provider.reportCall(with: uuid, updated: Self.videoUpdate(active))
    }

    /// The page's Speaker button (the meetings plugin's `setSpeaker`): the
    /// preference, applied now and kept through later route changes.
    func setSpeaker(_ on: Bool) {
        speakerPreferred = on
        guard meetingID != nil else { return }
        applyAudioRoute()
    }

    /// `donates`: a call the person started in Burrow's UI is donated as a
    /// recipients-only meeting value (DonationPolicy); an intent run passes
    /// false, as the system already knows about it.
    @discardableResult
    func start(host: String, meetingID: String, donates: Bool = true, ifOver: (() -> Void)? = nil) -> StartOutcome {
        if let current = self.meetingID { return current == meetingID ? .alreadyInCall : .busy }
        beginCall(meetingID: meetingID, host: host)
        let attempt = self.attempt
        Task {
            do {
                let join = try await api.join(host: host, meetingID: meetingID)
                guard self.meetingID == meetingID else { return }
                begin(join)
                if donates { Self.donateJoin(join, host: host) }
            } catch MeetingAPI.Failure.meetingOver {
                // A failure for a call that is no longer the current one
                // (left, switched, Try again) ends nothing.
                guard self.attempt == attempt else { return }
                finish(.meetingOver, callLeave: false)
                if let ifOver {
                    dismissEnded()
                    ifOver()
                }
            } catch {
                Self.log.error("meeting join refused meeting=\(meetingID, privacy: .public)")
                guard self.attempt == attempt else { return }
                finish(.failed, callLeave: false)
            }
        }
        return .starting
    }

    func leave() {
        Self.log.info("meeting leave requested by the app")
        guard let uuid = callUUID else {
            finish(.local, callLeave: true)
            return
        }
        request(CXEndCallAction(call: uuid))
    }

    func setMuted(_ muted: Bool) {
        guard let uuid = callUUID else {
            // A call running without CallKit (refused on the simulator):
            // apply the mute directly.
            guard meetingID != nil else { return }
            state = CallState.reduce(state, .setMuted(muted))
            let session = self.session
            Task { await session?.setMicrophone(enabled: !muted) }
            return
        }
        callKit.request(CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: muted))) { [weak self] error in
            guard let error else { return }
            Self.log.error("callkit mute refused code=\((error as NSError).code)")
            Task { @MainActor in self?.settleMicWaiters(.failure(MicChangeError.refused)) }
        }
    }

    enum MicChangeError: Error, Equatable {
        case noCall
        case refused
        case failed
        case timedOut
        case callEnded
    }

    /// The page's mute (`SuiteMeetings.setMuted`): the SAME `setMuted(_:)`
    /// -> `CXSetMutedCallAction` path as the native screen and Control
    /// Centre, so all three converge on one state. Returns the CONFIRMED
    /// mic state once the SDK reports it; throws when the change failed,
    /// CallKit refused it, the call ended, or nothing confirmed in `timeout`.
    func requestMuted(_ muted: Bool, timeout: TimeInterval = 5) async throws -> Bool {
        guard meetingID != nil else { throw MicChangeError.noCall }
        if state.micEnabled == !muted, state.isMuted == muted { return state.micEnabled }
        let id = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            micWaiters[id] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.micWaiters.removeValue(forKey: id)?.resume(throwing: MicChangeError.timedOut)
            }
            setMuted(muted)
        }
    }

    private func settleMicWaiters(_ result: Result<Bool, Error>) {
        let waiters = micWaiters
        micWaiters = [:]
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    // MARK: The in-call screen's actions (stage 4)

    /// "Open full meeting": hide this screen, open the meeting's web page;
    /// for a DM call ("Open chat") open its chat page instead, as a DM call
    /// has no meeting page. The native call keeps the audio; a meeting
    /// page's own join is a no-op.
    func openCallPage() {
        presented = false
        if meetingID != nil { hiddenByUser = true }
        if let host = lastHost, let path = fullPagePath { openWeb?(host, path) }
    }

    /// The app became active with a call up: show the screen again, unless
    /// the person hid it with "Open chat" (`hiddenByUser`).
    func reopen() {
        guard !hiddenByUser else { return }
        if meetingID != nil { presented = true }
    }

    /// The app came back from the background (the Lock Screen Burrow
    /// button, the app switcher): an explicit return, so the next
    /// `reopen()` shows the call again. Control Center and the
    /// notification shade never background the app.
    ///
    /// Except when the web view is still on the page "Open full meeting" /
    /// "Open chat" opened (task 01a2bd9f, amending 01a28136 item 1 for
    /// that case): the person is already looking at the call, and the
    /// native screen's own "Open full meeting" would only reload that page.
    func enteredForeground() {
        guard !onCallPage else { return }
        hiddenByUser = false
    }

    /// The shell's web view moved to `url` (nil: no page).
    func webPageChanged(_ url: URL?) {
        if let url, let host = url.host { webPage = (host, url.path) } else { webPage = nil }
    }

    /// The web view shows this call's page on this call's install.
    private var onCallPage: Bool {
        guard let page = webPage, let host = lastHost, let path = fullPagePath else { return false }
        return page.host.lowercased() == host.lowercased() && Self.samePath(page.path, path)
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        func trimmed(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        return trimmed(a) == trimmed(b)
    }

    /// Shows the screen whatever hid it (a ring banner must be seen).
    func show() {
        hiddenByUser = false
        reopen()
    }

    /// Done on the ended screen.
    func dismissEnded() {
        presented = false
        if meetingID == nil {
            state = CallState()
            endedElapsed = nil
        }
    }

    /// "Open the space" on the ended screen.
    func openSpace() {
        let host = lastHost
        let space = spaceID
        dismissEnded()
        if let host, let space { openWeb?(host, "/chat/\(space)") }
    }

    /// "Try again" after the reconnect window: a fresh join of the same meeting.
    /// CallKit allows one call (`maximumCallsPerCallGroup = 1`), so the old
    /// CallKit call is ENDED first and the new one starts only once CallKit
    /// has answered; if CallKit no longer knows it, it is reported ended.
    func tryAgain() {
        guard let meetingID, let host else { return }
        let oldCall = callUUID
        finish(.failed, callLeave: false)
        guard let oldCall else {
            start(host: host, meetingID: meetingID)
            return
        }
        transact(CXTransaction(action: CXEndCallAction(call: oldCall))) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                if let error {
                    Self.log.error("callkit end before try again refused code=\((error as NSError).code)")
                    self.provider.reportCall(with: oldCall, endedAt: Date(), reason: .failed)
                }
                self.start(host: host, meetingID: meetingID)
            }
        }
    }

    private func transact(_ transaction: CXTransaction, completion: @escaping (Error?) -> Void) {
        if let requestCallKit { return requestCallKit(transaction, completion) }
        callKit.request(transaction, completion: completion)
    }

    #if DEBUG
        /// Tests only: put the controller in a call without a join.
        func adoptCallForTesting(meetingID: String, host: String, callUUID: UUID?) {
            self.meetingID = meetingID
            self.host = host
            self.callUUID = callUUID
        }
    #endif

    // MARK: Rings (stage 5)

    /// An answered ring: join natively on the ring's CallKit UUID. No
    /// CXStartCallAction: CallKit already has this call. `completion(true)`
    /// once media connects (the answer action is fulfilled then).
    /// `uuid` nil: the simulator's in-app ring, with no CallKit call (the
    /// audio session is activated here, as stage 3's fallback does).
    func answerRing(host: String, meetingID: String, callUUID uuid: UUID?, completion: @escaping (Bool) -> Void) {
        guard self.meetingID == nil else { return completion(false) }
        beginCall(meetingID: meetingID, host: host)
        callUUID = uuid
        // CallKit can activate an answered ring's audio before we know the
        // call: that activation is this call's.
        if audioActive, audioSessionCall == nil { audioSessionCall = uuid }
        Task {
            do {
                let join = try await api.join(host: host, meetingID: meetingID)
                guard self.meetingID == meetingID else { return completion(false) }
                RecentCalls.record(handle: join.meeting.name, host: host, meetingID: meetingID, spaceID: join.meeting.spaceID)
                Self.donateJoin(join, host: host)
                prepare(join)
                Self.configureAudioSession(speaker: speakerPreferred)
                guard let session else { return completion(false) }
                if uuid == nil { try? AVAudioSession.sharedInstance().setActive(true) }
                try await session.connect(defaultURL: nil)
                if audioActive || uuid == nil { session.audioActivated() }
                state = CallState.reduce(state, .connected)
                applyAudioRoute()
                completion(true)
            } catch MeetingAPI.Failure.meetingOver {
                Self.log.error("answered ring for a meeting that is over meeting=\(meetingID, privacy: .public)")
                completion(false)
                finish(.meetingOver, callLeave: false)
            } catch {
                Self.log.error("answered ring failed to join meeting=\(meetingID, privacy: .public)")
                completion(false)
                finish(.failed, callLeave: true)
            }
        }
    }

    /// The meeting alone (its id, name and slug), never who else is in it.
    private static func donateJoin(_ join: MeetingJoin, host: String) {
        Donations.shared.donate(.meetingJoined(host: host, meetingID: join.meeting.id, name: join.meeting.name, slug: join.meeting.slug))
    }

    /// "Switch" on the invite banner: leave this call, then join `meetingID`.
    func switchCall(host: String, meetingID: String) {
        guard self.meetingID != nil else {
            start(host: host, meetingID: meetingID)
            return
        }
        pendingSwitch = (host, meetingID)
        leave()
    }

    /// A tap on the call in Recents: rejoin if the meeting is live, else
    /// open its space.
    func rejoinFromRecents(handle: String) {
        guard let recent = RecentCalls.lookup(handle: handle) else { return }
        if let current = meetingID {
            if current == recent.meetingID { show() }
            return
        }
        start(host: recent.host, meetingID: recent.meetingID) { [weak self] in
            if let space = recent.spaceID { self?.openWeb?(recent.host, "/chat/\(space)") }
        }
    }

    /// The person resumes a held call. The mic stays off.
    func resume() {
        guard let uuid = callUUID else { return }
        request(CXSetHeldCallAction(call: uuid, onHold: false))
    }

    #if DEBUG
        /// DEBUG measurement only: connect to a LiveKit room directly, skipping
        /// the install's join route. Arguments come from the launch environment
        /// and are never logged.
        func startProbe(url: String, token: String, roomName: String, meetingName: String, useCallKit: Bool = true) {
            guard meetingID == nil else { return }
            probeSkipsCallKit = !useCallKit
            beginCall(meetingID: "probe", host: nil)
            let join = MeetingJoin(
                token: token, url: url, roomName: roomName, identity: "probe",
                meeting: .init(id: "probe", slug: "probe", name: meetingName, spaceID: "probe", status: "live"))
            begin(join)
        }
    #endif

    #if DEBUG
        /// Tests only (task 01a28136 stage 2): a call without a join.
        func setCallForTesting(meetingID: String?, callUUID: UUID?) {
            self.meetingID = meetingID
            self.callUUID = callUUID
        }

        func endCallForTesting() {
            finish(.local, callLeave: false)
        }
    #endif

    // MARK: Lifecycle

    /// What every new call (start, an answered ring, the probe) begins with.
    private func beginCall(meetingID: String, host: String?) {
        self.meetingID = meetingID
        if let host {
            self.host = host
            lastHost = host
        }
        attempt = UUID()
        endedElapsed = nil
        presented = true
        hiddenByUser = false
        state = CallState.reduce(CallState(), .startConnecting(meetingName: nil))
    }

    /// The session, observers and clock for a join, before connecting.
    func prepare(_ join: MeetingJoin) {
        state = CallState.reduce(state, .startConnecting(meetingName: join.meeting.name))
        speakerPreferred = true
        remember(join.meeting)
        let onEvent: (CallEvent) -> Void = { [weak self] event in
            self?.sessionEvent(event)
        }
        let session = makeSession?(join, onEvent) ?? MeetingSession(join: join, onEvent: onEvent)
        self.session = session
        observeAudioSession()
        startTicker()
    }

    /// What the last call's pages are, for "Open full meeting" / "Open
    /// chat" and "Open the space". Internal so the tests can drive
    /// `openCallPage()` without a LiveKit session.
    func remember(_ meeting: MeetingJoin.Meeting, host: String? = nil) {
        if let host { lastHost = host }
        meetingSlug = meeting.slug
        spaceID = meeting.spaceID
        fullPagePath = meeting.webPagePath
        fullPageIsChat = meeting.opensChat
    }

    private func begin(_ join: MeetingJoin) {
        prepare(join)
        if join.meeting.id != "probe" {
            RecentCalls.record(handle: join.meeting.name, host: host ?? "", meetingID: join.meeting.id, spaceID: join.meeting.spaceID)
        }

        #if DEBUG
            if probeSkipsCallKit {
                Self.log.info("meeting probe without callkit")
                connectWithoutCallKit()
                return
            }
        #endif
        let uuid = UUID()
        callUUID = uuid
        let action = CXStartCallAction(call: uuid, handle: CXHandle(type: .generic, value: join.meeting.name))
        action.isVideo = false
        callKit.request(CXTransaction(action: action)) { [weak self] error in
            Task { @MainActor in
                guard let self, self.callUUID == uuid else { return }
                if let error {
                    // Measured, not assumed: record why, then run the call
                    // without CallKit so the meeting still works.
                    self.callKitAccepted = false
                    self.lastCallKitError = "\((error as NSError).domain) \((error as NSError).code)"
                    Self.log.error("callkit start refused: \(self.lastCallKitError ?? "", privacy: .public)")
                    self.connectWithoutCallKit()
                } else {
                    self.callKitAccepted = true
                }
            }
        }
    }

    /// `activatesAudio`: the non-CallKit path, where no `didActivate` will
    /// come, so the engine is enabled here, AFTER `connect` has returned:
    /// `connect` turns the engine off first, and enabling it before that
    /// left the call with no audio at all.
    private func connect(reportingTo uuid: UUID?, activatesAudio: Bool = false) {
        guard let session else { return }
        let attempt = self.attempt
        Task {
            do {
                try await session.connect(defaultURL: nil, wantsMic: { [weak self] in !(self?.state.isMuted ?? false) })
                if activatesAudio { session.audioActivated() }
                if let uuid { provider.reportOutgoingCall(with: uuid, connectedAt: Date()) }
                state = CallState.reduce(state, .connected)
                applyAudioRoute()
            } catch {
                Self.log.error("meeting connect failed kind=\(String(describing: type(of: error)), privacy: .public) code=\((error as NSError).code)")
                if let uuid { provider.reportCall(with: uuid, endedAt: Date(), reason: .failed) }
                guard self.attempt == attempt else { return }
                finish(.failed, callLeave: true)
            }
        }
    }

    func connectWithoutCallKit() {
        callUUID = nil
        Self.configureAudioSession(speaker: speakerPreferred)
        try? AVAudioSession.sharedInstance().setActive(true)
        connect(reportingTo: nil, activatesAudio: true)
    }

    private func sessionEvent(_ event: CallEvent) {
        switch event {
        case .ended(let reason):
            if let uuid = callUUID { provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded) }
            finish(reason, callLeave: true)
        case .hostMuted(true):
            state = CallState.reduce(state, event)
            // Keep CallKit's mute in step with the host's.
            if let uuid = callUUID { request(CXSetMutedCallAction(call: uuid, muted: true)) }
        case .micConfirmed(let enabled):
            state = CallState.reduce(state, event)
            settleMicWaiters(.success(enabled))
        case .micFailed:
            state = CallState.reduce(state, event)
            settleMicWaiters(.failure(MicChangeError.failed))
        default:
            state = CallState.reduce(state, event)
        }
    }

    private func finish(_ reason: CallEndReason, callLeave: Bool) {
        guard let meetingID else { return }
        let now = Date()
        state = CallState.reduce(state, .tick(now))
        endedElapsed = state.elapsed(at: now)
        state = CallState.reduce(state, .ended(reason))
        let session = self.session
        let host = self.host
        let api = self.api
        // connectWithoutCallKit (and a ring answered without CallKit) set the
        // audio session active itself; CallKit deactivates its own. Read this
        // before callUUID is cleared below (task 01a1ad86).
        let ranWithoutCallKit = callUUID == nil
        Task {
            await session?.disconnect()
            if ranWithoutCallKit { self.releaseAudioSessionAfterCall() }
            if callLeave, let host, meetingID != "probe" {
                try? await api.leave(host: host, meetingID: meetingID, replaced: reason == .replaced)
            }
        }
        ticker?.invalidate()
        ticker = nil
        settleMicWaiters(.failure(MicChangeError.callEnded))
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        self.session = nil
        self.callUUID = nil
        self.host = nil
        self.meetingID = nil
        // CallKit deactivates the ended call's session on its own;
        // `audioSessionCall` keeps naming it so that late callback is known.
        audioActive = false
        hiddenByUser = false
        onCallEnded?(meetingID)
        if let next = pendingSwitch {
            pendingSwitch = nil
            start(host: next.host, meetingID: next.meetingID)
        }
    }

    /// Lets other audio resume once a non-CallKit call has disconnected,
    /// unless a newer call (a pending switch) has started in the meantime.
    private func releaseAudioSessionAfterCall() {
        guard meetingID == nil else {
            MeetingTrace.append("audio session kept active: another call started")
            return
        }
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            MeetingTrace.append("audio session deactivated after non-callkit call")
        } catch {
            Self.log.error("audio session deactivate failed code=\((error as NSError).code)")
        }
    }

    private func request(_ action: CXCallAction) {
        callKit.request(CXTransaction(action: action)) { error in
            if let error { Self.log.error("callkit action refused code=\((error as NSError).code)") }
        }
    }

    // MARK: Audio session, route, interruptions

    /// The call's category options. `.defaultToSpeaker` while the speaker
    /// is preferred: without it `.playAndRecord` starts on the earpiece,
    /// and unlike an output override the option survives route changes.
    /// iOS still routes to a headset or Bluetooth device over it.
    nonisolated static func categoryOptions(speaker: Bool) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP]
        if speaker { options.insert(.defaultToSpeaker) }
        return options
    }

    static func configureAudioSession(speaker: Bool = true) {
        let session = AVAudioSession.sharedInstance()
        let options = categoryOptions(speaker: speaker)
        // Skip a no-op set: setting the category again can itself post a
        // route change.
        if session.category == .playAndRecord, session.mode == .voiceChat, session.categoryOptions == options { return }
        try? session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
    }

    nonisolated static func output(_ port: AVAudioSession.Port) -> CallAudioRoute.Output {
        switch port {
        case .builtInReceiver: return .receiver
        case .builtInSpeaker: return .speaker
        default: return .external
        }
    }

    private static func currentOutputs() -> [CallAudioRoute.Output] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { output($0.portType) }
    }

    /// Puts the call's category back (the web view's media can change it)
    /// and overrides the output to the speaker when the preference says so
    /// and nothing external is connected.
    private func applyAudioRoute() {
        Self.configureAudioSession(speaker: speakerPreferred)
        let session = AVAudioSession.sharedInstance()
        let speaker = CallAudioRoute.overridesToSpeaker(preferSpeaker: speakerPreferred, outputs: Self.currentOutputs())
        do {
            try session.overrideOutputAudioPort(speaker ? .speaker : .none)
        } catch {
            Self.log.error("audio output override failed code=\((error as NSError).code)")
        }
        MeetingTrace.append("audio route applied speaker=\(speaker) preferred=\(speakerPreferred)")
        publishRoute()
    }

    private func routeChanged(_ rawReason: UInt?) {
        let reason: CallAudioRoute.ChangeReason =
            rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .override ? .override : .other
        let audio = AVAudioSession.sharedInstance()
        let isCallCategory = audio.category == .playAndRecord && audio.mode == .voiceChat
        switch CallAudioRoute.onRouteChange(
            reason: reason, preferSpeaker: speakerPreferred, outputs: Self.currentOutputs(), isCallCategory: isCallCategory)
        {
        case .adopt(let speaker):
            // The person picked iPhone or Speaker in the route picker or
            // Control Center: that is the preference now.
            speakerPreferred = speaker
            Self.configureAudioSession(speaker: speaker)
            publishRoute()
        case .reassert, .reassertCategory:
            applyAudioRoute()
        case .none:
            publishRoute()
        }
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor in
                    guard let self, self.meetingID != nil else { return }
                    self.routeChanged(reason)
                }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task { @MainActor in
                    guard let self, let raw, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                    // Siri and other short interruptions: the mic pauses and
                    // comes back by itself. A cellular call holds the call
                    // through CXSetHeldCallAction instead.
                    self.state = CallState.reduce(
                        self.state, type == .began ? .interruptionBegan(at: Date()) : .interruptionEnded(at: Date()))
                }
            })
    }

    private func publishRoute() {
        let route = AVAudioSession.sharedInstance().currentRoute
        state = CallState.reduce(state, .routeChanged(route.outputs.first?.portName))
        state = CallState.reduce(state, .speakerChanged(CallAudioRoute.isSpeaker(route.outputs.map { Self.output($0.portType) })))
    }

    private func startTicker() {
        ticker?.invalidate()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.state = CallState.reduce(self.state, .tick(Date()))
            }
        }
    }
}

// MARK: - CXProviderDelegate

extension CallController: CXProviderDelegate {
    nonisolated func providerDidReset(_ provider: CXProvider) {
        Task { @MainActor in self.finish(.failed, callLeave: true) }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        Task { @MainActor in
            Self.configureAudioSession(speaker: self.speakerPreferred)
            provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date())
            action.fulfill()
            self.connect(reportingTo: action.callUUID)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        Task { @MainActor in
            Self.log.info("callkit answer action")
            Self.configureAudioSession(speaker: self.speakerPreferred)
            RingCenter.shared.answer(action.callUUID) { connected in
                connected ? action.fulfill() : action.fail()
            }
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        Task { @MainActor in
            // Ending a call that is still ringing is a decline.
            if RingCenter.shared.isRinging(action.callUUID) {
                Self.log.info("callkit end action on a ringing call")
                RingCenter.shared.endedByCallKit(action.callUUID)
                action.fulfill()
                return
            }
            // A ring already settled (ended, answered elsewhere) or any call
            // that is not the current one: nothing of ours to hang up.
            let isCurrent = action.callUUID == self.callUUID
            let isUnknownWithoutCallKit = self.callUUID == nil && !RingCenter.shared.owns(action.callUUID)
            guard isCurrent || isUnknownWithoutCallKit else {
                action.fulfill()
                return
            }
            Self.log.info("callkit end action phase=\(String(describing: self.state.phase), privacy: .public)")
            self.finish(.local, callLeave: true)
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        Task { @MainActor in
            self.state = CallState.reduce(self.state, .setMuted(action.isMuted))
            let session = self.session
            Task { await session?.setMicrophone(enabled: !action.isMuted) }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        Task { @MainActor in
            if action.isOnHold {
                self.state = CallState.reduce(self.state, .held)
                let session = self.session
                Task { await session?.setMicrophone(enabled: false) }
            } else {
                self.state = CallState.reduce(self.state, .resumed)
            }
            action.fulfill()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        Task { @MainActor in
            Self.log.info("callkit audio session activated")
            self.audioSessionActivated()
        }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        Task { @MainActor in self.audioSessionDeactivated() }
    }
}

extension CallController {
    /// CallKit activated the audio session. Recorded even with no call yet
    /// (an answered ring activates before `answerRing` runs); the session
    /// and route are touched only for a current call. Returns whether a
    /// current call took it.
    @discardableResult
    func audioSessionActivated() -> Bool {
        MeetingTrace.append("callkit didActivate session=\(session != nil)")
        audioActive = true
        audioSessionCall = callUUID
        guard meetingID != nil else { return false }
        session?.audioActivated()
        // The session is live now; an override set before activation
        // does not stick.
        applyAudioRoute()
        return true
    }

    /// CallKit deactivated the audio session. A deactivation for an ENDED
    /// call's session that lands after a new call began is ignored: it
    /// would turn the new call's engine off. Returns whether it applied.
    @discardableResult
    func audioSessionDeactivated() -> Bool {
        MeetingTrace.append("callkit didDeactivate session=\(session != nil)")
        let owner = audioSessionCall
        audioSessionCall = nil
        guard owner == callUUID else {
            MeetingTrace.append("callkit didDeactivate ignored: an ended call's session")
            return false
        }
        audioActive = false
        session?.audioDeactivated()
        return true
    }
}
