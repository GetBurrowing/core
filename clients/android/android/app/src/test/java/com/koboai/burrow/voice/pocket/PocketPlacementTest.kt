package com.koboai.burrow.voice.pocket

import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * An engine whose placement is GPU until [forceCpu] (task 01a22e7c): the
 * failing dependency is injected here, as a GPU whose output whines.
 */
class PlacementEngine(
    private val gpu: () -> FloatArray,
    private val cpu: () -> FloatArray,
    private var gpuPlacements: String = "lm:GPU dectx:CPU dec:GPU",
) : PocketEngine {
    val log = mutableListOf<String>()
    private var cpuOnly = false
    override var isLoaded = false

    override fun load(): String {
        isLoaded = true
        val placements = if (cpuOnly) "lm:CPU dectx:CPU dec:CPU" else gpuPlacements
        log.add("load $placements")
        return placements
    }

    override fun synthesize(
        text: String,
        voice: String,
        cancelled: () -> Boolean,
    ): FloatArray {
        log.add("synthesize ${if (cpuOnly) "cpu" else "gpu"}")
        return if (cpuOnly) cpu() else gpu()
    }

    override fun release() {
        log.add("release")
        isLoaded = false
    }

    override fun forceCpu() {
        log.add("forceCpu")
        release()
        cpuOnly = true
    }
}

@RunWith(RobolectricTestRunner::class)
class PocketPlacementTest {
    @get:Rule val tmp = TemporaryFolder()

    private val whine = { SpeechSignals.sine(3_000.0) }
    private val speech = { SpeechSignals.fixture() }

    /** The clock advances 1 s per read: every warm-up takes 1 s. */
    private var now = 0L
    private val clock = { (now++) * 1000 }

    private fun store(engine: PocketEngine): PocketModelStore =
        PocketModelStore(tmp.root, emptyList(), FakeFetcher(emptyMap()), {
            PocketPlacement.prepare(engine, clock)
        }, { it.run() }, { it() })

    @Test
    fun `a GPU placement that whines falls back to CPU once, then is Ready`() {
        val engine = PlacementEngine(gpu = whine, cpu = speech)
        val store = store(engine)
        store.prepare()
        assertEquals(PocketModelState.Ready, store.state)
        assertEquals(
            listOf(
                "load lm:GPU dectx:CPU dec:GPU",
                "synthesize gpu",
                "forceCpu",
                "release",
                "load lm:CPU dectx:CPU dec:CPU",
                "synthesize cpu",
            ),
            engine.log,
        )
    }

    @Test
    fun `the RTF reported is the passing placement's`() {
        val engine = PlacementEngine(gpu = whine, cpu = speech)
        val rtf = PocketPlacement.prepare(engine, clock)
        val audioS = SpeechSignals.fixture().size / 24_000.0
        assertEquals(1.0 / audioS, rtf, 1e-9)
    }

    @Test
    fun `a GPU placement that speaks is kept`() {
        val engine = PlacementEngine(gpu = speech, cpu = whine)
        val store = store(engine)
        store.prepare()
        assertEquals(PocketModelState.Ready, store.state)
        assertEquals(listOf("load lm:GPU dectx:CPU dec:GPU", "synthesize gpu"), engine.log)
    }

    @Test
    fun `GPU and CPU both refused is Failed speech_check`() {
        val engine = PlacementEngine(gpu = whine, cpu = whine)
        val store = store(engine)
        store.prepare()
        assertEquals(PocketModelState.Failed("speech_check"), store.state)
        assertEquals(1, engine.log.count { it == "forceCpu" })
    }

    @Test
    fun `a CPU-only placement that is refused does not reload`() {
        val engine = PlacementEngine(gpu = whine, cpu = whine, gpuPlacements = "lm:CPU dectx:CPU dec:CPU")
        val store = store(engine)
        store.prepare()
        assertEquals(PocketModelState.Failed("speech_check"), store.state)
        assertFalse(engine.log.contains("forceCpu"))
    }

    private val prefs = RuntimeEnvironment.getApplication().getSharedPreferences(PocketRefusals.PREFS, Context.MODE_PRIVATE)
    private val alba = PocketManifest.voice("alba")!!
    private val eve = PocketManifest.voice("eve")!!

    @Test
    fun `refusal memory persists across instances and clears on a versionCode or sha change`() {
        var sha = "aaa"
        PocketRefusals(prefs, 11) { sha }.record(alba)
        assertEquals("11:aaa", prefs.getString("refused:alba", null))
        assertTrue("a relaunch keeps it", PocketRefusals(prefs, 11) { sha }.refused(alba))
        assertFalse("other voices are not refused", PocketRefusals(prefs, 11) { sha }.refused(eve))
        assertFalse("an app update clears it", PocketRefusals(prefs, 12) { sha }.refused(alba))
        assertFalse("and it stays cleared", PocketRefusals(prefs, 11) { sha }.refused(alba))

        PocketRefusals(prefs, 12) { sha }.record(alba)
        sha = "bbb"
        assertFalse("a new voice file clears it", PocketRefusals(prefs, 12) { sha }.refused(alba))
        assertEquals(null, prefs.getString("refused:alba", null))
    }

    @Test
    fun `the real refusal memory hashes the voice file on disk`() {
        val file = tmp.newFolder("voices").resolve("pt_voice_alba.bin").also { it.writeBytes(ByteArray(64) { 1 }) }
        val refusals = PocketRefusals.forContext(RuntimeEnvironment.getApplication(), tmp.root)
        refusals.record(alba)
        assertTrue(refusals.refused(alba))
        file.writeBytes(ByteArray(64) { 2 })
        file.setLastModified(file.lastModified() + 2_000)
        assertFalse("a different file on disk clears it", refusals.refused(alba))
    }
}
