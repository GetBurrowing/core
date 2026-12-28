package com.koboai.burrow

import android.view.View
import android.view.ViewGroup
import android.widget.TextView
import androidx.core.view.children
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/** The load-error view: copy, touch targets, and what each button reaches. */
@RunWith(RobolectricTestRunner::class)
class WebLoadErrorViewTest {
    private val host = "burrow.example.net"
    private val page = "https://burrow.example.net/chat/general"

    private class RecordingShell : LoadErrorShell {
        val calls = mutableListOf<String>()

        override fun reloadFailed(url: String) {
            calls += "reload $url"
        }

        override fun relaunch() {
            calls += "relaunch"
        }

        override fun finishFailedSignOut() {
            calls += "finish sign-out"
        }

        override fun presentSwitchPicker() {
            calls += "switch"
        }
    }

    private fun view(
        failedUrl: String,
        shell: LoadErrorShell,
    ): WebLoadErrorView {
        val action = WebLoadError.decide(failedUrl, isMainFrame = true, installHost = host, errorCode = -2)!!
        val view = WebLoadErrorView(RuntimeEnvironment.getApplication(), action, shell)
        view.measure(
            View.MeasureSpec.makeMeasureSpec(1080, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(1920, View.MeasureSpec.EXACTLY),
        )
        view.layout(0, 0, 1080, 1920)
        return view
    }

    private fun texts(view: View): List<String> =
        when (view) {
            is TextView -> listOf(view.text.toString())
            is ViewGroup -> view.children.flatMap { texts(it) }.toList()
            else -> emptyList()
        }

    @Test
    fun `shows the iOS copy with Retry and Switch install`() {
        val view = view(page, RecordingShell())
        assertEquals(
            listOf("Unable to load Burrow. If it keeps happening, switch installs.", "Retry", "Switch install"),
            texts(view),
        )
        assertTrue("nothing under the view takes a tap", view.isClickable)
    }

    @Test
    fun `Retry and Switch install are at least 48dp tall`() {
        val view = view(page, RecordingShell())
        val density = view.resources.displayMetrics.density
        for (button in listOf(view.retryButton, view.switchButton)) {
            assertTrue(button.isClickable)
            assertTrue("${button.contentDescription} is ${button.height}px", button.height >= (48 * density).toInt())
        }
        assertEquals("Retry", view.retryButton.contentDescription)
        assertEquals("Switch install", view.switchButton.contentDescription)
    }

    @Test
    fun `Retry loads the failed URL again`() {
        val shell = RecordingShell()
        view(page, shell).retryButton.performClick()
        assertEquals(listOf("reload $page"), shell.calls)
    }

    @Test
    fun `Retry after a failed sign-out never loads auth logout again`() {
        val shell = RecordingShell()
        view("https://burrow.example.net/auth/logout", shell).retryButton.performClick()
        assertEquals(listOf("finish sign-out"), shell.calls)
        assertFalse(shell.calls.any { it.contains("/auth/logout") })
    }

    @Test
    fun `Switch install opens the switch picker`() {
        val shell = RecordingShell()
        view(page, shell).switchButton.performClick()
        assertEquals(listOf("switch"), shell.calls)
    }

    @Test
    fun `can't reach names the install and offers three ways on`() {
        val calls = mutableListOf<String>()
        val view =
            CantReachView(
                RuntimeEnvironment.getApplication(),
                host,
                tryAgain = { calls += "again" },
                chooseAnother = { calls += "another" },
                signInAgain = { calls += "sign in" },
            )
        assertEquals(listOf("Can't reach $host", "Try again", "Choose another install", "Sign in again"), texts(view))
        assertTrue("nothing under the view takes a tap", view.isClickable)
        view.tryAgainButton.performClick()
        view.chooseAnotherButton.performClick()
        view.signInAgainButton.performClick()
        assertEquals(listOf("again", "another", "sign in"), calls)
    }
}
