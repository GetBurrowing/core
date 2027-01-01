package com.koboai.burrow

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Opening an install that can't be reached (task 01a2acb1), with the clock
 * and the answers in the test's hands. The iOS `InstallOpenerTests`.
 */
class InstallOpenerTest {
    private val install = Install("burrow.example.com")
    private val page = "https://burrow.example.com/chat/s1?message=m1"
    private val handoff = "https://burrow.example.com/auth/app/handoff?code=c"

    private var time = 0L
    private val asked = mutableListOf<String?>()
    private val answers = mutableListOf<(LaunchStep) -> Unit>()
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private val loaded = mutableListOf<String>()
    private val signIns = mutableListOf<String?>()
    private var cantReach = 0

    private val shell =
        object : InstallOpener.Shell {
            override fun load(url: String) {
                loaded += url
            }

            override fun signIn(
                install: Install,
                destination: String?,
            ) {
                signIns += destination
            }

            override fun cantReach(install: Install) {
                cantReach += 1
            }
        }

    private val opener =
        InstallOpener(
            start = { _, destination, answer ->
                asked += destination
                answers += answer
            },
            schedule = { delay, block -> timers += (time + delay) to block },
            now = { time },
            shell = shell,
        )

    private fun answer(
        step: LaunchStep,
        afterMillis: Long = 0,
    ) {
        time += afterMillis
        answers.last()(step)
    }

    /** Moves the clock on; each new try a due timer starts is answered at once. */
    private fun pass(
        seconds: Long,
        answering: LaunchStep,
    ) {
        val end = time + seconds * 1000
        while (true) {
            val timer = timers.filter { it.first <= end }.minByOrNull { it.first } ?: break
            timers.remove(timer)
            time = maxOf(time, timer.first)
            val tries = asked.size
            timer.second()
            if (asked.size > tries) answer(answering)
        }
        time = end
    }

    @Test
    fun `one failure heals quietly on the page that was asked for`() {
        opener.open(install, page)
        answer(LaunchStep.CantReach)
        pass(1, LaunchStep.Load(handoff))
        assertEquals(listOf<String?>(page, page), asked)
        assertEquals(listOf(handoff), loaded)
        assertEquals(0, cantReach)
        assertTrue(signIns.isEmpty())
    }

    @Test
    fun `two minutes away shows can't reach, never signs in, then opens the page`() {
        opener.open(install, page)
        answer(LaunchStep.CantReach)
        pass(119, LaunchStep.CantReach)
        assertTrue(cantReach > 0)
        assertTrue(signIns.isEmpty())
        assertTrue(loaded.isEmpty())
        assertEquals("at 0, 1, 3, 7, 15, 30, 60 and 90 s", 8, asked.size)

        pass(30, LaunchStep.Load(handoff))
        assertEquals(listOf(handoff), loaded)
        assertEquals("the page from the notification is not forgotten", setOf<String?>(page), asked.toSet())
        opener.pageFinished()
        val tries = asked.size
        pass(600, LaunchStep.CantReach)
        assertEquals(tries, asked.size)
    }

    @Test
    fun `an answer that takes long shows can't reach at once`() {
        opener.open(install, null)
        answer(LaunchStep.CantReach, afterMillis = 15_000)
        assertEquals(1, cantReach)
    }

    @Test
    fun `a 401 signs in at once, also after failures`() {
        opener.open(install, page)
        answer(LaunchStep.SignIn)
        assertEquals(listOf<String?>(page), signIns)
        assertEquals(0, cantReach)

        opener.open(install, page)
        answer(LaunchStep.CantReach)
        pass(1, LaunchStep.SignIn)
        assertEquals(listOf<String?>(page, page), signIns)
        pass(600, LaunchStep.CantReach)
        assertEquals(3, asked.size)
    }

    @Test
    fun `try again asks now and drops the waiting timer`() {
        opener.open(install, page)
        answer(LaunchStep.CantReach)
        pass(1, LaunchStep.CantReach)
        opener.retryNow()
        assertEquals(3, asked.size)
        opener.retryNow()
        assertEquals("one try at a time", 3, asked.size)
        answer(LaunchStep.Load(handoff))
        opener.retryNow()
        pass(600, LaunchStep.CantReach)
        assertEquals(3, asked.size)
    }

    @Test
    fun `another open replaces the one that waits`() {
        opener.open(install, null)
        val first = answers[0]
        opener.open(install, page)
        first(LaunchStep.Load(handoff))
        assertTrue("a late answer to the older try is dropped", loaded.isEmpty())
        answer(LaunchStep.CantReach)
        pass(1, LaunchStep.Load(handoff))
        assertEquals(listOf(null, page, page), asked)
    }

    @Test
    fun `a notification while the start page is being opened lands on its page`() {
        // Android ended the process: the restored activity opens the start
        // page, and only then gets the notification.
        opener.open(install, null)
        val startPage = answers[0]
        opener.openPage(install, page)
        startPage(LaunchStep.Load(handoff))
        assertTrue("neither the bare page nor the start page", loaded.isEmpty())
        answer(LaunchStep.Load(handoff))
        assertEquals(listOf(null, page), asked)
        assertEquals(listOf(handoff), loaded)
    }

    @Test
    fun `a notification while the one-time URL is loading lands on its page`() {
        opener.open(install, null)
        answer(LaunchStep.Load(handoff))
        opener.handoffRedeemed()
        opener.openPage(install, page)
        assertEquals(listOf(null, page), asked)
        answer(LaunchStep.Load(handoff))
        assertEquals(listOf(handoff, handoff), loaded)
        opener.pageFinished()
        pass(600, LaunchStep.CantReach)
        assertEquals(2, asked.size)
    }

    @Test
    fun `of two notifications the last one wins, also when unreachable`() {
        val second = "https://burrow.example.com/chat/s2"
        opener.open(install, null)
        opener.openPage(install, page)
        opener.openPage(install, second)
        answers[1](LaunchStep.Load(handoff))
        assertTrue(loaded.isEmpty())
        answer(LaunchStep.CantReach)
        pass(1, LaunchStep.Load(handoff))
        assertEquals(listOf(null, page, second, second), asked)
        assertEquals(listOf(handoff), loaded)
    }

    @Test
    fun `a notification with the install open loads its page at once`() {
        opener.open(install, null)
        answer(LaunchStep.Load(handoff))
        opener.pageFinished()
        opener.openPage(install, page)
        assertEquals(listOf(handoff, page), loaded)
        assertEquals("no new one-time URL", 1, asked.size)
    }

    @Test
    fun `cancel ends the retries`() {
        opener.open(install, page)
        answer(LaunchStep.CantReach)
        opener.cancel()
        pass(600, LaunchStep.Load(handoff))
        opener.retryNow()
        assertEquals(1, asked.size)
        assertTrue(loaded.isEmpty())
    }

    @Test
    fun `a one-time URL that is refused is asked for again`() {
        opener.open(install, page)
        answer(LaunchStep.Load(handoff))
        assertTrue(opener.handoffFailed())
        assertEquals("after a pause, not at once", 1, asked.size)
        pass(1, LaunchStep.Load(handoff))
        assertEquals(listOf<String?>(page, page), asked)
        opener.pageFinished()
        assertFalse(opener.handoffFailed())
    }

    @Test
    fun `a lost cookie returns to the page`() {
        opener.signInRequested(install, page)
        assertEquals(listOf<String?>(page), asked)
        assertTrue(signIns.isEmpty())
    }

    @Test
    fun `a login request while a try waits changes nothing`() {
        opener.open(install, page)
        answer(LaunchStep.CantReach)
        opener.signInRequested(install, null)
        assertEquals(1, asked.size)
        pass(1, LaunchStep.Load(handoff))
        opener.signInRequested(install, null)
        assertTrue("the old page asked, before the new session existed", signIns.isEmpty())
        assertEquals(listOf<String?>(page, page), asked)
    }

    @Test
    fun `a handoff that does not take tries the start page, then signs in`() {
        opener.open(install, page)
        answer(LaunchStep.Load(handoff))
        opener.handoffRedeemed()
        opener.signInRequested(install, page)
        assertEquals(listOf(page, null), asked)
        assertTrue(signIns.isEmpty())
        answer(LaunchStep.Load(handoff))
        opener.handoffRedeemed()
        opener.signInRequested(install, null)
        assertEquals("no loop", 2, asked.size)
        assertEquals(listOf<String?>(null), signIns)
    }
}
