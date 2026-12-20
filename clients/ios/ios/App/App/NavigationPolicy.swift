import Foundation

/// What the shell does with one web view navigation.
enum NavigationDecision: Equatable {
    /// Stay in the web view.
    case allow
    /// Cancel the new window and load its request in the existing web view.
    case loadInMainView
    /// Cancel and hand the URL to iOS (Safari, Mail, Phone...).
    case openExternally
    /// Cancel and sign in natively with ASWebAuthenticationSession.
    case startNativeLogin
    /// Cancel, sign out natively (device, session, Keychain), then let the
    /// web logout run in the view (NativeSignOut).
    case signOut
}

/// The shell's navigation rule: the selected install's host stays in the
/// view; every other host opens in Safari. Pure so it can be unit tested.
///
/// - Sub-frame loads are allowed whatever their host: an embed (a video, a
///   canvas iframe) is part of the install's page, not a navigation away.
/// - The install's own `/auth/login` in the main frame is the web app asking
///   for a sign-in. pocket-id's passkey ceremony does not complete inside a
///   third-party WKWebView (README, Login), so the shell runs the native
///   flow instead. A URL already carrying `app_challenge` is that native
///   flow's own URL and is left alone.
/// - The emailed-code sign-in page (`/auth/sign-in`) and its own form posts
///   (`/auth/email/setup`, `/auth/email/complete`, `/auth/invitation`) are
///   taken over the same way (`nativeLoginPaths`). Spending a code ends in a
///   redirect to the identity provider's one-time-login URL, a foreign host
///   the rule above hands to Safari, so run in the view the sign-in would
///   leave the app. The sheet's own copy of these pages is not the web view
///   and never reaches this policy. Paths match exactly (one trailing slash
///   allowed), never by prefix. A web view holding no install page never
///   shows these pages: with no bearer the app opens the sheet first. They
///   are reached from a page already in the view, through a link to them
///   (the code page's own "use another sign-in option" link, or one posted
///   in chat) or a server redirect to them. WebKit puts main-frame
///   redirects through this policy too, so a redirect to `/auth/sign-in` is
///   cancelled like a link to it. The native sheet always starts at
///   `/auth/login`, never at the cancelled URL.
/// - The install's own `/auth/logout` in the main frame is the web "Log
///   out" link. The app's bearer and APNs device outlive the web cookie, so
///   the shell signs out natively first.
struct NavigationPolicy {
    let installHost: String

    static let inViewSchemes: Set<String> = ["about", "data", "blob", "capacitor"]

    /// Main-frame paths on the install host that start the native sign-in.
    static let nativeLoginPaths: Set<String> = [
        "/auth/login",
        "/auth/sign-in",
        "/auth/email/setup",
        "/auth/email/complete",
        "/auth/invitation",
    ]

    /// `path` with at most one trailing slash removed (`/` stays `/`).
    /// `URL.path` already drops it today; this keeps the match exact if the
    /// caller moves to an accessor that keeps it.
    static func normalisedPath(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    func decide(url: URL?, isMainFrame: Bool, isNewWindow: Bool = false) -> NavigationDecision {
        let isMainFrame = isMainFrame || isNewWindow
        guard let url, let scheme = url.scheme?.lowercased() else { return .allow }
        if Self.inViewSchemes.contains(scheme) { return .allow }
        guard scheme == "https" || scheme == "http" else { return .openExternally }

        let host = url.host?.lowercased() ?? ""
        guard host == installHost.lowercased() else {
            return isMainFrame ? .openExternally : .allow
        }

        if isMainFrame, url.path == "/auth/logout" {
            return .signOut
        }
        if isMainFrame, Self.nativeLoginPaths.contains(Self.normalisedPath(url.path)),
            !(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains(where: { $0.name == "app_challenge" })
        {
            return .startNativeLogin
        }
        return isNewWindow ? .loadInMainView : .allow
    }

    /// Pull-to-refresh is off in chat views, where pulling down already
    /// means loading older messages (canvas Layout intent).
    static func allowsPullToRefresh(path: String) -> Bool {
        !(path == "/chat" || path.hasPrefix("/chat/"))
    }
}

/// What the shell does with a navigation once its own sign-in and sign-out
/// state is taken into account (`ShellSession.action(for:installHost:)`).
enum ShellNavigationAction: Equatable {
    case allow
    case loadInMainView
    case openExternally
    case startNativeLogin
    /// Cancel and sign out natively (`BurrowBridgeViewController.signOut(of:)`).
    case signOut
    /// Cancel: the sign-out this shell is running has reached its end (the
    /// identity provider's end-session redirect, or the signed-out install
    /// asking for a login). Show the install picker.
    case finishSignOut
    /// Cancel and do nothing. A `/auth/logout` that arrives while a sign-in
    /// to the same install is in flight is stale (a re-issued load of the
    /// last sign-out), never the person asking to sign out again.
    case ignore
}

/// The shell's sign-in and sign-out bookkeeping, kept out of the view
/// controller so the sign-out / sign-in race is unit tested (task 01a1934d
/// stage 7).
///
/// The race it closes: after a sign-out, WebLoadRecovery's watchdog re-issued
/// the cancelled `/auth/logout` load 25 s later; the shell read that as a new
/// sign-out of the install the person was signing back in to, and tore the
/// open sign-in sheet down. So:
/// - the sign-out's own `/auth/logout` load is recorded as NOT recoverable;
/// - finishing a sign-out drops whatever recovery still holds;
/// - while a sign-in to an install is in flight, a `/auth/logout` of that
///   install is ignored, never treated as a sign-out.
final class ShellSession {
    private(set) var signingOutHost: String?
    private(set) var signingInHost: String?
    private let recovery: () -> WebLoadRecovery?

    init(recovery: @escaping () -> WebLoadRecovery?) {
        self.recovery = recovery
    }

    /// An install was opened from the picker or a deep link.
    func opened() {
        signingOutHost = nil
    }

    func beginSignOut(host: String) {
        signingOutHost = host
    }

    /// Records the sign-out's `/auth/logout` load. Recovery never re-issues it.
    func recordSignOutLoad(_ request: URLRequest) {
        recovery()?.shellLoad(request, recoverable: false)
    }

    func finishSignOut() {
        signingOutHost = nil
        recovery()?.abandon()
    }

    func beginSignIn(host: String) {
        signingInHost = host
    }

    func endSignIn() {
        signingInHost = nil
    }

    /// `decision` is `NavigationPolicy.decide` for a navigation action of the
    /// install `installHost`.
    func action(for decision: NavigationDecision, installHost: String) -> ShellNavigationAction {
        if signingOutHost == installHost {
            switch decision {
            case .signOut, .allow: return .allow
            case .openExternally, .startNativeLogin: return .finishSignOut
            case .loadInMainView: return .loadInMainView
            }
        }
        switch decision {
        case .allow: return .allow
        case .loadInMainView: return .loadInMainView
        case .openExternally: return .openExternally
        case .startNativeLogin: return .startNativeLogin
        case .signOut: return signingInHost == installHost ? .ignore : .signOut
        }
    }

    /// A main-frame server redirect (`didReceiveServerRedirectForProvisionalNavigation`)
    /// to `decision`. The server ends a session by redirecting to
    /// `/auth/logout` (account deletion's `POST /account/delete`). WebKit
    /// normally puts that redirect through the navigation policy too, but
    /// the App Review run saw it followed into the web view instead, so the
    /// shell also takes it over here. Only `.signOut`, `.ignore` or `.allow`.
    func redirectAction(for decision: NavigationDecision, installHost: String) -> ShellNavigationAction {
        guard decision == .signOut, signingOutHost != installHost else { return .allow }
        return signingInHost == installHost ? .ignore : .signOut
    }
}
