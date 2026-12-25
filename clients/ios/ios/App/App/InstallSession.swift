import Foundation

/// What the shell does next to put a signed-in install in the web view.
enum LaunchStep: Equatable {
    /// Load this URL (a one-time handoff URL, or the page itself).
    case load(URL)
    /// No usable bearer: run the native ASWebAuthenticationSession sign-in.
    case signIn
    /// The install did not answer the way it should: offline, a timeout, a
    /// 5xx. The bearer is still good as far as anyone knows, so it stays and
    /// nobody is asked to sign in; `InstallOpener` tries again.
    case cantReach
}

/// Opens an install on its stored bearer instead of a new sign-in.
///
/// WKWebView keeps the install's session cookie only for the life of the
/// app process, so on a cold launch or an install switch the web view is
/// signed out even though the Keychain still holds a bearer. With a bearer,
/// `POST /api/app/handoff` returns a one-time URL that signs the web view
/// back in and lands on the page asked for. ONLY a 401 means the bearer was
/// revoked: it is removed and the native sign-in runs. Any other failure is
/// `.cantReach` and the bearer stays (task 01a2acb1): loading the page without
/// a cookie sent a signed-in person to the sign-in window.
struct InstallLauncher {
    let client: BurrowAPIClient
    let tokens: MutableTokenStore

    init(client: BurrowAPIClient = .shared, tokens: MutableTokenStore = KeychainTokenStore.shared) {
        self.client = client
        self.tokens = tokens
    }

    func start(install: Install, destination: URL?, completion: @escaping (LaunchStep) -> Void) {
        guard client.isSignedIn(host: install.host) else { return completion(.signIn) }
        client.handoff(host: install.host, path: Self.localPath(of: destination, on: install.host)) { result in
            switch result {
            case .success(let url):
                completion(.load(url))
            case .failure(BurrowAPIClient.Failure.status(401)):
                tokens.remove(for: install.host)
                // A revoked session took its VoIP row with it (task 01a28136).
                Task { @MainActor in VoIPRegistrar.shared.forget(host: install.host) }
                completion(.signIn)
            case .failure:
                completion(.cantReach)
            }
        }
    }

    /// The path (and query) of `url` when it is on `host`; nil for the root
    /// or anything else, so the handoff lands on `/`.
    static func localPath(of url: URL?, on host: String) -> String? {
        guard let url, url.host?.lowercased() == host.lowercased(),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let local = components.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
        return local == "/" ? nil : local
    }
}

/// Opens an install and keeps at it while the install can't be reached (task
/// 01a2acb1): the same page is asked for again with growing pauses, until it
/// opens, the server says 401, or something else is opened. The first failure
/// is quiet when it came quickly, so one lost request shows nothing.
///
/// Main thread only. The clock and the timer are injected for the tests.
final class InstallOpener {
    typealias Start = (Install, URL?, @escaping (LaunchStep) -> Void) -> Void

    /// Seconds before try 2, 3, 4...; the last entry repeats.
    static let pauses: [TimeInterval] = [1, 2, 4, 8, 15, 30]
    /// A try that took this long without an answer says so at once.
    static let slow: TimeInterval = 3

    /// Load this URL in the web view.
    var onLoad: (URL) -> Void = { _ in }
    /// The bearer is not valid (401), or there is none.
    var onSignIn: (Install, URL?) -> Void = { _, _ in }
    /// Show that the install can't be reached. May be called again.
    var onCantReach: (Install) -> Void = { _ in }

    private let start: Start
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let now: () -> Date

    /// What is being opened, until a page of the install has finished.
    private var target: (install: Install, destination: URL?)?
    private var failures = 0
    private var asking = false
    /// The one-time URL was handed to the web view and no page finished yet.
    private var loading = false
    /// The install redeemed the one-time URL and is redirecting to the page.
    private var redeemed = false
    /// Invalidates the answer and the timer of every earlier try.
    private var turn = 0

    init(
        start: @escaping Start,
        schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, block in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: block)
        },
        now: @escaping () -> Date = Date.init
    ) {
        self.start = start
        self.schedule = schedule
        self.now = now
    }

    func open(_ install: Install, at destination: URL?) {
        target = (install, destination)
        failures = 0
        ask()
    }

    /// "Try again", or the app came back to the front: do not wait for the
    /// pause to end. Does nothing while a try is running or none is needed.
    func retryNow() {
        guard target != nil, !asking, !loading else { return }
        ask()
    }

    /// Something else took over (the picker, a sign-in, a sign-out).
    func cancel() {
        turn += 1
        target = nil
        asking = false
        loading = false
    }

    /// The one-time URL itself did not load, or was answered with an error:
    /// ask for a fresh one. False when nothing was being opened.
    @discardableResult
    func handoffFailed() -> Bool {
        guard target != nil, loading else { return false }
        loading = false
        failed(after: 0)
        return true
    }

    /// The web view was redirected on from the one-time URL.
    func handoffRedeemed() {
        if loading { redeemed = true }
    }

    /// A page of the install finished loading: the web view is signed in.
    func pageFinished() {
        guard loading else { return }
        cancel()
    }

    /// The web view was sent to `/auth/login`: its cookie is gone, so open
    /// `page` again. When that already is the answer to a handoff, the page
    /// asked for may be one that never lets this person in: try the start
    /// page, and only if that is refused too, sign in.
    func signInRequested(_ install: Install, page: URL?) {
        guard loading, let target, target.install.host == install.host else {
            // A try is under way, or waiting for its turn: it goes on.
            if let target, target.install.host == install.host { return }
            return open(install, at: page)
        }
        // The page on its way out asks too, before the new one has a cookie.
        guard redeemed else { return }
        guard target.destination == nil else { return open(install, at: nil) }
        cancel()
        onSignIn(install, nil)
    }

    private func ask() {
        guard let target else { return }
        turn += 1
        let turn = turn
        let began = now()
        asking = true
        loading = false
        start(target.install, target.destination) { [weak self] step in
            self?.onMain {
                guard let self, self.turn == turn else { return }
                self.asking = false
                switch step {
                case .load(let url):
                    self.loading = true
                    self.redeemed = false
                    self.onLoad(url)
                case .signIn:
                    self.cancel()
                    self.onSignIn(target.install, target.destination)
                case .cantReach:
                    self.failed(after: self.now().timeIntervalSince(began))
                }
            }
        }
    }

    private func failed(after seconds: TimeInterval) {
        guard let target else { return }
        failures += 1
        turn += 1
        let turn = turn
        if failures > 1 || seconds >= Self.slow { onCantReach(target.install) }
        schedule(Self.pauses[min(failures, Self.pauses.count) - 1]) { [weak self] in
            guard let self, self.turn == turn else { return }
            self.ask()
        }
    }

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }
}

/// The page to come back to when the web view has to be signed in again: the
/// last page of `host` the web view showed or was on its way to.
enum WantedPage {
    static func next(_ current: URL?, seen url: URL?, host: String) -> URL? {
        guard let url, url.scheme == "https", url.host?.lowercased() == host.lowercased(),
            !url.path.hasPrefix("/auth/")
        else { return current }
        return url
    }
}

/// Native sign-out for one install, run when the web UI navigates to
/// `/auth/logout`:
///
/// 1. `DELETE /api/app/devices/:app_install_id`, so pushes stop;
/// 2. `DELETE /api/app/session`, so the bearer is revoked server-side;
/// 3. the bearer leaves the Keychain.
///
/// The Keychain entry is removed whatever the server answered: a person who
/// signed out offline is signed out on this phone. The shell then lets the
/// web `/auth/logout` run in the web view.
struct NativeSignOut {
    let client: BurrowAPIClient
    let tokens: MutableTokenStore
    let appInstallID: String
    /// Deletes the install's sealed-preview key with its bearer (task 01a1261e).
    let forgetPushKey: (String) -> Void

    init(
        client: BurrowAPIClient = .shared,
        tokens: MutableTokenStore = KeychainTokenStore.shared,
        appInstallID: String = InstallStore.shared.appInstallID,
        forgetPushKey: @escaping (String) -> Void = { PushKeyStore.shared.remove(for: $0) }
    ) {
        self.client = client
        self.tokens = tokens
        self.appInstallID = appInstallID
        self.forgetPushKey = forgetPushKey
    }

    func run(host: String, completion: @escaping () -> Void) {
        client.delete(host: host, path: BurrowAPIClient.devicePath(appInstallID)) { _ in
            client.delete(host: host, path: "/api/app/session") { _ in
                tokens.remove(for: host)
                forgetPushKey(host)
                completion()
            }
        }
    }
}
