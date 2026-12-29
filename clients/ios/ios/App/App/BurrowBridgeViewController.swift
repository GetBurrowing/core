import AuthenticationServices
import Capacitor
import Combine
import SwiftUI
import UIKit
import UserNotifications
import WebKit

/// The shell: Capacitor's bridge around the selected install's web UI.
///
/// - edge to edge (`contentInsetAdjustmentBehavior = .never`); the web UI
///   pads itself with `env(safe-area-inset-*)` (`viewport-fit=cover` in
///   root.html.heex);
/// - the status bar follows the web UI's theme, read from `data-theme`;
/// - the install host stays in the view, every other host opens in Safari
///   (NavigationPolicy, applied through `SuiteNative.shouldOverrideLoad`);
/// - pull-to-refresh is a UIRefreshControl in the base-content colour, off
///   on `/chat` paths.
final class BurrowBridgeViewController: CAPBridgeViewController {
    private let store = InstallStore.shared
    private let plugin = BurrowNativePlugin()
    private let meetingsPlugin = BurrowMeetingsPlugin()
    private let voicePlugin = BurrowVoicePlugin()
    private var callScreen: UIViewController?
    private var callObservation: AnyCancellable?
    private var activeObservation: NSObjectProtocol?
    private var foregroundObservation: NSObjectProtocol?
    private var incomingObservation: AnyCancellable?
    private var incomingPrompt: UIViewController?
    private(set) var currentInstall: Install?
    private var policy: NavigationPolicy?
    private var auth: AuthSession?
    private let refresh = UIRefreshControl()
    private var urlObservation: NSKeyValueObservation?
    private var loadingObservation: NSKeyValueObservation?
    private var webStatusBarStyle: UIStatusBarStyle?
    private var didStart = false
    private var navTrace: WebLoadTracingDelegate?
    /// Held here because `WKWebView.uiDelegate` is weak (task 01a1ad86).
    private(set) var mediaCaptureTrace: WebMediaCaptureTrace?
    private var webRecovery: WebLoadRecovery?
    /// Kept across a new controller so recreating cannot reset the retry budget.
    private var recoveryRequest: URLRequest?
    private var loadErrorView: WebLoadErrorView?
    private var cantReachHost: UIViewController?
    private var progressObservation: NSKeyValueObservation?
    private var pickerHost: UIViewController?
    private lazy var opener = makeOpener()
    private let switchBanner = SwitchBannerPresenter()
    private var badgesObservation: NSObjectProtocol?
    /// Hides the web view while it is between installs, so one install's
    /// page never shows under another's sign-in sheet.
    private let cover = UIView()
    /// The page to return to after the web view had to be signed in again.
    private var wantedPage: URL?
    /// The sign-in and sign-out in flight (task 01a1934d stage 7).
    private lazy var session = ShellSession(recovery: { [weak self] in self?.webRecovery })
    /// Set by SceneDelegate when the app was cold-launched from the
    /// Switch install quick action.
    var startOnPicker = false
    /// Set by SceneDelegate when a widget's deep link cold-launched the app.
    var pendingDeepLink: DeepLink?

    /// The native tab bar (task 01a1557b), hidden until the web's first
    /// `tabBarState`.
    private var tabBarHost: NativeTabBarHosting?
    private(set) var tabBarState = NativeTabBarState()
    /// Bumped by the document-start script for every new main-frame
    /// document; a document that sends no state by didFinish (plus a grace)
    /// hides the bar.
    private var documentGeneration = 0
    private var documentSentState = false
    /// Hosts that already have the document-start script.
    private var tabBarScriptHosts = Set<String>()
    private var pushedTabBarHeight: CGFloat?
    private var backdropObservation: NSKeyValueObservation?
    private var backdropSampling = false
    #if DEBUG
        /// Task 01a20618: geometry-only chat probe, Library/Caches/chat-geometry.log.
        private var geometryProbe: ChatGeometryProbe?
    #endif

    /// DEBUG only: `-BurrowLoginProbe <host>` loads that host's `/auth/login`
    /// with no navigation policy at all, to measure a plain in-WKWebView
    /// pocket-id login (README, Login).
    private var loginProbeHost: String? {
        #if DEBUG
            return UserDefaults.standard.string(forKey: "BurrowLoginProbe")
        #else
            return nil
        #endif
    }

    /// Every shell-issued load goes through here so webload.log records it,
    /// and whether a navigation was already in flight.
    /// `recoverable: false` is the sign-out's `/auth/logout`, which recovery
    /// must never issue a second time (`ShellSession`).
    /// `opening` keeps the "can't reach" screen until the page has finished.
    private func loadTraced(_ request: URLRequest, reason: String, recoverable: Bool = true, opening: Bool = false) {
        loadErrorView?.removeFromSuperview()
        loadErrorView = nil
        if !opening { removeCantReach() }
        navTrace?.noteShellLoad(reason, url: request.url, webView: webView)
        if recoverable {
            webRecovery?.shellLoad(request)
        } else {
            session.recordSignOutLoad(request)
        }
        webView?.load(request)
    }

    // MARK: Capacitor hooks

    #if DEBUG
        override func instanceDescriptor() -> InstanceDescriptor {
            let descriptor = super.instanceDescriptor()
            if UserDefaults.standard.string(forKey: "BurrowTabBarFixture") != nil {
                // Use Capacitor's initial load, avoiding an index.html load
                // racing a second fixture load from viewDidAppear.
                descriptor.appStartPath = "tabbar-fixture.html"
            }
            return descriptor
        }
    #endif

    override func capacitorDidLoad() {
        #if DEBUG
            if UserDefaults.standard.string(forKey: "BurrowTabBarFixture") != nil,
                let config = bridge?.config
            {
                // Install before Capacitor issues its initial navigation.
                addTabBarScript(host: config.serverURL.host ?? "localhost")
            }
        #endif
        plugin.shell = self
        bridge?.registerPluginInstance(plugin)
        // Native meetings (task 01a10db7 stage 3), beside `SuiteNative`.
        meetingsPlugin.shell = self
        bridge?.registerPluginInstance(meetingsPlugin)
        // On-device Voice (task 01a20dc5 stage 1), beside the meetings plugin.
        bridge?.registerPluginInstance(voicePlugin)
        // CapacitorBridge.init makes its own CAPNotificationRouter the
        // notification delegate unless `ios.handleApplicationNotifications`
        // is false. That config line is the first guard; this is the second,
        // so Reply, Open and a tap always reach NotificationRouter.shared.
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BurrowColor.surface.uiColor
        guard let webView else { return }
        webView.isOpaque = false
        webView.backgroundColor = BurrowColor.surface.uiColor
        webView.scrollView.backgroundColor = BurrowColor.surface.uiColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = true
        // Trace every navigation event; Capacitor's handler still gets each call.
        if !(webView.navigationDelegate is WebLoadTracingDelegate) {
            var config = WebLoadRecovery.Config()
            #if DEBUG
                if UserDefaults.standard.string(forKey: "BurrowInjectNavigationFailure") == "double-commit" {
                    // Index 2 is the rebuilt view's own load. Its finish is
                    // genuine (nothing suppresses it), so it gets a measured
                    // bound, not the 0.25 s that makes the original view's
                    // two injected hangs fire quickly (task 01a27c51). In run
                    // 49853265741 the rebuilt view finished 0.414 s (iphone)
                    // and 0.347 s (ipad) after commit, and the 0.25 s bound
                    // exhausted recovery on both. Across 28 rebuilt views in
                    // iOS-workflow artifacts, commit to finish took 0.044 to
                    // 0.414 s. Bound and hard cap: 0.414 + 23.5 s worst stall
                    // excess (run 49754723188) = 23.9, rounded up to 25 s.
                    config.finishBounds = [0.25, 0.25, 25]
                    config.finishHardCaps = [1, 1, 25]
                    config.backoff = [0.05]
                }
            #endif
            let load: (URLRequest) -> Void = { [weak self] request in
                self?.navTrace?.noteShellLoad("recovery", url: request.url, webView: self?.webView)
                self?.webView?.load(request)
            }
            let recreate: (URLRequest) -> Void = { [weak self] request in self?.recreateShell(for: request) }
            let recovery = webRecovery ?? WebLoadRecovery(config: config, load: load, recreate: recreate)
            recovery.setLoadHandlers(load: load, recreate: recreate)
            recovery.onExhausted = { [weak self] in self?.showWebLoadError() }
            #if DEBUG
                recovery.onRecoveredPage = { [weak self, weak recovery] count in
                    self?.webView?.evaluateJavaScript("window.burrowFixtureRecovered && window.burrowFixtureRecovered(\(count))")
                    if recovery?.hasRecreated == true {
                        self?.webView?.evaluateJavaScript("window.burrowFixtureRecreated && window.burrowFixtureRecreated()")
                    }
                }
                // Task 01a285d6: the fixture's settled stamp, written by native
                // code once the load recovery is waiting on has committed AND
                // finished. A recreated controller runs viewDidLoad again and
                // sets this hook on the shared recovery again.
                recovery.onSettled = { [weak self, weak recovery] in
                    guard UserDefaults.standard.string(forKey: "BurrowTabBarFixture") != nil else { return }
                    self?.stampFixtureSettled(recovered: recovery?.recoveredPages ?? 0, recreated: recovery?.hasRecreated ?? false)
                }
            #endif
            webRecovery = recovery
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak recovery] webView, _ in
                recovery?.progress(webView.estimatedProgress)
            }
            let trace = WebLoadTracingDelegate(target: webView.navigationDelegate, recovery: recovery)
            trace.onServerRedirect = { [weak self] url in self?.serverRedirected(to: url) }
            trace.onHandoffRefused = { [weak self] in self?.handoffDidNotLoad() }
            trace.onFinish = { [weak self] url in
                guard let self, let host = self.currentInstall?.host, WantedPage.next(nil, seen: url, host: host) != nil else { return }
                self.opener.pageFinished()
                self.removeCantReach()
            }
            navTrace = trace
            webView.navigationDelegate = trace
            WebLoadLog.logger.notice("trace-installed isLoading=\(webView.isLoading) current=\(WebLoadLog.describe(webView.url), privacy: .public)")
        }
        // Trace media-capture requests (task 01a1ad86); Capacitor's UI delegate
        // still answers everything else. A recreated shell runs this again.
        if !(webView.uiDelegate is WebMediaCaptureTrace) {
            let capture = WebMediaCaptureTrace(target: webView.uiDelegate) { [weak self] in self?.currentInstall?.host }
            mediaCaptureTrace = capture
            webView.uiDelegate = capture
            WebLoadLog.event("media-capture-trace-installed target=\(capture.target != nil)")
        }

        #if DEBUG
            if UserDefaults.standard.string(forKey: "BurrowTabBarFixture") != nil,
                let config = bridge?.config
            {
                addTabBarScript(host: config.serverURL.host ?? "localhost")
                if recoveryRequest == nil {
                    // super.viewDidLoad has already issued this one initial
                    // request. Register its watchdog without issuing it again.
                    let request = URLRequest(url: config.appStartServerURL)
                    navTrace?.noteShellLoad("tabbar-fixture-bootstrap", url: request.url, webView: webView)
                    webRecovery?.shellLoad(request)
                }
            }
        #endif

        #if DEBUG
            if geometryProbe == nil { geometryProbe = ChatGeometryProbe(controller: self, webView: webView) }
        #endif

        cover.backgroundColor = BurrowColor.surface.uiColor
        cover.frame = webView.bounds
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.isHidden = true
        webView.addSubview(cover)
        installTabBar()
        webView.configuration.userContentController.add(
            WeakScriptMessageHandler(self), name: NativeTabBarDocument.messageName)

        refresh.tintColor = BurrowColor.onSurface.uiColor
        refresh.addTarget(self, action: #selector(pullToRefresh), for: .valueChanged)

        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
            DispatchQueue.main.async { self?.webViewURLChanged(webView.url) }
        }
        loadingObservation = webView.observe(\.isLoading, options: [.new]) { [weak self] webView, _ in
            guard !webView.isLoading else { return }
            DispatchQueue.main.async {
                self?.refresh.endRefreshing()
                self?.syncStatusBarWithWebTheme()
                self?.uncoverIfOnCurrentInstall(webView.url)
                self?.hideTabBarUnlessDocumentSendsState()
            }
        }

        // The in-call screen (stage 4): full screen while the call wants it
        // presented, through the ended screen until Done.
        callObservation = CallController.shared.$presented
            .receive(on: DispatchQueue.main)
            .sink { [weak self] presented in self?.syncCallScreen(presented) }
        // The simulator's in-app incoming ring (RingCenter.systemEndsIncomingCalls).
        incomingObservation = RingWaiting.shared.$incoming
            .map { $0?.invite }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] invite in self?.syncIncomingPrompt(invite) }
        CallController.shared.openWeb = { [weak self] host, path in
            self?.openCallPage(host: host, path: path)
        }
        // Back from the background (the Lock Screen Burrow button, the app
        // switcher): an explicit return, so a call hidden with "Open chat"
        // shows again. Control Center does not background the app.
        foregroundObservation = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.opener.retryNow()
            Task { @MainActor in CallController.shared.enteredForeground() }
        }
        // Back in the app (the Lock Screen Burrow button, Recents) with a
        // call up: show the call again (`handleBecameActive`).
        activeObservation = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in Self.handleBecameActive() }
        }

        // Per-install unread changed: the web shell re-asks
        // `SuiteNative.installBadges()` (task 01a1261e; contract from stage 3).
        badgesObservation = NotificationCenter.default.addObserver(
            forName: .burrowInstallBadgesChanged, object: nil, queue: .main
        ) { [weak self] _ in
            self?.bridge?.triggerWindowJSEvent(eventName: "burrowInstallBadges")
        }

        // An App Intent opening a space, task or meeting. Before the shell
        // has started, the link waits for viewDidAppear.
        IntentNavigator.handler = { [weak self] link in
            guard let self else { return }
            if self.didStart {
                self.open(link)
            } else {
                self.pendingDeepLink = link
            }
        }
    }

    /// Set once the shell has started. A tap that comes earlier (it launched
    /// the app) is parked by the router and taken in `viewDidAppear`; opened
    /// at once, its page was replaced by the start page (task 01a2acb1).
    private func takeNotificationOpens() {
        NotificationRouter.shared.openHandler = { [weak self] install, url in
            guard let self else { return }
            // Task 01a1261e: a tap that moves the app to ANOTHER install says so.
            #if DEBUG
                self.geometryProbe?.notificationOpen(url)
            #endif
            let switching = SwitchBanner.shouldShow(currentHost: self.currentInstall?.host, targetHost: install.host)
            self.open(install, at: url)
            if switching { self.switchBanner.show(SwitchBanner.message(install.displayName), in: self) }
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        takeNotificationOpens()
        WebLoadLog.logger.notice(
            "viewDidAppear isLoading=\(self.webView?.isLoading ?? false) current=\(WebLoadLog.describe(self.webView?.url), privacy: .public)")
        if let request = recoveryRequest {
            recoveryRequest = nil
            #if DEBUG
                if UserDefaults.standard.string(forKey: "BurrowTabBarFixture") != nil {
                    // The replacement bridge's initial load is already the
                    // fixture; preserve the recovery epoch and avoid a second load.
                    navTrace?.noteShellLoad("recreated-capacitor-bootstrap", url: request.url, webView: webView)
                    _ = startTabBarFixture()
                    return
                }
            #endif
            if let host = request.url?.host { addTabBarScript(host: host) }
            navTrace?.noteShellLoad("recreated-capacitor", url: request.url, webView: webView)
            webView?.load(request)
            if let (install, url) = NotificationRouter.shared.takePendingOpen() { open(install, at: url) }
            return
        }
        #if DEBUG
            DebugVoIPSeam.applyLaunchArgument()
            if startMeetingProbe() { return }
            if startTabBarFixture() { return }
        #endif

        if let host = loginProbeHost {
            loadTraced(URLRequest(url: URL(string: "https://\(host)/auth/login")!), reason: "login-probe")
            return
        }
        if let link = pendingDeepLink ?? IntentNavigator.takePending() {
            pendingDeepLink = nil
            open(link)
        } else if let (install, url) = NotificationRouter.shared.takePendingOpen() {
            open(install, at: url)
        } else if !startOnPicker, store.hasConfirmedSelection, let install = store.selectedInstall {
            open(install, at: nil)
        } else {
            presentPicker()
        }
    }

    /// The bridge under a window root (the root itself, or the Duo shell's
    /// content).
    static func find(in root: UIViewController?) -> BurrowBridgeViewController? {
        ShellRoot.content(of: root) as? BurrowBridgeViewController
    }

    /// Replace the controller, letting Capacitor's normal loadView lifecycle
    /// create its bridge, delegates, script handlers and WKWebView together.
    private func recreateShell(for request: URLRequest) {
        // On the iPhone Duo the bridge is the shell's content, not the window
        // root: only the content is swapped (task 01a1fa7c stage 1).
        let shell = duoShell
        guard let window = view.window, window.rootViewController === self || (shell != nil && window.rootViewController === shell) else {
            showWebLoadError()
            return
        }
        WebLoadLog.logger.notice("recovery replacing Capacitor shell")
        if let activeObservation { NotificationCenter.default.removeObserver(activeObservation) }
        if let foregroundObservation { NotificationCenter.default.removeObserver(foregroundObservation) }
        foregroundObservation = nil
        if let badgesObservation { NotificationCenter.default.removeObserver(badgesObservation) }
        activeObservation = nil
        badgesObservation = nil
        callObservation?.cancel()
        incomingObservation?.cancel()
        progressObservation?.invalidate()
        urlObservation?.invalidate()
        loadingObservation?.invalidate()
        backdropObservation?.invalidate()
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        let replacement = BurrowBridgeViewController()
        replacement.webRecovery = webRecovery
        replacement.recoveryRequest = request
        replacement.currentInstall = currentInstall
        replacement.policy = policy
        replacement.wantedPage = wantedPage
        opener.cancel()
        // Parked until the replacement has started.
        NotificationRouter.shared.openHandler = nil
        replacement.tabBarState = tabBarState
        replacement.navBack = navBack
        if #available(iOS 18, *), let shell = shell as? DuoShellController {
            shell.replaceContent(with: replacement)
        } else {
            window.rootViewController = replacement
        }
    }

    private func showWebLoadError() {
        guard loadErrorView == nil else { return }
        // Nothing is gained by loading a used or expired one-time URL again.
        if webRecovery?.isHandoff == true, currentInstall != nil { return handoffDidNotLoad() }
        WebLoadLog.logger.notice("recovery showing terminal error")
        webView?.isHidden = false
        let error = WebLoadErrorView(retry: { [weak self] in self?.retryWebLoad() })
        error.translatesAutoresizingMaskIntoConstraints = false
        cover.addSubview(error)
        NSLayoutConstraint.activate([
            error.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
            error.leadingAnchor.constraint(equalTo: cover.leadingAnchor, constant: 24),
            error.trailingAnchor.constraint(equalTo: cover.trailingAnchor, constant: -24),
        ])
        cover.isHidden = false
        view.bringSubviewToFront(cover)
        loadErrorView = error
    }

    /// Retry (task 01a23377 stage 4): clear the error, hide the cover as a
    /// normal load does, and run the boot load again with a fresh budget.
    private func retryWebLoad() {
        WebLoadLog.logger.notice("recovery retry tapped")
        loadErrorView?.removeFromSuperview()
        loadErrorView = nil
        cover.isHidden = true
        let fallback = bridge.map { URLRequest(url: $0.config.appStartServerURL) }
        webRecovery?.restart(fallback: fallback)
    }

    // MARK: Can't reach the install (task 01a2acb1)

    private func makeOpener() -> InstallOpener {
        let launcher = InstallLauncher()
        let opener = InstallOpener(start: { install, url, answer in
            // Always a turn later: the sign-in sheet can't present from within
            // viewDidAppear of a cold start with no bearer.
            launcher.start(install: install, destination: url) { step in DispatchQueue.main.async { answer(step) } }
        })
        opener.onLoad = { [weak self] url in self?.loadTraced(URLRequest(url: url), reason: "install-launch", opening: true) }
        opener.onSignIn = { [weak self] install, url in
            self?.removeCantReach()
            self?.signIn(to: install, then: url)
        }
        opener.onCantReach = { [weak self] install in self?.showCantReach(install) }
        return opener
    }

    /// The one-time URL was refused or never loaded.
    private func handoffDidNotLoad() {
        webRecovery?.abandon()
        if !opener.handoffFailed(), let install = currentInstall { opener.open(install, at: wantedPage) }
    }

    /// The picker's "can't reach" screen over the web view, while the opener
    /// keeps trying. The bearer stays: only "Sign in again" asks to sign in.
    private func showCantReach(_ install: Install) {
        guard cantReachHost == nil, let webView else { return }
        WebLoadLog.event("install can't be reached; trying again")
        webView.isHidden = false
        loadErrorView?.removeFromSuperview()
        loadErrorView = nil
        let host = UIHostingController(
            rootView: CantReachView(
                host: install.host,
                tryAgain: { [weak self] in self?.opener.retryNow() },
                chooseAnother: { [weak self] in
                    self?.opener.cancel()
                    self?.presentPicker()
                },
                signInAgain: { [weak self] in
                    guard let self else { return }
                    self.opener.cancel()
                    self.signIn(to: install, then: self.wantedPage)
                }))
        host.view.backgroundColor = BurrowColor.surface.uiColor
        host.view.frame = cover.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addChild(host)
        cover.addSubview(host.view)
        host.didMove(toParent: self)
        cover.isHidden = false
        view.bringSubviewToFront(cover)
        cantReachHost = host
    }

    private func removeCantReach() {
        guard let host = cantReachHost else { return }
        cantReachHost = nil
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
        cover.isHidden = true
    }

    // MARK: Native in-call screen (stage 4)

    private func syncCallScreen(_ presented: Bool) {
        if presented, callScreen == nil {
            let host = InCallHostingController(rootView: InCallScreen(controller: CallController.shared))
            host.modalPresentationStyle = .fullScreen
            callScreen = host
            // Not on a sheet that is on its way out (the in-app ring prompt
            // dismissing as its Answer joins).
            let presenter = presentedViewController.flatMap { $0.isBeingDismissed ? nil : $0 } ?? self
            presenter.present(host, animated: true)
        } else if !presented, let screen = callScreen {
            callScreen = nil
            screen.dismiss(animated: true)
        }
    }

    private func syncIncomingPrompt(_ invite: RingInvite?) {
        if let invite, incomingPrompt == nil {
            let waiting = RingWaiting.shared
            let host = InCallHostingController(
                rootView: IncomingRingPrompt(
                    invite: invite, decline: { waiting.declineIncoming() }, answer: { waiting.answerIncoming() }))
            host.modalPresentationStyle = .overFullScreen
            incomingPrompt = host
            var top: UIViewController = self
            while let next = top.presentedViewController { top = next }
            top.present(host, animated: true)
        } else if invite == nil, let prompt = incomingPrompt {
            incomingPrompt = nil
            prompt.dismiss(animated: true)
        }
    }

    /// "Open full meeting" (a DM call's "Open chat", which opens its chat
    /// page) and "Open the space": the page on the call's install,
    /// switching installs only when the call's is not loaded. Only the web
    /// view moves; the native call is not touched.
    private func openCallPage(host: String, path: String) {
        guard let url = URL(string: "https://\(host)\(path)") else { return }
        if currentInstall?.host.lowercased() == host.lowercased() {
            loadTraced(URLRequest(url: url), reason: "call-page")
        } else if let install = store.add(host: host) {
            open(install, at: url)
        }
    }

    #if DEBUG
        /// DEBUG measurement (stage 3): `BURROW_MEETING_PROBE_URL` /
        /// `_TOKEN` / `_ROOM` in the launch environment connect a native call
        /// straight to a LiveKit server, skipping sign-in. Values are never
        /// logged.
        private func startMeetingProbe() -> Bool {
            guard let url = env("BURROW_MEETING_PROBE_URL"),
                let credential = env("BURROW_MEETING_PROBE_TOKEN")
            else {
                return false
            }
            CallController.shared.startProbe(
                url: url, token: credential,
                roomName: env("BURROW_MEETING_PROBE_ROOM") ?? "probe",
                meetingName: env("BURROW_MEETING_PROBE_NAME") ?? "Design review",
                useCallKit: env("BURROW_MEETING_PROBE_CALLKIT") != "0")
            return true
        }

        /// The launch-environment value of `name`. Empty counts as unset.
        private func env(_ name: String) -> String? {
            guard let value = ProcessInfo.processInfo.environment[name], !value.isEmpty else {
                return nil
            }
            return value
        }
    #endif

    // MARK: Native tab bar (task 01a1557b)

    private func installTabBar() {
        guard tabBarHost == nil else { return }
        let host = NativeTabBarFactory.make(for: self)
        host.install(in: self)
        // The closed Duo's side strip: the bottom reservation goes to 0 while
        // the vertical bar is in use, and comes back when it is not.
        // Registered on the shell: the content itself reports no edge.
        if #available(iOS 27.1, *) {
            (duoShell ?? self).registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
                [weak self] (_: UIViewController, _: UITraitCollection) in
                self?.syncLayoutToWeb()
            }
        }
        host.onTap = { [weak self] key in self?.tabTapped(key) }
        host.render(tabBarState)
        tabBarHost = host
        installNavBar()
    }

    // MARK: Native Back on the iPhone Duo (task 01a1fa7c stage 4)

    /// The web's last `navBarState` target.
    private(set) var navBack: NativeNavBack?
    /// The attribute state last pushed to this document, nil when unknown
    /// (a new document has none).
    private var pushedVerticalBar: Bool?
    /// The posture last pushed as `<html data-native-duo-open>`, nil when
    /// unknown (a new document has none).
    private var pushedDuoOpen: Bool?

    private func installNavBar() {
        guard #available(iOS 27.1, *), duoShell != nil else { return }
        // The strip edge is read from the shell and window (the content
        // itself reports none), the same source as the bottom reservation.
        duoShell?.registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
            [weak self] (_: UIViewController, _: UITraitCollection) in
            self?.syncNavBar()
        }
        syncNavBar()
    }

    /// `BurrowNative.navBarState` from the web.
    func applyNavBarState(_ payload: [String: Any]) {
        navBack = NativeNavBack.parse(payload)
        syncNavBar()
    }

    /// Draws the item and sets `<html data-native-vertical-bar>` in the same
    /// main-thread turn, so the web control and the native one swap with no
    /// frame where both, or neither, show. A no-op off the Duo.
    private func syncNavBar() {
        guard #available(iOS 18, *), let shell = duoShell as? DuoShellController else { return }
        shell.onNavBack = { [weak self] in self?.navBackTapped() }
        shell.renderNavBack(navBack, verticalBar: DuoLayout.verticalBarActive(for: self), tabsShown: tabBarState.stripShown)
        // The attribute follows the native bar exactly: while the strip is
        // hidden (a page that sends no state) the web shows its own control
        // again, so there is still one Back. The web hiding its own bar no
        // longer hides the strip (stage 5, `stripShown`).
        let drawn = shell.navBarShown
        guard pushedVerticalBar != drawn, let script = NativeNavBarDocument.attributeScript(isDuo: true, verticalBar: drawn) else { return }
        pushedVerticalBar = drawn
        webView?.evaluateJavaScript(script)
    }

    /// The native item's tap: the web clicks its own control.
    private func navBackTapped() {
        bridge?.triggerWindowJSEvent(eventName: NativeNavBarDocument.tapEvent)
    }

    /// `SuiteNative.tabBarState` from the web.
    func applyTabBarState(_ payload: [String: Any]) {
        documentSentState = true
        tabBarState = tabBarState.applying(payload)
        tabBarHost?.render(tabBarState)
        syncNavBar()
        observeBackdrop()
        for delay in [0.15, 0.7, 1.6] { scheduleBackdropSample(after: delay) }
        #if DEBUG
            WebLoadLog.event("tabbar-transition request visible=\(tabBarState.shown) items=\(tabBarState.items.joined(separator: ","))")
            reportTabBarFixture()
        #endif
    }

    // MARK: Backdrop (task 01a174e8 stage 3, option 1)

    /// Re-samples the content under the bar while the page scrolls.
    private func observeBackdrop() {
        guard backdropObservation == nil, let scrollView = webView?.scrollView else { return }
        backdropObservation = scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleBackdropSample(after: 0.2) }
        }
    }

    private func scheduleBackdropSample(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.sampleBackdrop() }
    }

    /// Snapshots the web content behind the bar and gives the bar the style
    /// that matches it.
    private func sampleBackdrop() {
        guard let webView, let host = tabBarHost, !host.bar.isHidden else { return }
        // Reduce Transparency draws the bar as a solid system fill: nothing
        // behind it shows through, so the web's own scheme and inks stand.
        if UIAccessibility.isReduceTransparencyEnabled {
            host.applyBackdrop(nil)
            return
        }
        guard !backdropSampling else { return }
        let area = webView.convert(host.bar.bounds, from: host.bar).intersection(webView.bounds)
        guard !area.isNull, area.width > 1, area.height > 1 else { return }
        backdropSampling = true
        // A snapshot that never calls back must not stop later samples.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.backdropSampling = false }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = area
        configuration.snapshotWidth = 64
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backdropSampling = false
                guard let cgImage = image?.cgImage, let luminance = NativeTabBarBackdrop.luminance(of: cgImage) else {
                    #if DEBUG
                        NativeTabBarProbe.lastBackdrop = "snapshot-failed"
                    #endif
                    return
                }
                #if DEBUG
                    NativeTabBarProbe.lastBackdrop = String(format: "%.3f", luminance)
                #endif
                #if DEBUG
                    let before = self.tabBarHost?.bar.overrideUserInterfaceStyle
                #endif
                let current = NativeTabBarBackdrop.tie(web: self.tabBarState.interfaceStyle, current: self.tabBarHost?.backdropStyle)
                self.tabBarHost?.applyBackdrop(NativeTabBarBackdrop.style(forLuminance: luminance, current: current))
                #if DEBUG
                    // Only the flat backdrop pages wait on the style; a report at
                    // a random moment could catch a tap mid-flight on the others.
                    let onBackdropPage = self.webView?.url?.query?.contains("backdrop=") == true
                    if onBackdropPage, before != self.tabBarHost?.bar.overrideUserInterfaceStyle { self.reportTabBarFixture() }
                #endif
            }
        }
    }

    /// A tap: `burrowNativeTab` with `{key, reselect}`. Tapping the selected
    /// tab is a reselect; the web decides what that does.
    private func tabTapped(_ key: String) {
        let detail: [String: Any] = ["key": key, "reselect": tabBarState.isReselect(key)]
        guard let data = try? JSONSerialization.data(withJSONObject: ["detail": detail]), let json = String(data: data, encoding: .utf8) else { return }
        bridge?.triggerWindowJSEvent(eventName: NativeTabBarDocument.tapEvent, data: json)
    }

    /// The document-start script for `host`: marks `<html data-native-tab-bar>`
    /// and sets `--native-tab-bar-height` on that host's pages only. Added
    /// once per host; each copy checks its own host.
    private func addTabBarScript(host: String) {
        let key = host.lowercased()
        guard let webView, tabBarScriptHosts.insert(key).inserted else { return }
        let script = WKUserScript(
            source: NativeTabBarDocument.script(host: key, height: currentTabBarHeight()),
            injectionTime: .atDocumentStart, forMainFrameOnly: true)
        webView.configuration.userContentController.addUserScript(script)
    }

    /// A new main-frame document started (any host).
    fileprivate func tabBarDocumentStarted() {
        documentGeneration += 1
        documentSentState = false
        pushedTabBarHeight = nil
        if let script = tabBarHeightScript() { webView?.evaluateJavaScript(script) }
        // A new document carries no attribute: set it again, now.
        if let script = NativeNavBarDocument.duoScript(isDuo: DuoDevice.current) { webView?.evaluateJavaScript(script) }
        pushedVerticalBar = nil
        syncNavBar()
        pushedDuoOpen = nil
        if let script = duoPostureScript() { webView?.evaluateJavaScript(script) }
    }

    /// The open/closed posture script when the posture changed, nil
    /// otherwise. A fold or unfold changes the window size, so this runs on
    /// layout and on size transitions. Nil on every device but the Duo.
    private func duoPostureScript() -> String? {
        guard DuoDevice.current else { return nil }
        let open = OrientationPolicy.isOpen(windowSize: view.window?.bounds.size ?? .zero)
        guard pushedDuoOpen != open, let script = NativeNavBarDocument.postureScript(isDuo: true, open: open) else { return nil }
        pushedDuoOpen = open
        return script
    }

    /// Task 01a20618 stage 2: a layout or size transition reaches the web as
    /// ONE script, `--native-tab-bar-height` first and then the posture
    /// (whose `burrowNativeDuoPosture` event the keyboard watcher and
    /// ChatDock re-evaluate on). Two separate evaluations could let the web
    /// render a frame with only half of the new state.
    private func syncLayoutToWeb() {
        guard let script = NativeTabBarDocument.layoutScript(height: tabBarHeightScript(), posture: duoPostureScript()) else { return }
        webView?.evaluateJavaScript(script)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        #if DEBUG
            geometryProbe?.willTransition(to: size)
        #endif
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.syncLayoutToWeb()
            #if DEBUG
                self?.geometryProbe?.didTransition()
            #endif
        }
    }

    /// didFinish: a document that has sent no state after the LiveView
    /// connect grace (sign-in, guest pages, pages with no rail) hides the bar.
    /// A document that does send one keeps it, with no hide/show blink.
    private func hideTabBarUnlessDocumentSendsState() {
        let generation = documentGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + NativeTabBarDocument.stateGrace) { [weak self] in
            guard let self, self.documentGeneration == generation, !self.documentSentState,
                self.tabBarState.visible || self.tabBarState.webSentState
            else { return }
            self.tabBarState.visible = false
            self.tabBarState.webSentState = false
            self.tabBarHost?.render(self.tabBarState)
            self.syncNavBar()
            #if DEBUG
                self.reportTabBarFixture()
            #endif
        }
    }

    /// Whether the bar is somewhere other than the bottom: the closed Duo's
    /// side strip, or the top of the open Duo at regular width.
    private var tabBarOffBottom: Bool {
        guard let bar = tabBarHost?.bar else { return false }
        if DuoLayout.verticalBarActive(for: self) { return true }
        guard duoShell != nil else { return false }
        return !DuoLayout.barAtBottom(barFrameInWindow: bar.convert(bar.bounds, to: nil), windowHeight: view.window?.bounds.height)
    }

    private func currentTabBarHeight() -> CGFloat {
        guard let bar = tabBarHost?.bar else { return 0 }
        return NativeTabBarFactory.bottomReservation(
            barHeight: bar.frame.height, safeAreaBottom: view.safeAreaInsets.bottom, verticalBar: tabBarOffBottom)
    }

    /// Keeps `--native-tab-bar-height` current on layout and rotation: the
    /// update script when the value changed, nil otherwise. See
    /// `NativeTabBarDocument.shouldPushHeight` for when a 0 is pushed.
    private func tabBarHeightScript() -> String? {
        let height = currentTabBarHeight()
        let laidOut = view.window != nil && !(tabBarHost?.bar.bounds.isEmpty ?? true)
        guard
            NativeTabBarDocument.shouldPushHeight(
                height, pushed: pushedTabBarHeight, barOffBottom: tabBarOffBottom, barLaidOut: laidOut)
        else { return nil }
        pushedTabBarHeight = height
        return NativeTabBarDocument.heightUpdate(height)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncLayoutToWeb()
        #if DEBUG
            geometryProbe?.layoutPass()
        #endif
    }

    #if DEBUG
        /// DEBUG only: `-BurrowTabBarFixture YES` loads the bundled
        /// `tabbar-fixture.html` (a fake web side) in place of an install,
        /// under the native tab bar. `-BurrowTabBarFixtureAppearance
        /// light|dark` pins the appearance for screenshots.
        private func startTabBarFixture() -> Bool {
            let defaults = UserDefaults.standard
            guard defaults.string(forKey: "BurrowTabBarFixture") != nil else { return false }
            switch defaults.string(forKey: "BurrowTabBarFixtureAppearance") {
            case "dark": view.window?.overrideUserInterfaceStyle = .dark
            case "light": view.window?.overrideUserInterfaceStyle = .light
            default: break
            }
            guard let base = bridge?.config.serverURL else { return true }
            view.layoutIfNeeded()
            addTabBarScript(host: base.host ?? "localhost")
            // instanceDescriptor selects the fixture before Capacitor bootstraps.
            // This method applies window-dependent appearance only.
            return true
        }

        /// The vertical bar edge as each level of the hierarchy reports it.
        var verticalBarDebug: String {
            guard #available(iOS 27.1, *) else { return "vbar=n/a" }
            let edges: [UIVerticalBarEdge: String] = [.unspecified: "unspecified", .leading: "leading", .trailing: "trailing"]
            func name(_ traits: UITraitCollection?) -> String { traits.map { edges[$0.verticalBarEdge] ?? "?" } ?? "nil" }
            return "vbar bridge=\(name(traitCollection)) shell=\(name(duoShell?.traitCollection)) window=\(name(view.window?.traitCollection)) "
                + "screen=\(name(view.window?.windowScene?.traitCollection))"
        }

        /// Appends `settled: <#ready text, or no ready line>; recovered=<n>;
        /// recreated=<bool>; page=<query, or none>` to the fixture. The UI
        /// tests wait on this line, not the h1: a committed document paints
        /// its h1 long before it finishes, and in run 50143721849 the h1 came
        /// from a document that recovery had already re-issued and then
        /// replaced.
        ///
        /// `page=` (task 01a28836) is the query of the URL that settled, read
        /// here rather than from the fixture's script, so an in-fixture
        /// navigation's stamp is told apart from the previous page's, which
        /// stays on screen until the new document commits. The fixture's
        /// query is `mode=` or `backdrop=` only; this runs for the DEBUG
        /// fixture alone, never for an install.
        private func stampFixtureSettled(recovered: Int, recreated: Bool) {
            let page = webView?.url?.query.flatMap { $0.isEmpty ? nil : $0 } ?? "none"
            let suffix = "; recovered=\(recovered); recreated=\(recreated); page=\(page)"
            let script = """
                (function () {
                  var ready = document.getElementById("ready");
                  var text = ready ? ready.textContent : "no ready line";
                  var line = document.createElement("p");
                  line.id = "settled";
                  line.textContent = "settled: " + text + "\(suffix)";
                  document.body.appendChild(line);
                  return text;
                })()
                """
            let url = WebLoadLog.describe(webView?.url)
            webView?.evaluateJavaScript(script) { result, error in
                let ready = result as? String ?? "none"
                WebLoadLog.event(
                    "fixture-settled url=\(url) ready=\(ready)\(suffix) error=\(error.map { WebLoadLog.describe($0) } ?? "none")")
            }
        }

        /// Hands the fixture page the probe of what the system drew.
        private func reportTabBarFixture() {
            guard UserDefaults.standard.string(forKey: "BurrowTabBarFixture") != nil, let host = tabBarHost, let root = webView else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                var report = NativeTabBarProbe.report(bar: host.bar, root: root)
                report["hosting"] = host.hosting
                let transition =
                    "requested=\(self?.tabBarState.shown.description ?? "unknown") hidden=\(host.bar.isHidden) animations=\(host.bar.layer.animationKeys() ?? []) model=\(host.bar.frame) presentation=\(String(describing: host.bar.layer.presentation()?.frame))"
                report["transition"] = transition + " " + (self?.verticalBarDebug ?? "")
                WebLoadLog.event("tabbar-transition report \(transition)")
                report["rendered"] = NativeTabBarProbe.rendered(bar: host.bar, keys: host.renderedKeys)
                if #available(iOS 18, *), let controller = host as? ControllerTabBarHost { report["selection"] = controller.selectionReport }
                guard let data = try? JSONSerialization.data(withJSONObject: report), let json = String(data: data, encoding: .utf8) else { return }
                self?.webView?.evaluateJavaScript("window.burrowFixtureNative && window.burrowFixtureNative(\(json))") { _, error in
                    WebLoadLog.event("tabbar-transition report-delivery error=\(error.map { WebLoadLog.describe($0) } ?? "none")")
                }
            }
        }
    #endif

    // MARK: Install lifecycle

    /// Loads an install. With a bearer in the Keychain the web view is
    /// signed in through `POST /api/app/handoff` (InstallLauncher); without
    /// one, or on a 401, sign in natively.
    func open(_ install: Install, at url: URL?) {
        dismissPicker()
        if currentInstall?.host != install.host {
            // Between installs: hide the old page until the new one loads.
            cover.isHidden = false
            webView?.stopLoading()
        }
        currentInstall = install
        session.opened()
        policy = NavigationPolicy(installHost: install.host)
        addTabBarScript(host: install.host)
        let switched = store.selectedHost != install.host
        store.select(install.host)
        store.confirmSelection()
        if switched { WidgetCountsRefresher.refresh(host: install.host) }
        wantedPage = url
        opener.open(install, at: url)
    }

    private func uncoverIfOnCurrentInstall(_ url: URL?) {
        guard cantReachHost == nil, let host = url?.host?.lowercased(), host == currentInstall?.host.lowercased() else { return }
        cover.isHidden = true
    }

    /// The app became active. Re-telling any install whose VoIP
    /// registration is missing or expired (`VoIPRegistrar.reregisterInterval`)
    /// is unconditional: whatever decides whether the call reopens must not
    /// gate it (task 01a28136).
    @discardableResult
    static func handleBecameActive(
        registrar: VoIPRegistrar = .shared, reopenCall: @MainActor () -> Void = { CallController.shared.reopen() }
    ) -> [Task<Void, Never>] {
        let posts = registrar.registerWithSignedInInstalls()
        reopenCall()
        return posts
    }

    /// The web "Log out": revoke the device and the session, forget the
    /// bearer, then run the web `/auth/logout` in the view. Its redirect to
    /// the identity provider's end-session page is not opened in Safari;
    /// the sign-out ends on the install picker.
    func signOut(of install: Install) {
        // The server drops this host's VoIP row with the session: the next
        // sign-in must post the credential again (task 01a28136).
        VoIPRegistrar.shared.forget(host: install.host)
        session.beginSignOut(host: install.host)
        opener.cancel()
        wantedPage = nil
        cover.isHidden = false
        IntentAppHooks.forget(host: install.host)
        NativeSignOut().run(host: install.host) { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.session.signingOutHost == install.host else { return }
                WidgetCountsRefresher.refresh(host: install.host)
                self.loadTraced(
                    URLRequest(url: install.baseURL.appendingPathComponent("auth/logout")), reason: "sign-out", recoverable: false)
            }
        }
    }

    private func finishSignOut() {
        session.finishSignOut()
        currentInstall = nil
        policy = nil
        presentPicker()
    }

    /// A main-frame server redirect. `POST /account/delete` ends with a
    /// redirect to `/auth/logout`. WebKit normally asks `handle(_:)` about it
    /// as well, but the App Review run saw the web view follow it on to the
    /// identity provider's end-session page instead of the install picker,
    /// so a redirect to the install's `/auth/logout` also signs out here.
    private func serverRedirected(to url: URL?) {
        guard loginProbeHost == nil, let policy, let install = currentInstall else { return }
        if WantedPage.next(nil, seen: url, host: install.host) != nil { opener.handoffRedeemed() }
        let decision = policy.decide(url: url, isMainFrame: true)
        switch session.redirectAction(for: decision, installHost: install.host) {
        case .signOut:
            WebLoadLog.event("server redirect to sign-out taken over")
            webView?.stopLoading()
            signOut(of: install)
        case .ignore:
            WebLoadLog.event("server redirect to sign-out ignored: a sign-in is in flight")
            webView?.stopLoading()
        default:
            break
        }
    }

    /// A widget's `burrow://open?host=…&path=…`: switch to that install
    /// (adding it if it was removed) and open the page.
    func open(_ link: DeepLink) {
        guard let install = store.add(host: link.host) else { return }
        open(install, at: link.destination)
    }

    func signIn(to install: Install, then url: URL?) {
        // WebLoadLog never carries a host (WebLoadTrace.swift), so the line
        // says only whether this is the install on screen.
        WebLoadLog.event("sign-in start current-install=\(install.host == currentInstall?.host) replacing=\(auth != nil)")
        // One sign-in sheet at a time: a second ASWebAuthenticationSession
        // over a live one does not present, and its callback never comes.
        auth?.cancel()
        let authSession = AuthSession(install: install) { [weak self] in
            self?.view.window ?? ASPresentationAnchor()
        }
        auth = authSession
        session.beginSignIn(host: install.host)
        authSession.start { [weak self, weak authSession] result in
            guard let self, let authSession, self.auth === authSession else {
                // A newer sign-in replaced this one (or the controller went
                // away); its outcome is dropped here.
                let outcome: String
                switch result {
                case .success: outcome = "success"
                case .failure(let error): outcome = AuthSession.Failure.logKind(error)
                }
                WebLoadLog.event("sign-in outcome dropped: replaced by a newer sign-in outcome=\(outcome)")
                return
            }
            self.auth = nil
            self.session.endSignIn()
            switch result {
            case .success(let handoff):
                WebLoadLog.event("sign-in outcome success")
                if let url, URLComponents(url: handoff, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "to" }) != true {
                    // This handoff lands on the start page; ask for one that
                    // lands on the page the person wanted.
                    self.opener.open(install, at: url)
                } else {
                    self.loadTraced(URLRequest(url: handoff), reason: "sign-in-handoff")
                }
                // A fresh bearer: tell this install where to ring.
                VoIPRegistrar.shared.registerWithSignedInInstalls()
            case .failure(let error):
                WebLoadLog.event("sign-in outcome \(AuthSession.Failure.logKind(error)); showing the picker")
                self.presentPicker()
            }
        }
    }

    func presentPicker() {
        // A picker whose presenter went away (it was stacked on a sign-in
        // sheet that closed) is no longer on screen; replace it rather than
        // keep a dead one whose Continue reaches nothing.
        if let host = pickerHost, host.presentingViewController == nil, !host.isBeingPresented {
            pickerHost = nil
        }
        guard pickerHost == nil else { return }
        let model = InstallPickerModel(store: store, refreshUnread: { UnreadReconciler.refreshAll() })
        let picker = InstallPickerView(model: model) { [weak self] install in
            self?.open(install, at: nil)
        }
        let host = UIHostingController(rootView: picker)
        host.modalPresentationStyle = .fullScreen
        host.view.backgroundColor = BurrowColor.surface.uiColor
        host.overrideUserInterfaceStyle = PageLook.interfaceStyle(for: PageLook.remembered)
        pickerHost = host
        Self.topPresenter(from: self).present(host, animated: currentInstall != nil)
    }

    /// The topmost controller that can present: never one on its way out.
    static func topPresenter(from root: UIViewController) -> UIViewController {
        var top = root
        while let next = top.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }

    private func dismissPicker() {
        guard let host = pickerHost else { return }
        pickerHost = nil
        host.dismiss(animated: true)
    }

    // MARK: Navigation policy

    /// Returns true when the navigation was taken over (cancelled).
    func handle(_ action: WKNavigationAction) -> Bool {
        if loginProbeHost != nil { return false }
        guard let policy, let install = currentInstall else { return false }
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        let decision = policy.decide(url: action.request.url, isMainFrame: isMainFrame, isNewWindow: action.targetFrame == nil)
        // During a sign-out the shell's own /auth/logout is allowed, and the
        // end-session redirect or a login request finishes it (ShellSession).
        switch session.action(for: decision, installHost: install.host) {
        case .finishSignOut:
            DispatchQueue.main.async { self.finishSignOut() }
            return true
        case .ignore:
            WebLoadLog.event("sign-out ignored: a sign-in to this install is in flight")
            return true
        case .allow:
            return false
        case .loadInMainView:
            loadTraced(action.request, reason: "new-window")
            return true
        case .openExternally:
            if let url = action.request.url {
                UIApplication.shared.open(url)
            }
            return true
        case .startNativeLogin:
            let inFlight = session.signingInHost == install.host
            WebLoadLog.event("startNativeLogin cancelled=\(WebLoadLog.describe(action.request.url)) sign-in-in-flight=\(inFlight)")
            DispatchQueue.main.async {
                guard self.session.signingInHost != install.host else { return }
                self.opener.signInRequested(install, page: self.wantedPage)
            }
            return true
        case .signOut:
            DispatchQueue.main.async { self.signOut(of: install) }
            return true
        }
    }

    // MARK: Pull to refresh, status bar

    private func webViewURLChanged(_ url: URL?) {
        #if DEBUG
            geometryProbe?.urlChanged(url)
        #endif
        annotateEntity(url)
        if let host = currentInstall?.host { wantedPage = WantedPage.next(wantedPage, seen: url, host: host) }
        CallController.shared.webPageChanged(url)
        guard let scrollView = webView?.scrollView else { return }
        let allowed = url.map { NavigationPolicy.allowsPullToRefresh(path: $0.path) } ?? false
        if allowed, scrollView.refreshControl == nil {
            scrollView.refreshControl = refresh
        } else if !allowed, scrollView.refreshControl != nil {
            refresh.endRefreshing()
            scrollView.refreshControl = nil
        }
    }

    /// On `/chat/<segment>` or `/tasks/<id>`, the current activity names
    /// that entity (iOS 18.2+), for Apple Intelligence's onscreen
    /// understanding. Anywhere else the activity is cleared.
    private func annotateEntity(_ url: URL?) {
        guard let host = currentInstall?.host, let activity = EntityActivity.activity(for: url, host: host) else {
            userActivity?.resignCurrent()
            userActivity = nil
            return
        }
        userActivity = activity
        activity.becomeCurrent()
        // A space or task the person opened is donated (ids and its name).
        if let event = EntityActivity.donationEvent(for: url, host: host) { Donations.shared.donate(event) }
    }

    @objc private func pullToRefresh() {
        webView?.reload()
    }

    /// The status bar sits over the web UI's top bar, so its style follows
    /// the web theme (the person can pick a theme in Burrow that differs from
    /// iOS). Without a readable theme it takes the look last remembered.
    private func syncStatusBarWithWebTheme() {
        webView?.evaluateJavaScript("document.documentElement.getAttribute('data-theme')") { [weak self] value, _ in
            guard let self else { return }
            let theme = value as? String
            let style: UIStatusBarStyle
            switch theme {
            case "dark": style = .lightContent
            case "light": style = .darkContent
            default: style = PageLook.remembered
            }
            guard style != self.webStatusBarStyle else { return }
            self.setStatusBarStyle(style)
        }
    }

    /// Capacitor's setter of the status bar style, and the one place the
    /// page's light or dark reaches native: from the sync above, and from the
    /// web on every theme change (`SystemBars.setStyle`, native_status_bar.js).
    /// Everything native around the page takes that look, not the phone's:
    /// the clock, the web view's ground, the app's own screens (the cover with
    /// "Can't reach", the picker), and the Duo's side strip. The look is
    /// remembered over a restart: `.default`, which Capacitor sets at start,
    /// brings it back, and means the phone's look only before any page.
    override func setStatusBarStyle(_ statusBarStyle: UIStatusBarStyle) {
        PageLook.remember(statusBarStyle)
        let style = statusBarStyle == .default ? PageLook.remembered : statusBarStyle
        super.setStatusBarStyle(style)
        webStatusBarStyle = style
        let look = PageLook.interfaceStyle(for: style)
        let surface = BurrowColor.surface.uiColor
        let ground = look == .unspecified ? surface : surface.resolvedColor(with: UITraitCollection(userInterfaceStyle: look))
        // Colours, not an interface style: the page reads the web view's
        // style (`prefers-color-scheme`) for "System".
        for view in [viewIfLoaded, webView, webView?.scrollView] { view?.backgroundColor = ground }
        cover.overrideUserInterfaceStyle = look
        pickerHost?.overrideUserInterfaceStyle = look
        refresh.overrideUserInterfaceStyle = look
        if #available(iOS 18, *) { (duoShell as? DuoShellController)?.setWebStyle(look) }
    }

    /// Capacitor reads the plist, whose iPhone list now carries landscape for
    /// the open Duo only (task 01a1fa7c stage 2): narrowed back here, as the
    /// app delegate does for the whole app.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        OrientationPolicy.mask(for: viewIfLoaded?.window)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        syncStatusBarWithWebTheme()
        #if DEBUG
            geometryProbe?.traitsChanged(traitCollection)
        #endif
    }
}

// MARK: The page's look

/// The light or dark the page last told the app, kept over a restart so the
/// app's own screens match it before any page has loaded.
enum PageLook {
    static let key = "BurrowPageLook"
    static var defaults = UserDefaults.standard

    /// `.default` (the phone's look) until a page has said one.
    static var remembered: UIStatusBarStyle {
        switch defaults.string(forKey: key) {
        case "dark": return .lightContent
        case "light": return .darkContent
        default: return .default
        }
    }

    static func remember(_ style: UIStatusBarStyle) {
        switch style {
        case .lightContent: defaults.set("dark", forKey: key)
        case .darkContent: defaults.set("light", forKey: key)
        default: break
        }
    }

    static func interfaceStyle(for style: UIStatusBarStyle) -> UIUserInterfaceStyle {
        switch style {
        case .lightContent: return .dark
        case .darkContent: return .light
        default: return .unspecified
        }
    }
}

// MARK: Native tab bar document contract (task 01a1557b)

/// The strings the web side matches (clients/ios/README.md, "Native tab bar").
enum NativeTabBarDocument {
    static let attribute = "data-native-tab-bar"
    static let heightVariable = "--native-tab-bar-height"
    static let tapEvent = "burrowNativeTab"
    static let messageName = "burrowNativeDocument"
    /// After didFinish, how long a new document has to send its first
    /// `tabBarState` (the LiveView connect) before the bar hides.
    static let stateGrace: TimeInterval = 2.5

    /// Runs at document start in every main frame: pings native that a new
    /// document began, then marks the page only when it is on `host`.
    static func script(host: String, height: CGFloat) -> String {
        let literal = (try? JSONSerialization.data(withJSONObject: [host])).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return """
            (function () {
              try { window.webkit.messageHandlers.\(messageName).postMessage(1); } catch (e) {}
              if (location.host.toLowerCase() !== \(literal)[0]) return;
              var root = document.documentElement;
              root.setAttribute("\(attribute)", "");
              root.style.setProperty("\(heightVariable)", "\(Int(height))px");
            })();
            """
    }

    /// Whether `tabBarHeightScript` sends `height`. A change is pushed when it
    /// is non-zero, when the bar is off the bottom (the Duo's side strip or
    /// top bar), or when the bar is laid out: a 0 before the bar's first
    /// layout means "not measured yet" and is skipped. Without the laid-out
    /// case a bottom bar that sits wholly in the safe area (the Duo shell's
    /// bar, whose height the safe area already includes) could never clear a
    /// stale non-zero value: the open Duo kept 868px after a landscape to
    /// portrait turn and the chat padded itself past its last message until
    /// a force quit (task 01a20618, measured on the device).
    static func shouldPushHeight(_ height: CGFloat, pushed: CGFloat?, barOffBottom: Bool, barLaidOut: Bool) -> Bool {
        guard height != pushed else { return false }
        return height > 0 || barOffBottom || barLaidOut
    }

    /// One script for a layout pass: the height update before the posture,
    /// so a listener of the posture event already reads the new height. Nil
    /// when neither changed.
    static func layoutScript(height: String?, posture: String?) -> String? {
        let parts = [height, posture].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Updates the variable on a page that carries the attribute.
    static func heightUpdate(_ height: CGFloat) -> String {
        """
        (function (root) {
          if (root && root.hasAttribute("\(attribute)")) root.style.setProperty("\(heightVariable)", "\(Int(height))px");
        })(document.documentElement);
        """
    }
}

/// Holds the shell weakly, so the user content controller does not retain it.
@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var shell: BurrowBridgeViewController?

    init(_ shell: BurrowBridgeViewController) { self.shell = shell }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        shell?.tabBarDocumentStarted()
    }
}
