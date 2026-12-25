package com.koboai.burrow

import android.webkit.WebViewClient
import java.net.URI

/**
 * What the load-error view's Retry does. Never a second `/auth/logout`:
 * re-issued after the person signed back in, it signs them out of the
 * install they just chose (the iOS lesson, `WebLoadRecovery.shellLoad`
 * with `recoverable: false`).
 */
sealed class RetryAction {
    /** Load the failed URL again. */
    data class Reload(
        val url: String,
    ) : RetryAction() {
        override fun toString(): String = "Reload(<url>)"
    }

    /**
     * Start the install again from a fresh handoff: the failed load carried
     * a one-time code (`/auth/app/handoff`), or the renderer was lost and the
     * WebView recreated.
     */
    data object Relaunch : RetryAction()

    /**
     * The sign-out's `/auth/logout` failed after the native sign-out had
     * already revoked the device and the session: finish it on the picker.
     */
    data object FinishSignOut : RetryAction()
}

/** What the shell does when the WebView's renderer is gone. */
enum class RenderLossStep {
    /** Recreate the activity (a new WebView) and load the install again. */
    RECREATE_AND_RELOAD,

    /** Recreate the activity, then show the load-error view instead of loading. */
    RECREATE_AND_SHOW_ERROR,
}

/**
 * The shell's load-error rules: when the native "Unable to load Burrow" view
 * shows ([WebLoadErrorView]) and what its Retry does. Pure, so it is unit
 * tested; mirrors iOS `WebLoadErrorView` (task 01a23377 stage 4).
 *
 * - Only a MAIN-FRAME failure of the INSTALL's host shows the view. A failed
 *   image, script or embed is the page's business, and another host never
 *   loads in the view ([NavigationPolicy]).
 * - The view stays until a load of the install host finishes without an
 *   error. WebView reports `onPageFinished` for its own error page too, with
 *   the failing URL, so that finish must not clear the view: a URL that
 *   failed stays failed until [retrying] (or a switch) starts a new attempt.
 *
 * No auto-retry loop. The iOS shell re-issues failed loads on a backoff and a
 * watchdog because of a WKWebView bug (a blank first cold launch whose load
 * never commits, task 01a17d1f). That bug has not been observed in Android's
 * WebView, which reports every main-frame failure through `onReceivedError`.
 * A timer re-issuing loads would only repeat a failure the person can see and
 * cannot stop (and could repeat a one-time handoff or a sign-out), so Android
 * retries a page only when the person taps Retry. Asking for the handoff is
 * another matter: that is a request, not a load, and [InstallOpener] repeats it. A lost renderer is recreated once
 * on its own, then shown as this error: never a recreate loop.
 */
class WebLoadError {
    /** The URL whose main-frame load failed and has not been retried. */
    private var failedUrl: String? = null

    /** The Retry of the view on screen, or null when no view is showing. */
    var showing: RetryAction? = null
        private set

    /**
     * `onReceivedError`. Returns the Retry to show, or null when the failure
     * is not the shell's (a subresource, another host, a scheme the policy
     * already hands to Android).
     */
    fun failed(
        url: String?,
        isMainFrame: Boolean,
        installHost: String?,
        errorCode: Int,
    ): RetryAction? {
        val action = decide(url, isMainFrame, installHost, errorCode) ?: return null
        failedUrl = url
        showing = action
        return action
    }

    /** Retry or a switch is starting a new attempt: the next finish counts. */
    fun retrying() {
        failedUrl = null
        showing = null
    }

    /**
     * `onPageFinished`. True when the view must go: a load of the install
     * host finished and it is not the error page of the URL that failed.
     */
    fun finished(
        url: String?,
        installHost: String?,
    ): Boolean {
        if (!isInstallHost(url, installHost)) return false
        if (failedUrl != null && url == failedUrl) return false
        failedUrl = null
        val wasShowing = showing != null
        showing = null
        return wasShowing
    }

    companion object {
        /**
         * The pure decision behind [failed]. `ERROR_UNSUPPORTED_SCHEME` is a
         * link the policy opens outside the view, not a load that failed.
         */
        fun decide(
            url: String?,
            isMainFrame: Boolean,
            installHost: String?,
            errorCode: Int,
        ): RetryAction? {
            if (!isMainFrame || url == null) return null
            if (errorCode == WebViewClient.ERROR_UNSUPPORTED_SCHEME) return null
            if (!isInstallHost(url, installHost)) return null
            return when (path(url)) {
                SIGN_OUT_PATH -> RetryAction.FinishSignOut
                HANDOFF_PATH -> RetryAction.Relaunch
                else -> RetryAction.Reload(url)
            }
        }

        /**
         * `onRenderProcessGone`. [lossesBefore] counts the renderer losses
         * since a page of the install last finished: the first is recreated
         * and reloaded, any later one shows the error view.
         */
        fun renderLost(lossesBefore: Int): RenderLossStep =
            if (lossesBefore == 0) RenderLossStep.RECREATE_AND_RELOAD else RenderLossStep.RECREATE_AND_SHOW_ERROR

        const val SIGN_OUT_PATH = "/auth/logout"
        const val HANDOFF_PATH = "/auth/app/handoff"

        /** The install's one-time handoff URL: never loaded a second time. */
        fun isHandoff(
            url: String?,
            installHost: String?,
        ): Boolean = url != null && isInstallHost(url, installHost) && path(url) == HANDOFF_PATH

        private fun uri(url: String?): URI? =
            try {
                url?.let { URI(it) }
            } catch (_: Exception) {
                null
            }

        private fun path(url: String): String? = uri(url)?.path

        private fun isInstallHost(
            url: String?,
            installHost: String?,
        ): Boolean {
            val host = uri(url)?.host?.lowercase() ?: return false
            return installHost != null && host == installHost.lowercase()
        }
    }
}
