package com.koboai.burrow.voice.pocket

import com.koboai.burrow.voice.pocket.PocketSpeechCheck.Verdict
import com.koboai.burrow.voice.pocket.SpeechSignals.RATE
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The speech check (task 01a22e7c stage 1): what may be played, on the RAW PCM. */
class PocketSpeechCheckTest {
    private fun check(samples: FloatArray) = PocketSpeechCheck.check(samples, RATE)

    private fun refused(reason: String) = Verdict.Refuse(reason)

    @Test
    fun `refuses_nan`() {
        val pcm = SpeechSignals.speechLike().also { it[it.size / 2] = Float.NaN }
        assertEquals(refused(PocketSpeechCheck.NON_FINITE), check(pcm))
        val inf = SpeechSignals.speechLike().also { it[10] = Float.POSITIVE_INFINITY }
        assertEquals(refused(PocketSpeechCheck.NON_FINITE), check(inf))
    }

    @Test
    fun `refuses_clipped_run`() {
        // 12.5 ms on the rail: a run, while only 0.6% of the buffer (under the 1% fraction).
        val pcm = SpeechSignals.speechLike().also { s -> for (i in 10_000 until 10_300) s[i] = 1f }
        assertEquals(refused(PocketSpeechCheck.CLIPPED), check(pcm))
    }

    @Test
    fun `refuses scattered clipping above one percent`() {
        // Every 50th sample on the rail: runs of one, 2% of the buffer.
        val pcm = SpeechSignals.speechLike().also { s -> for (i in s.indices step 50) s[i] = -1f }
        assertEquals(refused(PocketSpeechCheck.CLIPPED), check(pcm))
    }

    @Test
    fun `a run just under 10 ms is not clipping`() {
        val pcm = SpeechSignals.speechLike().also { s -> for (i in 10_000 until 10_239) s[i] = 1f }
        assertEquals(Verdict.Pass, check(pcm))
    }

    @Test
    fun `refuses_silence`() {
        val quiet = SpeechSignals.speechLike().map { it * 1e-3f }.toFloatArray()
        assertEquals(refused(PocketSpeechCheck.SILENT), check(quiet))
        assertEquals(refused(PocketSpeechCheck.SILENT), check(FloatArray(2 * RATE)))
    }

    @Test
    fun `refuses_steady_3khz_tone`() {
        assertEquals(refused(PocketSpeechCheck.STEADY_TONE), check(SpeechSignals.sine(3_000.0)))
        // A whine at another pitch, and a constant: just as steady.
        assertEquals(refused(PocketSpeechCheck.STEADY_TONE), check(SpeechSignals.sine(7_500.0, 0.3f)))
        assertEquals(refused(PocketSpeechCheck.STEADY_TONE), check(FloatArray(RATE) { 0.5f }))
    }

    @Test
    fun `a tone shorter than one second is not judged steady`() {
        assertEquals(Verdict.Pass, check(SpeechSignals.sine(3_000.0, n = RATE - 1)))
    }

    @Test
    fun `passes_am_modulated_speech_like`() {
        assertEquals(Verdict.Pass, check(SpeechSignals.speechLike()))
        assertEquals(Verdict.Pass, check(SpeechSignals.speechLike(n = RATE, seed = 3)))
    }

    @Test
    fun `passes_real_pocket_cpu_fixture`() {
        val pcm = SpeechSignals.fixture()
        assertTrue("about 2 s: ${pcm.size}", pcm.size >= RATE * 3 / 2)
        assertEquals(Verdict.Pass, check(pcm))
        // The margin the thresholds were set with: the real output varies far more than the limits.
        val (rmsCv, zcrCv) = PocketSpeechCheck.variation(pcm, RATE)!!
        assertTrue("rms cv $rmsCv", rmsCv > 2 * PocketSpeechCheck.MAX_STEADY_RMS_CV)
        assertTrue("zcr cv $zcrCv", zcrCv > 2 * PocketSpeechCheck.MAX_STEADY_ZCR_CV)
    }

    @Test
    fun `refuses_float_bytes_read_as_pcm16`() {
        // Each float becomes two int16s: the high half (sign and exponent) near +-0.47,
        // the low half noise, so every frame has the same level and crossing rate.
        val misread = SpeechSignals.asPcm16(SpeechSignals.fixtureBytes())
        assertEquals(refused(PocketSpeechCheck.STEADY_TONE), check(misread))
    }

    @Test
    fun `float_round_trip_is_lossless_and_pcm16_is_not`() {
        val pcm = SpeechSignals.fixture()
        val back = SpeechSignals.floats(SpeechSignals.bytes(pcm))
        assertArrayEquals(pcm.map { it.toRawBits() }.toIntArray(), back.map { it.toRawBits() }.toIntArray())
        assertEquals(Verdict.Pass, check(back))
        val misread = SpeechSignals.asPcm16(SpeechSignals.bytes(pcm))
        assertTrue(check(misread) is Verdict.Refuse)
    }
}
