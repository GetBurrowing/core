import CallKit
import Foundation
import PushKit
import os

/// PushKit for rings (task 01a10db7 stage 5).
///
/// Created in `application(_:didFinishLaunchingWithOptions:)` before it
/// returns, so a VoIP push that launched the app is delivered. The VoIP
/// push credential goes hex-encoded to `POST /api/app/voip_devices` on
/// every install this app holds a bearer for, and nowhere else: it is
/// never logged, stored or shown. The server drops the VoIP row with the
/// session on sign-out (and on an APNs 410) without the app learning of
/// it, so sign-out calls `forget(host:)` and a host's registration expires
/// after `reregisterInterval` (task 01a28136).
@MainActor
final class VoIPRegistrar: NSObject, PKPushRegistryDelegate {
    static let shared = VoIPRegistrar()

    private static let log = Logger(subsystem: "com.kobo-ai.burrow", category: "rings")

    /// A host is told again once its last post is this old, which covers
    /// a row the server deleted on its own.
    static let reregisterInterval: TimeInterval = 12 * 3600

    private var registry: PKPushRegistry?
    /// The current credential, hex. In memory only.
    var hexCredential: String?
    /// Installs told about `hexCredential` in this process, with when.
    private(set) var registeredHosts: [String: Date] = [:]

    private let now: () -> Date
    private let isSignedIn: (String) -> Bool
    private let hosts: () -> [String]
    private let post: (String, String) async throws -> Void

    /// `post(hex, host)`. The defaults are the app's real clock, installs
    /// and request; tests inject their own.
    init(
        now: @escaping () -> Date = Date.init,
        isSignedIn: @escaping (String) -> Bool = { BurrowAPIClient.shared.isSignedIn(host: $0) },
        hosts: @escaping () -> [String] = { InstallStore.shared.installs.map(\.host) },
        post: @escaping (String, String) async throws -> Void = { try await VoIPRegistrar.post(hex: $0, host: $1) }
    ) {
        self.now = now
        self.isSignedIn = isSignedIn
        self.hosts = hosts
        self.post = post
        super.init()
    }

    func start() {
        guard registry == nil else { return }
        let registry = PKPushRegistry(queue: .main)
        registry.delegate = self
        registry.desiredPushTypes = [.voIP]
        self.registry = registry
    }

    /// Registers the credential with any signed-in install not yet told,
    /// or told more than `reregisterInterval` ago (after a sign-in, and
    /// when the app becomes active). Returns the posts it started.
    @discardableResult
    func registerWithSignedInInstalls() -> [Task<Void, Never>] {
        guard let hexCredential else { return [] }
        var started: [Task<Void, Never>] = []
        for host in hosts() where isDue(host) && isSignedIn(host) {
            // Before the post, so a second call this turn does not post again.
            let stamp = now()
            registeredHosts[host] = stamp
            let post = self.post
            started.append(
                Task {
                    do {
                        try await post(hexCredential, host)
                        Self.log.info("voip device registered host=\(host, privacy: .public)")
                    } catch {
                        Self.log.error("voip device registration failed host=\(host, privacy: .public)")
                        if self.registeredHosts[host] == stamp { self.registeredHosts[host] = nil }
                    }
                })
        }
        return started
    }

    /// Sign-out: the server dropped this host's row, so the next sign-in
    /// must post the credential again.
    func forget(host: String) {
        registeredHosts[host] = nil
    }

    private func isDue(_ host: String) -> Bool {
        guard let last = registeredHosts[host] else { return true }
        return now().timeIntervalSince(last) >= Self.reregisterInterval
    }

    /// The only request the credential travels in.
    static func voipDeviceBody(hex: String) -> [String: Any] {
        [
            "token": hex,
            "environment": BurrowAPI.pushEnvironment,
            "bundle_id": Bundle.main.bundleIdentifier ?? "com.kobo-ai.burrow",
            "app_install_id": InstallStore.shared.appInstallID,
        ]
    }

    static let voipDevicesPath = "/api/app/voip_devices"

    static func post(hex: String, host: String) async throws {
        let response = try await BurrowAPIClient.shared.send(
            host: host, path: voipDevicesPath, method: "POST", json: voipDeviceBody(hex: hex))
        guard response.isSuccess else { throw BurrowAPIClient.Failure.status(response.status) }
    }

    // MARK: PKPushRegistryDelegate (delivered on the main queue)

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        guard type == .voIP else { return }
        let hex = PushRegistrar.hex(pushCredentials.token)
        MainActor.assumeIsolated {
            if hex != self.hexCredential { self.registeredHosts = [:] }
            self.hexCredential = hex
            self.registerWithSignedInInstalls()
        }
    }

    nonisolated func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        MainActor.assumeIsolated {
            self.hexCredential = nil
            self.registeredHosts = [:]
        }
    }

    nonisolated func pushRegistry(
        _ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        let dictionary = payload.dictionaryPayload
        MainActor.assumeIsolated {
            VoIPEntry.receive(payload: dictionary, completion: completion)
        }
    }
}

/// `IncomingCallReporting` on the app's one `CXProvider`. CallKit answers
/// on its own queue; the answer is handed back on the main queue.
final class ProviderCallReporter: IncomingCallReporting {
    private let provider: CXProvider

    init(provider: CXProvider) {
        self.provider = provider
    }

    /// A ring. `hasVideo` stays false even though the provider supports
    /// video (task 01a13ca2): every call answers as audio, and only the
    /// page's confirmed camera reports video later.
    static func incomingUpdate(callerName: String) -> CXCallUpdate {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: callerName)
        update.localizedCallerName = callerName
        update.hasVideo = false
        update.supportsHolding = true
        update.supportsDTMF = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        return update
    }

    func reportIncoming(uuid: UUID, callerName: String, completion: @escaping (Error?) -> Void) {
        let update = Self.incomingUpdate(callerName: callerName)
        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }

    func reportEnded(uuid: UUID, reason: CXCallEndedReason) {
        provider.reportCall(with: uuid, endedAt: Date(), reason: reason)
    }
}

#if DEBUG
    /// DEBUG-only VoIP injection: a simulator cannot receive a VoIP push
    /// (`xcrun simctl push`: "VoIP ... not supported"), so the review rig
    /// feeds a captured payload in here. Both doors go through
    /// `VoIPEntry.receive`, exactly as the PushKit delegate does.
    ///
    ///   * launch argument `-BurrowInjectVoIP <base64 JSON>`
    ///   * `burrow://debug/voip?payload=<base64 JSON>`
    ///
    /// Compiled out of Release.
    @MainActor
    enum DebugVoIPSeam {
        static let argument = "BurrowInjectVoIP"

        /// Decodes standard or URL-safe base64 of a JSON object.
        static func payload(base64: String) -> [AnyHashable: Any]? {
            var text = base64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while text.count % 4 != 0 { text += "=" }
            guard let data = Data(base64Encoded: text),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return nil }
            return object
        }

        /// A payload that is not base64 JSON still goes in (as an empty,
        /// malformed payload): the seam must behave like a real bad push.
        static func inject(base64: String, completion: @escaping () -> Void = {}) {
            VoIPEntry.receive(payload: payload(base64: base64) ?? [:], completion: completion)
        }

        /// `burrow://debug/voip?payload=...`; false for any other URL.
        @discardableResult
        static func handle(url: URL, completion: @escaping () -> Void = {}) -> Bool {
            guard url.scheme?.lowercased() == DeepLink.scheme, url.host?.lowercased() == "debug", url.path == "/voip",
                let encoded = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "payload" })?.value
            else { return false }
            inject(base64: encoded, completion: completion)
            return true
        }

        /// The launch argument, once the shell is up.
        static func applyLaunchArgument() {
            guard let encoded = UserDefaults.standard.string(forKey: argument) else { return }
            inject(base64: encoded)
        }
    }
#endif
