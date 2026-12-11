package com.koboai.burrow

import android.webkit.WebViewClient
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** When the load-error view shows, what its Retry does, and what clears it. */
class WebLoadErrorTest {
    private val host = "burrow.example.net"
    private val page = "https://burrow.example.net/chat/general"
    private val offline = WebViewClient.ERROR_HOST_LOOKUP

    @Test
    fun `a main-frame failure of the install shows the view with a reload of that URL`() {
        assertEquals(RetryAction.Reload(page), WebLoadError.decide(page, isMainFrame = true, installHost = host, errorCode = offline))
        assertEquals(
            RetryAction.Reload("https://BURROW.example.net/"),
            WebLoadError.decide("https://BURROW.example.net/", true, host, WebViewClient.ERROR_CONNECT),
        )
        assertEquals(RetryAction.Reload(page), WebLoadError.decide(page, true, host, WebViewClient.ERROR_TIMEOUT))
    }

    @Test
    fun `a subresource failure is the page's business, not the shell's`() {
        val script = "https://burrow.example.net/assets/app.js"
        assertNull(WebLoadError.decide(script, isMainFrame = false, installHost = host, errorCode = offline))
        assertNull(WebLoadError.decide(page, isMainFrame = false, installHost = host, errorCode = offline))
        val state = WebLoadError()
        assertNull(state.failed(page, isMainFrame = false, installHost = host, errorCode = offline))
        assertNull(state.showing)
    }

    @Test
    fun `another host, no install and a handed-off scheme are ignored`() {
        assertNull(WebLoadError.decide("https://burrow.example.test/", true, host, offline))
        assertNull(WebLoadError.decide("https://burrow.example.net.evil.example/", true, host, offline))
        assertNull(WebLoadError.decide(page, true, installHost = null, errorCode = offline))
        assertNull(WebLoadError.decide(null, true, host, offline))
        assertNull(WebLoadError.decide(page, true, host, WebViewClient.ERROR_UNSUPPORTED_SCHEME))
    }

    @Test
    fun `a failed sign-out is never retried as a sign-out`() {
        val logout = "https://burrow.example.net/auth/logout"
        val action = WebLoadError.decide(logout, isMainFrame = true, installHost = host, errorCode = offline)
        assertEquals(RetryAction.FinishSignOut, action)
        assertNotEquals(RetryAction.Reload(logout), action)
        assertFalse(action is RetryAction.Reload)
    }

    @Test
    fun `a failed one-time handoff starts again from a fresh handoff, never the used code`() {
        val handoff = "https://burrow.example.net/auth/app/handoff?code=one-time"
        assertEquals(RetryAction.Relaunch, WebLoadError.decide(handoff, true, host, offline))
        // The code never reaches a log through the action's toString.
        assertFalse(RetryAction.Reload(handoff).toString().contains("one-time"))
    }

    @Test
    fun `the error page's own finish keeps the view, a later good finish clears it`() {
        val state = WebLoadError()
        assertEquals(RetryAction.Reload(page), state.failed(page, true, host, offline))
        // WebView finishes its error page with the failing URL: still failed.
        assertFalse(state.finished(page, host))
        assertEquals(RetryAction.Reload(page), state.showing)
        // Retry starts a new attempt; that load finishing clears the view.
        state.retrying()
        assertFalse("retrying hides the view until the retry fails or lands", state.showing != null)
        assertEquals(RetryAction.Reload(page), state.failed(page, true, host, offline))
        state.retrying()
        state.failed(page, true, host, offline)
        // A different page of the install finishing (a switch, a redirect) clears it.
        assertTrue(state.finished("https://burrow.example.net/inbox", host))
        assertNull(state.showing)
    }

    @Test
    fun `a retried load that finishes clears the view and nothing else does`() {
        val state = WebLoadError()
        state.failed(page, true, host, offline)
        state.retrying()
        assertFalse("a finish with nothing showing has nothing to clear", state.finished(page, host))
        state.failed(page, true, host, offline)
        // Another host finishing (the bundled page) does not clear it.
        assertFalse(state.finished("https://localhost/", host))
        assertFalse(state.finished(null, host))
        assertEquals(RetryAction.Reload(page), state.showing)
    }

    @Test
    fun `a lost renderer is recreated once, then shown, never looped`() {
        assertEquals(RenderLossStep.RECREATE_AND_RELOAD, WebLoadError.renderLost(lossesBefore = 0))
        assertEquals(RenderLossStep.RECREATE_AND_SHOW_ERROR, WebLoadError.renderLost(lossesBefore = 1))
        assertEquals(RenderLossStep.RECREATE_AND_SHOW_ERROR, WebLoadError.renderLost(lossesBefore = 5))
    }

    @Test
    fun `the view's copy is the iOS copy, verbatim`() {
        val strings = java.io.File("src/main/res/values/strings.xml").readText()
        val copy = "Unable to load Burrow. If it keeps happening, switch installs."
        assertTrue(strings.contains("<string name=\"web_load_error\">$copy</string>"))
        val ios = java.io.File("../../../ios/ios/App/App/WebLoadErrorView.swift")
        if (ios.exists()) {
            assertTrue(ios.readText().contains("\"$copy\""))
        }
    }
}
