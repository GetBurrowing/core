import AVFoundation
import Foundation
import LiveKit
import UIKit
import os

/// One LiveKit room for one native call: connect with the join response,
/// publish the mic, subscribe to AUDIO only (no video track is ever
/// subscribed, so a phone call costs no video bandwidth).
///
/// Audio session: CallKit owns activation. The SDK's automatic
/// `AVAudioSession` management is off (`CallController` turns it off once),
/// and the audio engine is unavailable until CallKit calls
/// `provider(_:didActivate:)`, which calls `audioActivated()`.
///
/// Reports what happens as `CallEvent`s through `onEvent`, on the main queue.
/// Logs room name, participant counts and byte counters only: never the
/// token or the join response.
final class MeetingSession: NSObject, RoomDelegate, @unchecked Sendable {
    private static let log = Logger(subsystem: "com.kobo-ai.burrow", category: "meetings")

    let room = Room()
    /// Remote track statistics feed the DEBUG inbound-byte counter only.
    #if DEBUG
        private static let reportsStatistics = true
    #else
        private static let reportsStatistics = false
    #endif
    private let join: MeetingJoin
    private let onEvent: (CallEvent) -> Void
    /// Our own mic changes in flight, so their mute updates on our track
    /// are not mistaken for a host mute (task 01a28136: a token per change,
    /// taken before the first publish too).
    let localMute = LocalMuteTokens()
    private var leaving = false
    /// The last local `isSpeaking` traced, so the trace logs changes only.
    private var tracedLocalSpeaking: Bool?
    #if DEBUG
        private var statsTimer: Timer?
    #endif

    /// Test seams (task 01a28136 stage 3). Nil runs the real LiveKit call:
    /// the room connect, the mic publish, and the engine availability
    /// (true = `.default`, false = `.none`).
    var connectRoom: ((_ url: String) async throws -> Void)?
    var publishMic: (() async throws -> Void)?
    var setEngine: ((_ available: Bool) throws -> Void)?

    init(join: MeetingJoin, onEvent: @escaping (CallEvent) -> Void) {
        self.join = join
        self.onEvent = onEvent
        super.init()
        room.add(delegate: self)
    }

    /// Connects and publishes the mic, unless `wantsMic` (read once the
    /// room is connected) says the person muted while it was connecting: a
    /// mute chosen then stays muted, and the mic is published on the next
    /// unmute. The engine stays off until the audio session is active.
    func connect(defaultURL: String?, wantsMic: @MainActor () -> Bool = { true }) async throws {
        guard let url = join.url ?? defaultURL else { throw LiveKitError(.failedToParseUrl) }
        try engine(available: false)
        if let connectRoom {
            try await connectRoom(url)
        } else {
            try await room.connect(
                url: url, token: join.token,
                connectOptions: ConnectOptions(autoSubscribe: false),
                roomOptions: RoomOptions(adaptiveStream: false, dynacast: false, reportRemoteTrackStatistics: Self.reportsStatistics))
        }
        Self.log.info("meeting connected room=\(self.join.roomName, privacy: .public) remote=\(self.room.remoteParticipants.count)")
        MeetingTrace.append("connect ok remote=\(room.remoteParticipants.count)")
        for participant in room.remoteParticipants.values {
            subscribeAudio(of: participant)
        }
        let micWanted = await wantsMic()
        if micWanted {
            let publish = localMute.begin()
            do {
                if let publishMic {
                    try await publishMic()
                } else {
                    try await room.localParticipant.setMicrophone(enabled: true)
                }
            } catch {
                localMute.end(publish)
                MeetingTrace.append("mic enable failed")
                throw error
            }
            localMute.expire(publish)
        } else {
            MeetingTrace.append("mic left off: muted while connecting")
        }
        traceMicPublication("after-connect")
        emit(.micConfirmed(room.localParticipant.isMicrophoneEnabled()))
        publishParticipants()
        #if DEBUG
            startStats()
        #endif
    }

    /// CallKit activated the audio session: let the engine run.
    func audioActivated() {
        do {
            try engine(available: true)
            MeetingTrace.append("engine availability=default")
        } catch {
            MeetingTrace.append("engine availability=default failed")
        }
        traceMicPublication("after-activate")
    }

    private func engine(available: Bool) throws {
        if let setEngine { return try setEngine(available) }
        try AudioManager.shared.setEngineAvailability(available ? .default : .none)
    }

    /// CallKit deactivated it (the call ended, or another call took over).
    func audioDeactivated() {
        do {
            try AudioManager.shared.setEngineAvailability(.none)
            MeetingTrace.append("engine availability=none")
        } catch {
            MeetingTrace.append("engine availability=none failed")
        }
    }

    /// Asks the SDK for `enabled`, then reads the CONFIRMED state back from
    /// our microphone publication. Emits `.micConfirmed` with it, or
    /// `.micFailed` when the SDK threw or the publication did not follow;
    /// returns the confirmed state, or nil on failure.
    @discardableResult
    func setMicrophone(enabled: Bool) async -> Bool? {
        let change = localMute.begin()
        defer { localMute.expire(change) }
        do {
            _ = try await room.localParticipant.setMicrophone(enabled: enabled)
        } catch {
            localMute.end(change)
            MeetingTrace.append("mic set enabled=\(enabled) failed")
            emit(.micFailed)
            return nil
        }
        traceMicPublication("after-set enabled=\(enabled)")
        let confirmed = room.localParticipant.isMicrophoneEnabled()
        guard confirmed == enabled else {
            MeetingTrace.append("mic set enabled=\(enabled) not confirmed")
            emit(.micFailed)
            return nil
        }
        emit(.micConfirmed(confirmed))
        return confirmed
    }

    /// Whether our mic publication exists, and its mute flag. No identity.
    private func traceMicPublication(_ when: String) {
        if let publication = room.localParticipant.firstAudioPublication {
            MeetingTrace.append("mic publication=present muted=\(publication.isMuted) \(when)")
        } else {
            MeetingTrace.append("mic publication=absent \(when)")
        }
    }

    func disconnect() async {
        leaving = true
        #if DEBUG
            await MainActor.run { statsTimer?.invalidate() }
        #endif
        await room.disconnect()
    }

    // MARK: Audio only

    private func subscribeAudio(of participant: RemoteParticipant) {
        for publication in participant.trackPublications.values {
            guard let remote = publication as? RemoteTrackPublication, remote.kind == .audio else { continue }
            Task { try? await remote.set(subscribed: true) }
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        guard publication.kind == .audio else { return }
        Task { try? await publication.set(subscribed: true) }
    }

    // MARK: Connection

    func room(_ room: Room, didUpdateConnectionState connectionState: ConnectionState, from oldConnectionState: ConnectionState) {
        switch connectionState {
        case .reconnecting: emit(.reconnecting(at: Date()))
        case .connected where oldConnectionState == .reconnecting: emit(.connected)
        default: break
        }
    }

    func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        guard !leaving else { return }
        Self.log.info("meeting disconnected room=\(self.join.roomName, privacy: .public)")
        // The room ended, we were removed, or the connection is gone for good:
        // all of them end the call from the far side. Removal is its own
        // ending: the ended screen offers no rejoin.
        emit(.ended(Self.endReason(for: error?.type)))
    }

    /// How a LiveKit disconnect ends the call. Removal is its own ending (the
    /// ended screen offers no rejoin); a duplicate identity means this person
    /// joined again elsewhere and that connection replaced this one.
    static func endReason(for type: LiveKitErrorType?) -> CallEndReason {
        switch type {
        case .participantRemoved: return .removed
        case .duplicateIdentity: return .replaced
        default: return .remoteEnded
        }
    }

    func room(_ room: Room, participant: Participant, didUpdateConnectionQuality quality: ConnectionQuality) {
        guard participant is LocalParticipant else { return }
        emit(.connectionQuality(poor: quality == .poor || quality == .lost))
    }

    // MARK: People

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        subscribeAudio(of: participant)
        MeetingTrace.append("remote joined remote=\(room.remoteParticipants.count)")
        publishParticipants()
    }

    func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        MeetingTrace.append("remote left remote=\(room.remoteParticipants.count)")
        publishParticipants()
    }
    func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) { publishParticipants() }
    func room(_ room: Room, participant: Participant, didUpdateName name: String) { publishParticipants() }
    func room(_ room: Room, participant: Participant, didUpdateMetadata metadata: String?) { publishParticipants() }

    private func publishParticipants() {
        let local = room.localParticipant
        let localSpeaking = local.isSpeaking
        if tracedLocalSpeaking != localSpeaking {
            tracedLocalSpeaking = localSpeaking
            MeetingTrace.append("local speaking=\(localSpeaking) remote=\(room.remoteParticipants.count)")
        }
        let people = room.remoteParticipants.values
            .map { p in
                CallParticipant(
                    id: p.identity?.stringValue ?? UUID().uuidString,
                    name: p.name,
                    isAgent: CallParticipant.isAgent(kindIsAgent: p.kind == .agent, metadata: p.metadata),
                    isSpeaking: p.isSpeaking)
            }
            .sorted { $0.id < $1.id }
        emit(.participantsChanged(people))
        emit(.localParticipantChanged(identity: local.identity?.stringValue, isSpeaking: localSpeaking))
    }

    // MARK: Mute

    func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        guard participant is LocalParticipant, trackPublication.source == .microphone else { return }
        let local = localMute.consume()
        MeetingTrace.append("mic publication muted=\(isMuted) expected=\(local)")
        // Every confirmed change, whatever caused it: our call, CallKit
        // (Control Centre, AirPods, the lock screen) or a host mute.
        emit(.micConfirmed(!isMuted))
        if local { return }
        // Nobody here asked: the host or the SFU muted our track.
        emit(.hostMuted(isMuted))
    }

    private func emit(_ event: CallEvent) {
        DispatchQueue.main.async { self.onEvent(event) }
    }

    // MARK: DEBUG counters (byte counts and participant counts only)

    #if DEBUG
        /// Total inbound RTP bytes across every subscribed remote audio track.
        var inboundAudioBytes: UInt64 {
            room.remoteParticipants.values
                .flatMap { $0.audioTracks }
                .compactMap { $0.track?.statistics?.inboundRtpStream }
                .flatMap { $0 }
                .compactMap(\.bytesReceived)
                .reduce(0, +)
        }

        private func startStats() {
            DispatchQueue.main.async {
                self.statsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    let state = UIApplication.shared.applicationState == .active ? "active" : "background"
                    Self.log.info(
                        "meeting-stats room=\(self.join.roomName, privacy: .public) remote=\(self.room.remoteParticipants.count) inbound_bytes=\(self.inboundAudioBytes) app=\(state, privacy: .public)"
                    )
                }
            }
        }
    #endif
}

/// Our own mic changes in flight (task 01a28136). Each change takes a
/// token BEFORE it asks the SDK; the first mute update on our track while
/// any token is held is ours and consumes the oldest. A failed change
/// drops only its own token (an overlapping change keeps its), and a
/// change whose update never came expires its token shortly after it
/// returns, so a later host mute is never swallowed. Thread-safe: LiveKit
/// calls the delegate off the main queue.
final class LocalMuteTokens: @unchecked Sendable {
    /// How long a returned change may still see its own update.
    static let grace: TimeInterval = 2

    private let lock = NSLock()
    private var held: [UUID] = []
    private let schedule: (TimeInterval, @escaping @Sendable () -> Void) -> Void

    init(
        schedule: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void = { after, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: work)
        }
    ) {
        self.schedule = schedule
    }

    func begin() -> UUID {
        let token = UUID()
        lock.lock()
        held.append(token)
        lock.unlock()
        return token
    }

    func end(_ token: UUID) {
        lock.lock()
        held.removeAll { $0 == token }
        lock.unlock()
    }

    /// The change returned: its update may still be on its way.
    func expire(_ token: UUID) {
        schedule(Self.grace) { [weak self] in self?.end(token) }
    }

    /// A mute update on our track: true (and one token spent) if it is ours.
    func consume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !held.isEmpty else { return false }
        held.removeFirst()
        return true
    }
}

/// Debug builds only (task 01a13c62 stage 1): what the native call did with
/// the mic and the audio session, appended to `Library/Caches/meeting-trace.log`
/// so a device run can be read afterwards over Wi-Fi, where console capture
/// does not work:
/// `xcrun devicectl device copy from --domain-type appDataContainer
/// --domain-identifier com.kobo-ai.burrow --source Library/Caches/meeting-trace.log`.
/// Constants, booleans and counts ONLY: never the token, the join response,
/// a name, an identity or a room name (`MeetingSourceScanTests` checks).
/// Release builds compile this to nothing.
enum MeetingTrace {
    #if DEBUG
        private static let lock = NSLock()
        private static let url: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("meeting-trace.log")
        private static let stamp: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
    #endif

    static func append(_ line: String) {
        #if DEBUG
            guard let url else { return }
            lock.lock()
            defer { lock.unlock() }
            guard let data = "\(stamp.string(from: Date())) \(line)\n".data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        #endif
    }
}
