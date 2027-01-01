package com.koboai.burrow

import java.net.URI

/** What the shell does next to put a signed-in install in the WebView. */
sealed class LaunchStep {
    /** Load this URL (a one-time handoff URL, or the page itself). */
    data class Load(
        val url: String,
    ) : LaunchStep() {
        // A handoff URL carries a one-time code in its query.
        override fun toString(): String = "Load(<url>)"
    }

    /** No usable bearer: run the native Custom Tab sign-in. */
    object SignIn : LaunchStep() {
        override fun toString(): String = "SignIn"
    }

    /**
     * The install did not answer the way it should: offline, a timeout, a
     * 5xx. The bearer is still good as far as anyone knows, so it stays and
     * nobody is asked to sign in; [InstallOpener] tries again.
     */
    object CantReach : LaunchStep() {
        override fun toString(): String = "CantReach"
    }
}

/**
 * Opens an install on its stored bearer instead of a new sign-in. Mirrors
 * iOS `InstallLauncher`.
 *
 * The install's `_platform_session` cookie has no max_age. Chromium's Android
 * WebView keeps such a cookie on disk and restores it (its CookieManager sets
 * `restore_old_session_cookies` and `persist_session_cookies`), so unlike on
 * iOS it may well survive the app process. Nothing here counts on that: on a
 * cold start or an install switch, `POST /api/app/handoff` with the bearer
 * returns a one-time URL that signs the WebView in, so there is no passkey
 * ceremony per cold start. ONLY a 401 means the bearer was revoked: it is
 * removed and the native sign-in runs. Any other failure is
 * [LaunchStep.CantReach] and the bearer stays (task 01a2acb1): loading the
 * page without a cookie sent a signed-in person to the sign-in window.
 *
 * Blocks: run off the main thread.
 */
class InstallLauncher(
    private val client: AppApiClient,
    private val tokens: MutableTokenStore,
    /** Removes the host's conversation shortcuts (ConversationShortcuts.removeForHost). */
    private val removeShortcuts: (String) -> Unit,
) {
    fun start(
        install: Install,
        destination: String?,
    ): LaunchStep {
        if (!client.isSignedIn(install.host)) return LaunchStep.SignIn
        return try {
            LaunchStep.Load(client.handoff(install.host, localPath(destination, install.host)))
        } catch (e: ApiException) {
            if (e.kind == ApiException.Kind.STATUS && e.status == 401) {
                tokens.remove(install.host)
                // Revoked: that account's conversations leave the launcher and share sheet.
                removeShortcuts(install.host)
                LaunchStep.SignIn
            } else {
                LaunchStep.CantReach
            }
        }
    }

    companion object {
        /** The path (and query) of [url] when it is on [host]; null for the root or anything else. */
        fun localPath(
            url: String?,
            host: String,
        ): String? {
            if (url == null) return null
            val uri =
                try {
                    URI(url)
                } catch (_: Exception) {
                    return null
                }
            if (!host.equals(uri.host, ignoreCase = true)) return null
            val path = uri.rawPath.orEmpty().ifEmpty { "/" }
            val local = uri.rawQuery?.let { "$path?$it" } ?: path
            return if (local == "/") null else local
        }
    }
}

/**
 * Opens an install and keeps at it while the install can't be reached (task
 * 01a2acb1): the same page is asked for again with growing pauses, until it
 * opens, the server says 401, or something else is opened. The first failure
 * is quiet when it came quickly, so one lost request shows nothing. Mirrors
 * iOS `InstallOpener`.
 *
 * Main thread only: [start] must answer there. The clock and the timer are
 * passed in for the tests.
 */
class InstallOpener(
    private val start: (Install, String?, (LaunchStep) -> Unit) -> Unit,
    private val schedule: (Long, () -> Unit) -> Unit,
    private val now: () -> Long,
    private val shell: Shell,
) {
    interface Shell {
        /** Load this URL in the WebView. */
        fun load(url: String)

        /** The bearer is not valid (401), or there is none. */
        fun signIn(
            install: Install,
            destination: String?,
        )

        /** Show that the install can't be reached. May be called again. */
        fun cantReach(install: Install)
    }

    private class Target(
        val install: Install,
        val destination: String?,
    )

    /** What is being opened, until a page of the install has finished. */
    private var target: Target? = null
    private var failures = 0
    private var asking = false

    /** The one-time URL was handed to the WebView and no page finished yet. */
    private var loading = false

    /** The install redeemed the one-time URL and is redirecting to the page. */
    private var redeemed = false

    /** Invalidates the answer and the timer of every earlier try. */
    private var turn = 0

    fun open(
        install: Install,
        destination: String?,
    ) {
        target = Target(install, destination)
        failures = 0
        ask()
    }

    /**
     * Another page of the install that is showing (a notification, a
     * conversation shortcut). While the install is still being opened that
     * page becomes what is opened: loaded on its own it would be replaced a
     * moment later by the one-time URL already on its way. That is every tap
     * after Android ended the process in the background: the restored
     * activity opens the start page, then gets the notification.
     */
    fun openPage(
        install: Install,
        url: String,
    ) {
        if (target != null) open(install, url) else shell.load(url)
    }

    /**
     * "Try again", or the app came back to the front: do not wait for the
     * pause to end. Does nothing while a try is running or none is needed.
     */
    fun retryNow() {
        if (target == null || asking || loading) return
        ask()
    }

    /** Something else took over (the picker, a sign-in, a sign-out). */
    fun cancel() {
        turn += 1
        target = null
        asking = false
        loading = false
    }

    /**
     * The one-time URL itself did not load, or was answered with an error:
     * ask for a fresh one. False when nothing was being opened.
     */
    fun handoffFailed(): Boolean {
        if (target == null || !loading) return false
        loading = false
        failed(0)
        return true
    }

    /** The WebView was redirected on from the one-time URL. */
    fun handoffRedeemed() {
        if (loading) redeemed = true
    }

    /** A page of the install finished loading: the WebView is signed in. */
    fun pageFinished() {
        if (loading) cancel()
    }

    /**
     * The WebView was sent to `/auth/login`: its cookie is gone, so open
     * [page] again. When that already is the answer to a handoff, the page
     * asked for may be one that never lets this person in: try the start
     * page, and only if that is refused too, sign in.
     */
    fun signInRequested(
        install: Install,
        page: String?,
    ) {
        val target = target
        if (target == null || target.install.host != install.host) {
            open(install, page)
            return
        }
        // A try is under way or waits for its turn; or the page on its way
        // out asks, before the new one has a cookie.
        if (!loading || !redeemed) return
        if (target.destination != null) {
            open(install, null)
        } else {
            cancel()
            shell.signIn(install, null)
        }
    }

    private fun ask() {
        val target = target ?: return
        turn += 1
        val turn = turn
        val began = now()
        asking = true
        loading = false
        start(target.install, target.destination) { step ->
            if (this.turn != turn) return@start
            asking = false
            when (step) {
                is LaunchStep.Load -> {
                    loading = true
                    redeemed = false
                    shell.load(step.url)
                }
                LaunchStep.SignIn -> {
                    cancel()
                    shell.signIn(target.install, target.destination)
                }
                LaunchStep.CantReach -> failed(now() - began)
            }
        }
    }

    private fun failed(afterMillis: Long) {
        val target = target ?: return
        failures += 1
        turn += 1
        val turn = turn
        if (failures > 1 || afterMillis >= SLOW_MS) shell.cantReach(target.install)
        schedule(PAUSES_MS[minOf(failures, PAUSES_MS.size) - 1]) { if (this.turn == turn) ask() }
    }

    companion object {
        /** Milliseconds before try 2, 3, 4...; the last entry repeats. */
        val PAUSES_MS = listOf(1_000L, 2_000L, 4_000L, 8_000L, 15_000L, 30_000L)

        /** A try that took this long without an answer says so at once. */
        const val SLOW_MS = 3_000L
    }
}

/**
 * The page to come back to when the WebView has to be signed in again: the
 * last page of the install it showed or was on its way to.
 */
object WantedPage {
    fun next(
        current: String?,
        seen: String?,
        host: String?,
    ): String? = if (isPage(seen, host)) seen else current

    /** A page of [host]'s install, not a step of signing in or out. */
    fun isPage(
        url: String?,
        host: String?,
    ): Boolean {
        if (url == null || host == null) return false
        val uri =
            try {
                URI(url)
            } catch (_: Exception) {
                return false
            }
        return uri.scheme == "https" && host.equals(uri.host, ignoreCase = true) && !uri.path.orEmpty().startsWith("/auth/")
    }
}

/**
 * Native sign-out for one install, run when the web UI navigates to
 * `/auth/logout`:
 *
 * 1. `DELETE /api/app/devices/:app_install_id`, so pushes stop;
 * 2. `DELETE /api/app/session`, so the bearer is revoked server-side (the
 *    server also drops this session's fcm_devices row);
 * 3. the bearer leaves the Keystore store, and the install's push key
 *    (PushKeyStore) is deleted with it.
 *
 * The bearer is removed whatever the server answered: a person who signed
 * out offline is signed out on this phone.
 *
 * Blocks: run off the main thread.
 */
class NativeSignOut(
    private val client: AppApiClient,
    private val tokens: MutableTokenStore,
    private val appInstallId: String,
    /** Deletes the host's push key (PushKeyStore.remove): it goes with the bearer. */
    private val forgetPushKey: (String) -> Unit = {},
    /** Removes the host's conversation shortcuts (ConversationShortcuts.removeForHost). */
    private val removeShortcuts: (String) -> Unit,
) {
    fun run(host: String) {
        try {
            client.delete(host, AppApiClient.devicePath(appInstallId))
        } catch (_: ApiException) {
            // A device that was never registered answers 404; carry on.
        }
        try {
            client.delete(host, AppApiClient.SESSION_PATH)
        } catch (_: ApiException) {
            // Offline or already revoked: the local bearer goes regardless.
        }
        tokens.remove(host)
        forgetPushKey(host)
        // Only this install's conversations; another signed-in install keeps its own.
        removeShortcuts(host)
    }
}
