import Foundation

/// Why a call ended.
enum CallEndReason: Equatable {
    /// The person hung up (our Leave, the Lock Screen, AirPods).
    case local
    /// The meeting ended, or the person was removed from it.
    case remoteEnded
    /// The join or the connection failed.
    case failed
    /// The server said the meeting is over before we connected.
    case meetingOver
    /// The host removed the person from the meeting (no rejoin).
    case removed
    /// The same person joined the room from another connection (a browser
    /// tab, another device), and LiveKit dropped this one for it
    /// (`DUPLICATE_IDENTITY`). The person is still in the call there, so the
    /// leave tells the server not to mark them gone (task 01a2391c stage 6).
    case replaced
}

/// Where the call is. `alone` is a connected call with nobody else in it.
enum CallPhase: Equatable {
    case idle
    case connecting
    case connected
    case alone
    case reconnecting
    /// Still reconnecting after `CallState.reconnectGiveUp` seconds.
    case couldNotReconnect
    case poorConnection
    /// A cellular call (or another VoIP app) holds ours. The mic is off and
    /// stays off until the person resumes; nothing resumes on its own.
    case onHold
    case ended(CallEndReason)

    var isLive: Bool {
        switch self {
        case .connected, .alone, .poorConnection: return true
        default: return false
        }
    }
}

/// One other person or agent in the call.
struct CallParticipant: Equatable, Identifiable {
    /// What a participant whose name has not resolved yet is shown as.
    static let unresolvedName = "Joining"

    let id: String
    let name: String
    let isAgent: Bool
    var isSpeaking: Bool

    init(id: String, name: String?, isAgent: Bool, isSpeaking: Bool = false) {
        self.id = id
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.name = trimmed.isEmpty ? Self.unresolvedName : trimmed
        self.isAgent = isAgent
        self.isSpeaking = isSpeaking
    }

    /// A person's video-only second connection (task 01a13ca2): the meeting
    /// page inside the app joins as `video:user:<uuid>` to publish the camera
    /// and view video. The same prefix as the server's
    /// `Meetings.companion_identity?/1` and the page's `isCompanionIdentity`;
    /// all three are pinned by `companion_identities_v1.json`.
    static let companionPrefix = "video:user:"

    /// Whether `identity` is a companion connection. A plain, case-sensitive
    /// prefix test; nil is not a companion.
    static func isCompanion(identity: String?) -> Bool {
        identity?.hasPrefix(companionPrefix) ?? false
    }

    /// The person a connection belongs to: `video:user:X` -> `user:X`, any
    /// other identity (and nil) unchanged.
    static func personIdentity(_ identity: String?) -> String? {
        guard let identity, isCompanion(identity: identity) else { return identity }
        return "user:" + identity.dropFirst(companionPrefix.count)
    }

    /// Persons only: every companion connection dropped. The ONE place the
    /// call surface filters them, so `.alone`, the head count, the people
    /// list and the speakers all count persons. A companion's own person is
    /// in the room through their audio connection, or is us.
    static func persons(_ participants: [CallParticipant]) -> [CallParticipant] {
        participants.filter { !isCompanion(identity: $0.id) }
    }

    /// An agent is a LiveKit agent participant, or anyone whose metadata
    /// says `{"agent": true}` (Burrow's own voice workers publish that).
    static func isAgent(kindIsAgent: Bool, metadata: String?) -> Bool {
        if kindIsAgent { return true }
        guard let data = metadata?.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return object["agent"] as? Bool == true
    }
}

/// Everything the call surface draws, and the only place it changes:
/// `CallState.reduce(_:_:)`. Pure, so every transition is unit-tested
/// without CallKit or LiveKit.
struct CallState: Equatable {
    /// Seconds of reconnecting after which the call reads "could not reconnect".
    static let reconnectGiveUp: TimeInterval = 30
    /// A mic paused by an interruption longer than this is flagged.
    static let longPause: TimeInterval = 5

    var phase: CallPhase = .idle
    var meetingName: String?
    var isMuted = false
    /// The mic state the SDK CONFIRMED, read back from our microphone
    /// publication after every change (ours, CallKit's, the host's).
    /// `isMuted` above is the native screen's request-time value; the
    /// page's mic button and the `SuiteMeetings` plugin read this one.
    var micEnabled = false
    /// The host (or the SFU) muted our mic track.
    var mutedByHost = false
    /// The current audio output's name ("iPhone", "AirPods Pro", ...).
    var route: String?
    /// Whether the call is playing through the built-in loudspeaker.
    var speakerOn = false
    /// The other PERSONS and agents in the call. Companion connections
    /// (`video:user:`) never land here: `reduce` drops them.
    var participants: [CallParticipant] = []
    /// Whether the SFU reports US as speaking (the local participant's
    /// `isSpeaking`, from the same speaker update every web viewer's
    /// `ActiveSpeakersChanged` uses). Drives the "you" row's ring.
    var localSpeaking = false
    /// Our own LiveKit identity (`user:<uuid>`), once connected. Never logged.
    var localIdentity: String?
    var reconnectingSince: Date?
    /// While a short interruption (Siri, an alarm) has the mic.
    var micPausedSince: Date?
    /// Set once an interruption held the mic longer than `longPause`.
    var hadLongMicPause = false
    /// The call clock: seconds banked before the current running stretch,
    /// and when that stretch started. It runs while connected (alone, on
    /// hold and on a poor connection included) and pauses while
    /// reconnecting. Advanced only by `.tick`, so it is testable.
    var clockBanked: TimeInterval = 0
    var clockRunningSince: Date?
    /// Whether media ever connected (the clock exists).
    var hasConnected = false

    /// Elapsed call time at `now`, or nil before media connected.
    func elapsed(at now: Date) -> TimeInterval? {
        guard hasConnected else { return nil }
        return clockBanked + (clockRunningSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    var activeSpeakers: [CallParticipant] { participants.filter(\.isSpeaking) }

    /// Every speaking LiveKit identity, ours included: the set the meeting
    /// page's tiles ring (`user:<uuid>`, `agent:...`).
    var speakingIdentities: Set<String> {
        var ids = Set(activeSpeakers.map(\.id))
        if localSpeaking, let localIdentity { ids.insert(localIdentity) }
        return ids
    }

    static func reduce(_ state: CallState, _ event: CallEvent) -> CallState {
        // Ended is terminal.
        if case .ended = state.phase { return state }
        var s = state
        switch event {
        case .startConnecting(let name):
            s.phase = .connecting
            s.meetingName = name

        case .connected:
            s.reconnectingSince = nil
            s.hasConnected = true
            if s.phase != .onHold { s.phase = presence(s) }

        case .reconnecting(let at):
            if s.reconnectingSince == nil { s.reconnectingSince = at }
            if s.phase != .couldNotReconnect && s.phase != .onHold { s.phase = .reconnecting }

        case .tick(let now):
            switch s.phase {
            case .connected, .alone, .poorConnection, .onHold:
                if s.hasConnected, s.clockRunningSince == nil { s.clockRunningSince = now }
            case .reconnecting, .couldNotReconnect:
                if let since = s.clockRunningSince {
                    s.clockBanked += max(0, now.timeIntervalSince(since))
                    s.clockRunningSince = nil
                }
            default:
                break
            }
            if let since = s.reconnectingSince, s.phase == .reconnecting,
                now.timeIntervalSince(since) >= reconnectGiveUp
            {
                s.phase = .couldNotReconnect
            }
            if let since = s.micPausedSince, now.timeIntervalSince(since) > longPause {
                s.hadLongMicPause = true
            }

        case .connectionQuality(let poor):
            if poor, s.phase.isLive {
                s.phase = .poorConnection
            } else if !poor, s.phase == .poorConnection {
                s.phase = presence(s)
            }

        case .participantsChanged(let participants):
            s.participants = CallParticipant.persons(participants)
            if s.phase == .connected || s.phase == .alone { s.phase = presence(s) }

        case .localParticipantChanged(let identity, let isSpeaking):
            s.localIdentity = identity
            s.localSpeaking = isSpeaking

        case .setMuted(let muted):
            s.isMuted = muted
            if !muted { s.mutedByHost = false }

        case .micConfirmed(let enabled):
            s.micEnabled = enabled

        case .micFailed:
            // The SDK refused the change: the confirmed state stands.
            break

        case .hostMuted(let muted):
            s.mutedByHost = muted
            if muted { s.isMuted = true }

        case .routeChanged(let name):
            // A route change never touches mute (canvas open question 4):
            // pulling out AirPods must not open the mic.
            s.route = name

        case .speakerChanged(let on):
            s.speakerOn = on

        case .held:
            s.phase = .onHold
            s.isMuted = true

        case .resumed:
            // The person resumed the call. The mic stays off: they unmute.
            if s.phase == .onHold { s.phase = s.reconnectingSince == nil ? presence(s) : .reconnecting }

        case .interruptionBegan(let at):
            if s.phase != .onHold { s.micPausedSince = at }

        case .interruptionEnded(let at):
            if let since = s.micPausedSince, at.timeIntervalSince(since) > longPause { s.hadLongMicPause = true }
            s.micPausedSince = nil

        case .ended(let reason):
            s.phase = .ended(reason)
            s.reconnectingSince = nil
            s.micPausedSince = nil
            s.localSpeaking = false
            s.micEnabled = false
        }
        return s
    }

    private static func presence(_ s: CallState) -> CallPhase {
        s.participants.isEmpty ? .alone : .connected
    }
}

enum CallEvent: Equatable {
    case startConnecting(meetingName: String?)
    case connected
    case reconnecting(at: Date)
    case tick(Date)
    case connectionQuality(poor: Bool)
    case participantsChanged([CallParticipant])
    /// Our own participant: its identity and whether the SFU says we speak.
    case localParticipantChanged(identity: String?, isSpeaking: Bool)
    case setMuted(Bool)
    /// Our microphone publication's state, read back from the SDK.
    case micConfirmed(Bool)
    /// A mic change we asked the SDK for failed.
    case micFailed
    case hostMuted(Bool)
    case routeChanged(String?)
    /// Whether the current output is the built-in loudspeaker.
    case speakerChanged(Bool)
    case held
    case resumed
    case interruptionBegan(at: Date)
    case interruptionEnded(at: Date)
    case ended(CallEndReason)
}

/// The call's speakerphone decision, apart from `AVAudioSession` so tests
/// can drive it.
///
/// Before this, the call ran `.playAndRecord` / `.voiceChat` without
/// `.defaultToSpeaker`, so audio started on the earpiece. Picking Speaker in
/// the route picker is an output override, and iOS drops an override on the
/// next category change or route change. The web view's own media (the
/// companion camera and remote video) can trigger those changes, so the
/// speaker fell back to the earpiece. Now the call keeps a speaker
/// PREFERENCE, defaulting to on, and puts it back after any change it did
/// not ask for. A connected headset, Bluetooth device, car or AirPlay
/// output always wins over the speaker.
enum CallAudioRoute {
    enum Output: Equatable {
        /// The earpiece.
        case receiver
        /// The built-in loudspeaker.
        case speaker
        /// Anything the person plugged in or paired: headphones, Bluetooth,
        /// CarPlay, AirPlay, USB, HDMI.
        case external
    }

    /// Why the route changed, reduced to what the policy needs.
    enum ChangeReason: Equatable {
        /// An output override: the system route picker, Control Center, or
        /// this app's own `overrideOutputAudioPort`.
        case override
        /// Any other reason: a category change (often someone else's), a
        /// device plugged in or removed, a configuration change.
        case other
    }

    enum Action: Equatable {
        /// The person picked an output: make it the preference.
        case adopt(speaker: Bool)
        /// The route moved away from the preference: apply it again.
        case reassert
        /// Something (often the web view's own media) moved the session off
        /// the call's `.playAndRecord`/`.voiceChat`: put the category back,
        /// on any route, a headset included, or the mic can stop capturing.
        case reassertCategory
        case none
    }

    static func hasExternal(_ outputs: [Output]) -> Bool { outputs.contains(.external) }

    static func isSpeaker(_ outputs: [Output]) -> Bool { outputs.contains(.speaker) }

    /// Whether to override the output to the loudspeaker. Never over a
    /// headset or a car.
    static func overridesToSpeaker(preferSpeaker: Bool, outputs: [Output]) -> Bool {
        preferSpeaker && !hasExternal(outputs)
    }

    /// What to do after a route change.
    static func onRouteChange(
        reason: ChangeReason, preferSpeaker: Bool, outputs: [Output], isCallCategory: Bool = true
    ) -> Action {
        if !isCallCategory { return .reassertCategory }
        if hasExternal(outputs) { return .none }
        let speaker = isSpeaker(outputs)
        if reason == .override { return speaker == preferSpeaker ? .none : .adopt(speaker: speaker) }
        return speaker == preferSpeaker ? .none : .reassert
    }
}
