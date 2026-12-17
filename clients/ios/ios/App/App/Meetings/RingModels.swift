import Foundation

/// One ring's VoIP payload (server: `Platform.Meetings.Ringing`, stage 2):
/// ids and display strings only, never a token.
struct RingPayload: Equatable {
    let ringID: String
    let meetingID: String
    let spaceID: String?
    let trigger: String?
    let callerName: String
    let installHost: String

    /// The CallKit call's UUID: the ring id (UUIDv7) itself.
    var callUUID: UUID? { UUID(uuidString: ringID) }

    /// What CallKit shows when the payload cannot be read.
    static let fallbackCallerName = "Burrow"

    /// Nil when a required key is missing or the wrong shape.
    init?(_ payload: [AnyHashable: Any]) {
        guard let ringID = payload["ring_id"] as? String, UUID(uuidString: ringID) != nil,
            let meetingID = payload["meeting_id"] as? String, !meetingID.isEmpty,
            let rawHost = payload["install_host"] as? String, let host = InstallStore.normalizeHost(rawHost)
        else { return nil }
        self.ringID = ringID
        self.meetingID = meetingID
        self.spaceID = payload["space_id"] as? String
        self.trigger = payload["trigger"] as? String
        let name = (payload["caller_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.callerName = name.isEmpty ? Self.fallbackCallerName : name
        self.installHost = host
    }

    init(ringID: String, meetingID: String, spaceID: String?, trigger: String?, callerName: String, installHost: String) {
        self.ringID = ringID
        self.meetingID = meetingID
        self.spaceID = spaceID
        self.trigger = trigger
        self.callerName = callerName
        self.installHost = installHost
    }
}

/// A `ring_cancel` VoIP push (server: `Ringing.cancel_for_meeting/1`, task
/// 01a28136): the call this ring belongs to ended while it was still
/// ringing. Ids only.
struct RingCancel: Equatable {
    static let type = "ring_cancel"

    let ringID: String

    /// The CallKit call's UUID: the ring id, as for `RingPayload`.
    var callUUID: UUID { UUID(uuidString: ringID)! }

    /// Nil unless `type` is `ring_cancel` and `ring_id` is a UUID.
    init?(_ payload: [AnyHashable: Any]) {
        guard payload["type"] as? String == Self.type, let ringID = payload["ring_id"] as? String, UUID(uuidString: ringID) != nil
        else { return nil }
        self.ringID = ringID
    }
}

/// What the person sees when a ring arrives during a call: the in-call
/// invite banner (canvas "Invites you to join").
struct RingInvite: Equatable, Identifiable {
    let ringID: String
    let meetingID: String
    let installHost: String
    /// "{Inviter} in {Meeting}", or "{Meeting} meeting". A DM call: the
    /// caller as this person names them (task 01a2391c stage 3).
    let title: String
    /// The line under the title: the alert's body when the ring came as a
    /// `meeting_ring_waiting` push ("Calling you" for a DM call), else
    /// "Invites you to join".
    let subtitle: String

    var id: String { ringID }
    /// The avatar letter: the caller's first letter.
    var initial: String { title.first.map { String($0).uppercased() } ?? "?" }

    init(ringID: String, meetingID: String, installHost: String, title: String, subtitle: String = RingBannerCopy.subtitle) {
        self.ringID = ringID
        self.meetingID = meetingID
        self.installHost = installHost
        self.title = title
        self.subtitle = subtitle
    }

    init(_ payload: RingPayload) {
        self.init(ringID: payload.ringID, meetingID: payload.meetingID, installHost: payload.installHost, title: payload.callerName)
    }

    /// From the `meeting_ring_waiting` alert push (category
    /// `SUITE_RING_WAITING` or `BURROW_RING_WAITING`): the title and the
    /// subtitle are the alert's title and body, so a DM call reads as the
    /// server wrote it ("Calling you"), never as a meeting invite.
    init?(userInfo: [AnyHashable: Any]) {
        guard let ringID = userInfo["ring_id"] as? String, let meetingID = userInfo["meeting_id"] as? String,
            let rawHost = userInfo["install_host"] as? String, let host = InstallStore.normalizeHost(rawHost)
        else { return nil }
        let alert = (userInfo["aps"] as? [String: Any])?["alert"] as? [String: Any]
        let title = (alert?["title"] as? String) ?? RingPayload.fallbackCallerName
        let body = (alert?["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(
            ringID: ringID, meetingID: meetingID, installHost: host, title: title,
            subtitle: body.isEmpty ? RingBannerCopy.subtitle : body)
    }
}
