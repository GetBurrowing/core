package com.koboai.burrow

import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.res.Configuration
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.view.View
import android.view.ViewGroup
import android.widget.Toast
import androidx.activity.OnBackPressedCallback
import androidx.activity.enableEdgeToEdge
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.net.toUri
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.core.view.WindowCompat
import com.getcapacitor.BridgeActivity
import com.koboai.burrow.push.BurrowPush
import com.koboai.burrow.push.NotificationPresenter
import com.koboai.burrow.push.PushPayload
import com.koboai.burrow.shortcuts.ConversationShortcuts
import com.koboai.burrow.voice.BurrowVoicePlugin
import com.koboai.burrow.widgets.BriefingRepository
import com.koboai.burrow.widgets.CountsRepository
import com.koboai.burrow.widgets.WidgetRefresh
import kotlinx.coroutines.runBlocking
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * The shell: Capacitor's bridge around the selected install's web UI.
 * Mirrors iOS `BurrowBridgeViewController`.
 *
 * - edge to edge: the WebView draws under transparent system bars and the
 *   web UI pads itself with `env(safe-area-inset-*)` (`viewport-fit=cover`
 *   in root.html.heex). Capacitor 8's SystemBars plugin passes the insets
 *   through to the page on WebView 140+, and on older WebViews pads the
 *   WebView natively instead (README, "System bars");
 * - the status bar icons follow the web UI's `data-theme`;
 * - the install host stays in the view, every other host opens in the
 *   browser ([NavigationPolicy] through [BurrowWebViewClient]);
 * - back walks the WebView's history, then falls through to the system's
 *   predictive back-to-home.
 */
class MainActivity :
    BridgeActivity(),
    LaunchRouter.Shell,
    LoadErrorShell {
    private lateinit var store: InstallStore
    private lateinit var pickerReturn: PickerReturn
    private lateinit var tokens: KeystoreTokenStore
    private lateinit var client: AppApiClient
    private lateinit var exposure: NativeBridgeExposure

    private val io: ExecutorService = Executors.newSingleThreadExecutor()

    // Its own thread: a slow install's counts must not hold up a handoff on [io].
    private val reconcile: ExecutorService = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    private var currentInstall: Install? = null

    /** The install in the WebView, for the plugin (push registers there). */
    val currentHost: String? get() = currentInstall?.host
    private var policy: NavigationPolicy? = null
    private var auth: AuthSession? = null
    private var authTabShown = false

    /** The page the running sign-in should end on; null for the start page. */
    private var signInDestination: String? = null

    /** The page to return to after the WebView had to be signed in again. */
    private var wantedPage: String? = null
    private lateinit var opener: InstallOpener
    private var cantReachView: CantReachView? = null
    private var signingOutHost: String? = null
    private var clearHistoryOnFinish = false
    private var started = false
    private var pendingIntent: Intent? = null
    private val router = LaunchRouter(this)

    private var picker: InstallPickerView? = null
    private val loadError = WebLoadError()
    private var loadErrorView: WebLoadErrorView? = null
    private lateinit var cover: View
    private lateinit var back: OnBackPressedCallback

    override fun onCreate(savedInstanceState: Bundle?) {
        installSplashScreen()
        store = BurrowPush.installs(this)
        pickerReturn = PickerReturn(store)
        tokens = KeystoreTokenStore(SharedPreferencesStore(this, KeystoreTokenStore.PREFS_FILE), AndroidKeyStoreCipher())
        client = AppApiClient(tokens)
        opener = makeOpener()
        registerPlugin(BurrowNativePlugin::class.java)
        // The Voice tab's on-device speech (task 01a21e4a); exposed by NativeBridgeExposure.PLUGIN_IDS.
        registerPlugin(BurrowVoicePlugin::class.java)
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        exposure = NativeBridgeExposure(bridge)
        bridge.setWebViewClient(BurrowWebViewClient(bridge, this))
        bridge.webView.settings.setSupportMultipleWindows(true)
        bridge.webView.webChromeClient = BurrowWebChromeClient(bridge, this)
        val surface = ContextCompat.getColor(this, R.color.burrow_surface)
        bridge.webView.setBackgroundColor(surface)

        // Hides the WebView while it is between installs, so one install's
        // page never shows under another's sign-in.
        cover = View(this).apply { setBackgroundColor(surface) }
        (bridge.webView.parent as ViewGroup).addView(cover, ViewGroup.LayoutParams(MATCH, MATCH))
        cover.visibility = View.GONE

        back =
            object : OnBackPressedCallback(false) {
                override fun handleOnBackPressed() {
                    goBack()
                }
            }
        onBackPressedDispatcher.addCallback(this, back)

        started = true
        ensureNotificationChannels()
        WidgetRefresh.schedule(this)
        val launchIntent = pendingIntent ?: intent
        pendingIntent = null
        if (showErrorAfterRecreate) {
            // A second renderer loss in a row: show the error instead of
            // loading again (WebLoadError.renderLost), so a page that kills
            // the renderer never loops.
            showErrorAfterRecreate = false
            showLoadError(RetryAction.Relaunch)
            return
        }
        router.onLaunch(launchIntent, restored = savedInstanceState != null)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (!started) {
            // BridgeActivity.load() replays the launch intent from inside
            // onCreate, before this activity is set up.
            pendingIntent = intent
            return
        }
        router.onNewIntent(intent)
    }

    /** The login callback's code, for the sign-in this activity started. */
    override fun completeSignIn(code: String) {
        val session = auth
        auth = null
        authTabShown = false
        if (session == null || session.install.host != currentInstall?.host) {
            presentPicker()
            return
        }
        val deviceName = deviceName()
        val installId = store.appInstallId
        io.execute {
            val handoff =
                try {
                    session.complete(code, client, tokens, installId, deviceName)
                } catch (_: ApiException) {
                    null
                }
            main.post {
                if (currentInstall?.host != session.install.host) return@post
                if (handoff != null) {
                    val destination = signInDestination
                    if (destination != null && handoff.toUri().getQueryParameter("to") == null) {
                        // This handoff lands on the start page; ask for one
                        // that lands on the page the person wanted.
                        opener.open(session.install, destination)
                    } else {
                        bridge.webView.loadUrl(handoff)
                    }
                    // Signed in: the widgets can go live.
                    WidgetRefresh.now(this)
                } else {
                    signInFailed()
                }
            }
        }
    }

    override fun onPause() {
        super.onPause()
        if (auth != null) authTabShown = true
        BurrowPush.unreadChanged = null
    }

    override fun onResume() {
        super.onResume()
        // Every open re-reads each install's counts ONCE (ResumeRefresh):
        // the unread badges and the widgets' cache come from the same
        // answer, so a notification cleared without opening the app cannot
        // leave a stale badge and no install is asked twice. Not an
        // intent action: it never goes through LaunchRouter, so a restore
        // after process death (LaunchRouter.onLaunch(restored = true)) runs
        // it without replaying a one-shot Open.
        BurrowPush.unreadChanged = ::installBadgesChanged
        reconcileUnread()
        // Back from the Custom Tab without a callback: the person closed it.
        if (auth != null && authTabShown) {
            auth = null
            authTabShown = false
            abandonInstall()
        }
        if (started) opener.retryNow()
    }

    override fun onDestroy() {
        if (::opener.isInitialized) opener.cancel()
        io.shutdown()
        reconcile.shutdown()
        super.onDestroy()
    }

    // Per-install unread

    private fun reconcileUnread() {
        if (!started) return
        val app = applicationContext
        val selected = store.selectedHost
        reconcile.execute {
            val hosts = BurrowPush.signedInHosts(app)
            val outcome = if (hosts.isEmpty()) null else BurrowPush.resumeRefresh(app).run(hosts, selected)
            // Re-render only: the counts above are the widgets' refresh.
            WidgetRefresh.renderNow(app, outcome?.widgetCounts?.fetchedAtMillis)
            if (outcome != null) main.post { installBadgesChanged() }
        }
    }

    /** The counts may have changed: the page's switcher dot re-queries, an open picker redraws. */
    private fun installBadgesChanged() {
        if (!started || isDestroyed) return
        bridge?.triggerWindowJSEvent(BurrowNativePlugin.BADGES_EVENT)
        picker?.refreshUnread()
    }

    // Notifications

    /**
     * A notification's Open (or tap): switch to its install if that is not
     * the one showing, then load `https://<install_host><url>` after the
     * handoff. The path was guarded when the notification was built
     * ([com.koboai.burrow.push.PushPayload.safePath]) and is guarded again
     * here, since an intent is input. An install that is no longer on this
     * phone just brings the app forward.
     */
    override fun openFromNotification(intent: Intent): Boolean {
        if (intent.action != NotificationPresenter.ACTION_OPEN) return false
        val path = PushPayload.safePath(intent.getStringExtra(NotificationPresenter.EXTRA_PATH))
        val host = intent.getStringExtra(NotificationPresenter.EXTRA_HOST)?.let { InstallStore.normalizeHost(it) }
        intent.getStringExtra(NotificationPresenter.EXTRA_TAG)?.let { tag ->
            NotificationManagerCompat.from(this).cancel(tag, NotificationPresenter.NOTIFICATION_ID)
        }
        // Consumed: a recreated activity must not replay it.
        intent.action = null
        openInstallAt(host, path)
        return true
    }

    /** A conversation shortcut: the same switch-and-load as a notification's Open. */
    override fun openConversation(
        host: String?,
        path: String,
    ) {
        openInstallAt(host, PushPayload.safePath(path))
    }

    /**
     * Shows [path] on [host]'s install, switching to it first when another
     * is showing. An install that is no longer on this phone just brings the
     * app forward.
     */
    private fun openInstallAt(
        host: String?,
        path: String,
    ) {
        val install = host?.let { h -> store.installs.firstOrNull { it.host == h } }
        when {
            install == null -> if (currentInstall == null) startWithSelection()
            install.host == currentInstall?.host && picker == null -> openPage(install, "https://${install.host}$path")
            else -> {
                val banner = SwitchBanner.shouldShow(currentInstall?.host, install.host)
                open(install, "https://${install.host}$path")
                if (banner) SwitchBanner.show(bridge.webView.parent as ViewGroup, getString(R.string.switched_to, install.displayName))
            }
        }
    }

    override fun startWithSelection() {
        if (store.hasConfirmedSelection && store.selectedInstall != null) open(store.selectedInstall!!, null) else presentPicker()
    }

    /** Mentions and Approvals for every signed-in install (first launch, and each launch after). */
    private fun ensureNotificationChannels() {
        val app = applicationContext
        io.execute { BurrowPush.ensureChannels(app) }
    }

    // Install lifecycle

    /**
     * Loads an install. With a bearer the WebView is signed in through
     * `POST /api/app/handoff` ([InstallLauncher]); without one, or on a 401,
     * the native sign-in runs.
     */
    fun open(
        install: Install,
        destination: String?,
    ) {
        dismissPicker()
        dismissLoadError()
        if (currentInstall?.host != install.host) {
            cover.visibility = View.VISIBLE
            bridge.webView.stopLoading()
            clearHistoryOnFinish = true
        }
        currentInstall = install
        signingOutHost = null
        pickerReturn.clear()
        policy = NavigationPolicy(install.host)
        exposure.expose(install.host)
        store.select(install.host)
        store.confirmSelection()
        wantedPage = destination
        opener.open(install, destination)
    }

    /** A page of the install that is showing, open or still being opened. */
    private fun openPage(
        install: Install,
        url: String,
    ) {
        wantedPage = url
        // Can't be reached, with a sign-in over it: not the bare page either.
        if (cantReachView != null) opener.open(install, url) else opener.openPage(install, url)
    }

    private fun makeOpener(): InstallOpener {
        val launcher = InstallLauncher(client, tokens, ::removeShortcuts)
        return InstallOpener(
            start = { install, destination, answer ->
                io.execute {
                    val step = launcher.start(install, destination)
                    main.post { answer(step) }
                }
            },
            schedule = { delay, block -> main.postDelayed(block, delay) },
            now = SystemClock::elapsedRealtime,
            shell =
                object : InstallOpener.Shell {
                    override fun load(url: String) = bridge.webView.loadUrl(url)

                    override fun signIn(
                        install: Install,
                        destination: String?,
                    ) {
                        removeCantReach()
                        this@MainActivity.signIn(install, destination)
                    }

                    override fun cantReach(install: Install) = showCantReach(install)
                },
        )
    }

    /** The one-time URL was refused or never loaded: never show that page. */
    private fun handoffDidNotLoad() {
        cover.visibility = View.VISIBLE
        val install = currentInstall ?: return
        if (!opener.handoffFailed()) opener.open(install, wantedPage)
    }

    /**
     * The picker's "can't reach" screen over the WebView, while the opener
     * keeps trying. The bearer stays: only "Sign in again" asks to sign in.
     */
    private fun showCantReach(install: Install) {
        if (cantReachView != null) return
        dismissLoadError()
        val view =
            CantReachView(
                this,
                install.host,
                tryAgain = { opener.retryNow() },
                chooseAnother = {
                    opener.cancel()
                    presentPicker()
                },
                signInAgain = {
                    opener.cancel()
                    signIn(install, wantedPage)
                },
            )
        (bridge.webView.parent as ViewGroup).addView(view, ViewGroup.LayoutParams(MATCH, MATCH))
        cantReachView = view
        // The picker (Switch install) stays above it.
        picker?.bringToFront()
        updateBackState()
    }

    private fun removeCantReach() {
        val view = cantReachView ?: return
        (view.parent as? ViewGroup)?.removeView(view)
        cantReachView = null
    }

    private fun signIn(
        install: Install,
        destination: String?,
    ) {
        signInDestination = destination
        val session = AuthSession(install)
        auth = session
        authTabShown = false
        try {
            session.launch(this)
        } catch (_: ActivityNotFoundException) {
            auth = null
            signInFailed()
        }
    }

    private fun signInFailed() {
        Toast.makeText(this, R.string.sign_in_failed, Toast.LENGTH_LONG).show()
        abandonInstall()
    }

    /**
     * A sign-in that did not finish: nothing of the install is in the
     * WebView, so the picker is the only screen (back does not dismiss it
     * onto an empty page).
     */
    private fun abandonInstall() {
        opener.cancel()
        removeCantReach()
        wantedPage = null
        currentInstall = null
        policy = null
        presentPicker()
    }

    /**
     * The web "Log out": revoke the device and the session, forget the
     * bearer, then run the web `/auth/logout` in the view so the web cookie
     * goes too. Its redirect to the identity provider is not opened in the
     * browser; the sign-out ends on the install picker.
     */
    private fun signOut(install: Install) {
        signingOutHost = install.host
        opener.cancel()
        removeCantReach()
        wantedPage = null
        cover.visibility = View.VISIBLE
        val pushKeys = BurrowPush.pushKeys(applicationContext)
        val signOut = NativeSignOut(client, tokens, store.appInstallId, pushKeys::remove, ::removeShortcuts)
        io.execute {
            signOut.run(install.host)
            // The old account's counts must not show under the next sign-in.
            runBlocking {
                CountsRepository.forContext(applicationContext).forget(install.host)
                BriefingRepository.forContext(applicationContext).forget(install.host)
            }
            WidgetRefresh.now(applicationContext)
            main.post {
                if (signingOutHost != install.host) return@post
                bridge.webView.loadUrl("https://${install.host}/auth/logout")
            }
        }
    }

    private fun finishSignOut() {
        signingOutHost = null
        currentInstall = null
        policy = null
        presentPicker()
    }

    /**
     * The launcher's "Switch install": the picker, remembering the current
     * install so back returns to it with its selection intact.
     */
    override fun presentSwitchPicker() {
        pickerReturn.onPresent(switching = true)
        presentPicker()
    }

    override fun presentPicker() {
        pickerReturn.onPresent(switching = false)
        picker?.let {
            it.reload()
            return
        }
        val view =
            InstallPickerView(this, store, ::removeShortcuts, { BurrowPush.unread(applicationContext).entries() }) { install ->
                open(install, null)
            }
        (bridge.webView.parent as ViewGroup).addView(view, ViewGroup.LayoutParams(MATCH, MATCH))
        picker = view
        view.reload()
        updateBackState()
    }

    private fun dismissPicker() {
        val view = picker ?: return
        (view.parent as? ViewGroup)?.removeView(view)
        picker = null
        pickerReturn.clear()
        updateBackState()
    }

    // Navigation policy

    /**
     * True when the navigation was taken over (cancelled), false to let it
     * load, null to leave it to Capacitor (no install open: the bundled page).
     */
    fun handleNavigation(
        url: String,
        isMainFrame: Boolean,
        isNewWindow: Boolean = false,
    ): Boolean? {
        val policy = policy ?: return null
        val install = currentInstall ?: return null
        val decision = policy.decide(url, isMainFrame, isNewWindow)
        if (isMainFrame && WantedPage.isPage(url, install.host)) opener.handoffRedeemed()
        if (signingOutHost == install.host) {
            return when (decision) {
                // The shell's own load of /auth/logout, after NativeSignOut.
                NavigationDecision.SIGN_OUT, NavigationDecision.ALLOW -> false
                NavigationDecision.LOAD_IN_MAIN_VIEW -> {
                    bridge.webView.loadUrl(url)
                    true
                }
                // The end-session redirect, or the signed-out install asking
                // for a login: the sign-out is done.
                else -> {
                    main.post { finishSignOut() }
                    true
                }
            }
        }
        return when (decision) {
            NavigationDecision.ALLOW -> false
            NavigationDecision.LOAD_IN_MAIN_VIEW -> {
                bridge.webView.loadUrl(url)
                true
            }
            NavigationDecision.BLOCK -> true
            NavigationDecision.OPEN_EXTERNALLY -> {
                openExternally(url)
                true
            }
            NavigationDecision.START_NATIVE_LOGIN -> {
                main.post { if (auth == null) opener.signInRequested(install, wantedPage) }
                true
            }
            NavigationDecision.SIGN_OUT -> {
                main.post { signOut(install) }
                true
            }
        }
    }

    private fun openExternally(url: String) {
        try {
            startActivity(Intent(Intent.ACTION_VIEW, url.toUri()).addCategory(Intent.CATEGORY_BROWSABLE))
        } catch (_: ActivityNotFoundException) {
            // Nothing handles it; stay put.
        }
    }

    fun pageFinished(url: String?) {
        if (loadError.finished(url, currentInstall?.host)) removeLoadErrorView()
        if (loadError.showing != null) {
            // WebView's own error page finishing: the native view stays on top.
            updateBackState()
            return
        }
        if (WebLoadError.isHandoff(url, currentInstall?.host)) return
        if (WantedPage.isPage(url, currentInstall?.host)) {
            opener.pageFinished()
            removeCantReach()
        }
        val host = url?.toUri()?.host?.lowercase()
        if (host != null && host == currentInstall?.host?.lowercase()) {
            renderLosses = 0
            cover.visibility = View.GONE
            if (clearHistoryOnFinish) {
                // Back must not walk into the bundled page or another install.
                clearHistoryOnFinish = false
                bridge.webView.clearHistory()
            }
            syncStatusBarWithWebTheme()
        }
        updateBackState()
    }

    // Load errors

    /** `onReceivedError`: the native error view for a failed main-frame load of the install. */
    fun loadFailed(
        url: String?,
        isMainFrame: Boolean,
        errorCode: Int,
    ) {
        if (isMainFrame && WebLoadError.isHandoff(url, currentInstall?.host)) {
            handoffDidNotLoad()
            return
        }
        val action = loadError.failed(url, isMainFrame, currentInstall?.host, errorCode) ?: return
        showLoadError(action)
    }

    /** `onReceivedHttpError`: an error answer to the one-time URL is asked for again. */
    fun answeredWithError(
        url: String?,
        isMainFrame: Boolean,
    ) {
        if (isMainFrame && WebLoadError.isHandoff(url, currentInstall?.host)) handoffDidNotLoad()
    }

    /** The WebView moved to [url] (a load, or the web UI's own navigation). */
    fun pageSeen(url: String?) {
        wantedPage = WantedPage.next(wantedPage, url, currentInstall?.host)
    }

    /**
     * `onRenderProcessGone`: the WebView is dead and must not be touched
     * again, so the activity is recreated with a new one. The first loss
     * reloads the install; a second before any page finishes shows the
     * error view instead ([WebLoadError.renderLost]).
     */
    fun renderProcessGone() {
        if (WebLoadError.renderLost(renderLosses) == RenderLossStep.RECREATE_AND_SHOW_ERROR) {
            showErrorAfterRecreate = true
        }
        renderLosses += 1
        recreate()
    }

    private fun showLoadError(action: RetryAction) {
        removeLoadErrorView()
        val view = WebLoadErrorView(this, action, this)
        (bridge.webView.parent as ViewGroup).addView(view, ViewGroup.LayoutParams(MATCH, MATCH))
        loadErrorView = view
        // The picker (Switch install) stays above the error view.
        picker?.bringToFront()
        updateBackState()
    }

    private fun removeLoadErrorView() {
        val view = loadErrorView ?: return
        (view.parent as? ViewGroup)?.removeView(view)
        loadErrorView = null
    }

    /** A new attempt (Retry, a switch, another install): the error view goes. */
    private fun dismissLoadError() {
        loadError.retrying()
        removeLoadErrorView()
    }

    override fun reloadFailed(url: String) {
        dismissLoadError()
        cover.visibility = View.VISIBLE
        bridge.webView.loadUrl(url)
    }

    override fun relaunch() {
        dismissLoadError()
        val install = currentInstall
        if (install == null) {
            startWithSelection()
        } else {
            cover.visibility = View.VISIBLE
            opener.open(install, wantedPage)
        }
    }

    override fun finishFailedSignOut() {
        dismissLoadError()
        finishSignOut()
    }

    // Back

    fun updateBackState() {
        if (!::back.isInitialized) return
        val picker = picker
        back.isEnabled =
            if (picker != null) {
                pickerReturn.decide(picker.hasSubScreen, currentInstall?.host) != PickerBack.SYSTEM
            } else {
                bridge.webView.canGoBack()
            }
    }

    private fun goBack() {
        val picker = picker
        if (picker != null) {
            when (pickerReturn.decide(picker.hasSubScreen, currentInstall?.host)) {
                PickerBack.CLOSE_SUB_SCREEN -> picker.handleBack()
                PickerBack.DISMISS_TO_CURRENT -> {
                    // A row tap selected another install; it was not picked.
                    pickerReturn.restoreSelection()
                    dismissPicker()
                    // "Choose another install" had ended the retries.
                    if (cantReachView != null) currentInstall?.let { opener.open(it, wantedPage) }
                }
                PickerBack.OPEN_RESTORED -> pickerReturn.restoreSelection()?.let { open(it, null) }
                PickerBack.SYSTEM -> Unit
            }
        } else if (bridge.webView.canGoBack()) {
            bridge.webView.goBack()
        }
        updateBackState()
    }

    // Status bar

    /**
     * The status bar sits over the web UI's top bar, so its icons follow
     * the web theme (a person can pick a theme that differs from Android's).
     * Without a readable theme they follow the system.
     */
    private fun syncStatusBarWithWebTheme() {
        bridge.webView.evaluateJavascript("document.documentElement.getAttribute('data-theme')") { value ->
            val dark =
                when (value?.trim('"')) {
                    "dark" -> true
                    "light" -> false
                    else -> (resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
                }
            WindowCompat.getInsetsController(window, window.decorView).isAppearanceLightStatusBars = !dark
        }
    }

    /** One install's conversation shortcuts, after its sign-out, revocation or removal. */
    private fun removeShortcuts(host: String) {
        ConversationShortcuts.forContext(applicationContext).removeForHost(host)
    }

    private fun deviceName(): String = Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL

    companion object {
        private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT

        /**
         * Renderer losses since a page of the install last finished. In the
         * process, not the activity: [renderProcessGone] recreates the activity.
         */
        private var renderLosses = 0
        private var showErrorAfterRecreate = false
    }
}
