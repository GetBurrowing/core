import WebKit
import XCTest
@testable import App

final class NavigationPolicyTests: XCTestCase {
    private let policy = NavigationPolicy(installHost: "burrow.example.net")

    func testInstallHostStaysInTheView() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/chat/abc"), isMainFrame: true), .allow)
        XCTAssertEqual(policy.decide(url: URL(string: "https://BURROW.example.net/inbox"), isMainFrame: true), .allow)
    }

    func testForeignHostOpensInSafari() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://github.com/Startup-Suite/core"), isMainFrame: true), .openExternally)
        // A look-alike suffix is a different host.
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net.evil.example/"), isMainFrame: true), .openExternally)
        // Another install is a different host too: switching goes through the picker.
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.org/chat"), isMainFrame: true), .openExternally)
    }

    func testForeignSubframeIsPartOfThePage() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://www.youtube.com/embed/x"), isMainFrame: false), .allow)
    }

    func testNonWebSchemesLeaveTheApp() {
        XCTAssertEqual(policy.decide(url: URL(string: "mailto:a@example.com"), isMainFrame: true), .openExternally)
        XCTAssertEqual(policy.decide(url: URL(string: "about:blank"), isMainFrame: true), .allow)
    }

    func testWebLoginIsTakenOverByTheNativeFlow() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/auth/login"), isMainFrame: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/auth/login?app_challenge=x"), isMainFrame: true), .allow)
    }

    func testEmailCodeSignInIsTakenOverByTheNativeFlow() {
        let install = "https://burrow.example.net"
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in"), isMainFrame: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in?return_to=%2Fchat"), isMainFrame: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in/"), isMainFrame: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "https://BURROW.example.net/auth/sign-in"), isMainFrame: true), .startNativeLogin)
        // The code page's own form posts end in the identity provider's
        // one-time-login redirect, so they are taken over too.
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/email/setup"), isMainFrame: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/email/complete"), isMainFrame: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/invitation"), isMainFrame: true), .startNativeLogin)
        // The native flow's own URL is left alone.
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in?app_challenge=x"), isMainFrame: true), .allow)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in"), isMainFrame: false), .allow)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in"), isMainFrame: false, isNewWindow: true), .startNativeLogin)
        // Exact paths, not prefixes.
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/sign-in-help"), isMainFrame: true), .allow)
        XCTAssertEqual(policy.decide(url: URL(string: "\(install)/auth/signin"), isMainFrame: true), .allow)
        // Foundation's `URL.path` already drops a trailing slash, so the URL
        // case above cannot catch a missing normaliser; pin it directly.
        XCTAssertEqual(NavigationPolicy.normalisedPath("/auth/sign-in/"), "/auth/sign-in")
        XCTAssertEqual(NavigationPolicy.normalisedPath("/"), "/")
    }

    /// An in-view /auth/sign-in is taken over, while the URL the sheet opens
    /// with is never cancelled by the policy (it carries app_challenge).
    func testTheSheetsOwnURLIsAllowedWhileAnInViewSignInIsTakenOver() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/auth/sign-in"), isMainFrame: true), .startNativeLogin)
        let sheetURL = AuthSession.loginURL(host: "burrow.example.net", challenge: "x")
        XCTAssertEqual(sheetURL.path, "/auth/login")
        XCTAssertEqual(policy.decide(url: sheetURL, isMainFrame: true), .allow)
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/auth/login?app_challenge=x"), isMainFrame: true), .allow)
    }

    func testAnotherHostsSignInStillOpensExternally() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.org/auth/sign-in"), isMainFrame: true), .openExternally)
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net.evil.example/auth/sign-in"), isMainFrame: true), .openExternally)
    }

    /// Guard: the identity provider is never allowlisted into the view.
    func testIdentityProviderOneTimeLoginIsNeverLoadedInTheView() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://id.example.org/lc/abc?redirect=%2Fauthorize"), isMainFrame: true), .openExternally)
    }

    func testNewWindowOnInstallLoadsInMainView() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://BURROW.example.net/tasks/abc"), isMainFrame: false, isNewWindow: true), .loadInMainView)
    }

    func testForeignNewWindowOpensExternally() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://outside.example/tasks/abc"), isMainFrame: false, isNewWindow: true), .openExternally)
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net.evil.example/"), isMainFrame: false, isNewWindow: true), .openExternally)
    }

    func testNewWindowKeepsNativeAuthenticationPolicy() {
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/auth/login"), isMainFrame: false, isNewWindow: true), .startNativeLogin)
        XCTAssertEqual(policy.decide(url: URL(string: "https://burrow.example.net/auth/logout"), isMainFrame: false, isNewWindow: true), .signOut)
        XCTAssertEqual(
            policy.decide(url: URL(string: "https://burrow.example.net/auth/login?app_challenge=x"), isMainFrame: false, isNewWindow: true),
            .loadInMainView
        )
    }

    func testPullToRefreshIsOffInChat() {
        XCTAssertFalse(NavigationPolicy.allowsPullToRefresh(path: "/chat"))
        XCTAssertFalse(NavigationPolicy.allowsPullToRefresh(path: "/chat/0198-abc"))
        XCTAssertTrue(NavigationPolicy.allowsPullToRefresh(path: "/inbox"))
        XCTAssertTrue(NavigationPolicy.allowsPullToRefresh(path: "/chatter"))
    }
}

/// Task 01a1934d stage 7: the sign-out / sign-in race and the server-side
/// sign-out redirect.
final class ShellSessionTests: XCTestCase {
    private let host = "burrow.example.net"
    private lazy var policy = NavigationPolicy(installHost: host)
    private let chat = URL(string: "https://burrow.example.net/chat")!
    private let settings = URL(string: "https://burrow.example.net/settings")!
    private let logout = URL(string: "https://burrow.example.net/auth/logout")!
    private let endSession = URL(string: "https://id.example.org/end-session")!

    private func decide(_ url: URL) -> NavigationDecision { policy.decide(url: url, isMainFrame: true) }

    /// The App Review run: sign out, start a sign-in within 25 s, let the
    /// watchdog run. Recovery's loads reach WebKit's policy, so each is
    /// routed through `ShellSession` exactly as `handle(_:)` routes it.
    func testASignInStartedRightAfterASignOutSurvivesTheWatchdog() {
        var timers: [(due: TimeInterval, block: () -> Void)] = []
        var clock: TimeInterval = 0
        var loads: [URL] = []
        var actions: [ShellNavigationAction] = []
        var session: ShellSession!
        let recovery = WebLoadRecovery(
            load: { request in
                loads.append(request.url!)
                actions.append(session.action(for: self.decide(request.url!), installHost: self.host))
            },
            schedule: { delay, block in timers.append((clock + delay, block)) },
            log: { _ in })
        session = ShellSession(recovery: { recovery })
        func advance(_ seconds: TimeInterval) {
            let until = clock + seconds
            while let next = timers.indices.filter({ timers[$0].due <= until }).min(by: { timers[$0].due < timers[$1].due }) {
                let timer = timers.remove(at: next)
                clock = timer.due
                timer.block()
            }
            clock = until
        }

        // Signed in, on Settings.
        recovery.shellLoad(URLRequest(url: chat))
        recovery.didCommit(url: settings)
        recovery.didFinish(url: settings)

        // Sign out: the shell loads its own /auth/logout, the end-session
        // redirect finishes it, and WebKit reports the cancel against Settings.
        session.beginSignOut(host: host)
        session.recordSignOutLoad(URLRequest(url: logout))
        XCTAssertEqual(session.action(for: decide(logout), installHost: host), .allow)
        XCTAssertEqual(session.action(for: decide(endSession), installHost: host), .finishSignOut)
        recovery.failed(url: settings, domain: "WebKitErrorDomain", code: 102)
        session.finishSignOut()

        // Four seconds later the picker's Continue opens the sign-in sheet.
        advance(4)
        session.opened()
        session.beginSignIn(host: host)

        // The watchdog's 25 s, and more, pass with the sheet open.
        advance(60)
        XCTAssertEqual(loads, [], "recovery re-issued \(loads.map(\.path))")
        XCTAssertFalse(actions.contains(.signOut), "a re-issued load signed the person out")
        XCTAssertEqual(session.signingInHost, host, "the sign-in is still in flight")
        XCTAssertNil(session.signingOutHost)

        // The sheet's sign-in fails or is cancelled: the picker's Continue
        // starts a fresh one.
        session.endSignIn()
        session.opened()
        session.beginSignIn(host: host)
        XCTAssertEqual(session.signingInHost, host)
    }

    func testALogoutDuringASignInIsIgnoredNotASignOut() {
        let session = ShellSession(recovery: { nil })
        XCTAssertEqual(session.action(for: .signOut, installHost: host), .signOut, "the web Log out link")
        session.beginSignIn(host: host)
        XCTAssertEqual(session.action(for: .signOut, installHost: host), .ignore)
        XCTAssertEqual(session.action(for: .signOut, installHost: "other.example.net"), .signOut)
        session.endSignIn()
        XCTAssertEqual(session.action(for: .signOut, installHost: host), .signOut)
    }

    /// While a sign-out runs: its own /auth/logout loads, the end-session
    /// redirect or a login request finishes it (the pre-stage-7 rule).
    func testRoutingDuringASignOut() {
        let session = ShellSession(recovery: { nil })
        session.beginSignOut(host: host)
        XCTAssertEqual(session.action(for: .signOut, installHost: host), .allow)
        XCTAssertEqual(session.action(for: .openExternally, installHost: host), .finishSignOut)
        XCTAssertEqual(session.action(for: .startNativeLogin, installHost: host), .finishSignOut)
        XCTAssertEqual(session.action(for: .allow, installHost: host), .allow)
        XCTAssertEqual(session.action(for: .loadInMainView, installHost: host), .loadInMainView)
        session.finishSignOut()
        XCTAssertNil(session.signingOutHost)
        XCTAssertEqual(session.action(for: .openExternally, installHost: host), .openExternally)
    }

    /// Account deletion: `POST /account/delete` answers with a redirect to
    /// /auth/logout, which must end on the picker, not the IdP's page.
    func testAServerRedirectToLogoutSignsOut() {
        let session = ShellSession(recovery: { nil })
        XCTAssertEqual(session.redirectAction(for: decide(logout), installHost: host), .signOut)
        XCTAssertEqual(session.redirectAction(for: decide(chat), installHost: host), .allow)
        XCTAssertEqual(session.redirectAction(for: decide(endSession), installHost: host), .allow)
        // Another install's /auth/logout is not this install's sign-out.
        XCTAssertEqual(
            session.redirectAction(for: decide(URL(string: "https://other.example.net/auth/logout")!), installHost: host), .allow)
        session.beginSignIn(host: host)
        XCTAssertEqual(session.redirectAction(for: decide(logout), installHost: host), .ignore)
        session.endSignIn()
        session.beginSignOut(host: host)
        XCTAssertEqual(session.redirectAction(for: decide(logout), installHost: host), .allow, "the sign-out's own load")
    }

    private final class RedirectedWebView: WKWebView {
        var stubURL: URL?
        override var url: URL? { stubURL }
    }

    /// The trace delegate hands the shell every server redirect, with the
    /// URL WebKit redirected to.
    @MainActor
    func testTheTraceDelegateReportsServerRedirects() {
        let recovery = WebLoadRecovery(load: { _ in }, schedule: { _, _ in }, log: { _ in })
        let trace = WebLoadTracingDelegate(target: nil, recovery: recovery)
        var seen: [URL?] = []
        trace.onServerRedirect = { seen.append($0) }
        let webView = RedirectedWebView(frame: .zero)
        webView.stubURL = logout
        trace.webView(webView, didReceiveServerRedirectForProvisionalNavigation: nil)
        XCTAssertEqual(seen, [logout])
    }
}
