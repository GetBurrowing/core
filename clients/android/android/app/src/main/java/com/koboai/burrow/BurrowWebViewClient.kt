package com.koboai.burrow

import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import com.getcapacitor.Bridge
import com.getcapacitor.BridgeWebViewClient

/**
 * Capacitor's WebViewClient with the shell's NavigationPolicy in front of
 * Capacitor's own rule. Capacitor's plugin hook (`shouldOverrideLoad`) only
 * sees the URL; this sees whether the navigation is the main frame, which
 * the policy needs.
 *
 * A main-frame load of the install that fails shows the shell's native
 * load-error view ([WebLoadError], [WebLoadErrorView]) instead of Chromium's
 * "Webpage not available" page; a lost renderer recreates the WebView
 * instead of crashing the app ([MainActivity.renderProcessGone]).
 */
class BurrowWebViewClient(
    bridge: Bridge,
    private val shell: MainActivity,
) : BridgeWebViewClient(bridge) {
    override fun shouldOverrideUrlLoading(
        view: WebView,
        request: WebResourceRequest,
    ): Boolean = shell.handleNavigation(request.url.toString(), request.isForMainFrame) ?: super.shouldOverrideUrlLoading(view, request)

    override fun onPageFinished(
        view: WebView,
        url: String?,
    ) {
        super.onPageFinished(view, url)
        shell.pageFinished(url)
    }

    override fun onReceivedError(
        view: WebView,
        request: WebResourceRequest,
        error: WebResourceError,
    ) {
        super.onReceivedError(view, request, error)
        shell.loadFailed(request.url.toString(), request.isForMainFrame, error.errorCode)
    }

    override fun onReceivedHttpError(
        view: WebView,
        request: WebResourceRequest,
        errorResponse: WebResourceResponse,
    ) {
        super.onReceivedHttpError(view, request, errorResponse)
        shell.answeredWithError(request.url.toString(), request.isForMainFrame)
    }

    /**
     * True: the shell handles it, so Android does not kill the app. The
     * WebView is unusable from here on, so nothing touches it again; the
     * activity is recreated with a new one.
     */
    override fun onRenderProcessGone(
        view: WebView,
        detail: RenderProcessGoneDetail,
    ): Boolean {
        super.onRenderProcessGone(view, detail)
        shell.renderProcessGone()
        return true
    }

    override fun doUpdateVisitedHistory(
        view: WebView,
        url: String?,
        isReload: Boolean,
    ) {
        super.doUpdateVisitedHistory(view, url, isReload)
        shell.pageSeen(url)
        shell.updateBackState()
    }
}
