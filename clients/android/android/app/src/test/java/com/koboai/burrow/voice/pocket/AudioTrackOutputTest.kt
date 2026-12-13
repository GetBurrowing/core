package com.koboai.burrow.voice.pocket

import android.media.AudioFormat
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/** The track's format matches what the synthesizer produces (task 01a22e7c stage 1, hypothesis 2). */
@RunWith(RobolectricTestRunner::class)
class AudioTrackOutputTest {
    @Test
    fun `audio_format_is_float_24k_mono`() {
        val format = AudioTrackOutput.FORMAT
        assertEquals(AudioFormat.ENCODING_PCM_FLOAT, format.encoding)
        assertEquals(PocketSynthesizer.SAMPLE_RATE, format.sampleRate)
        assertEquals(24_000, format.sampleRate)
        assertEquals(PocketWarmUp.SAMPLE_RATE, format.sampleRate)
        assertEquals(AudioFormat.CHANNEL_OUT_MONO, format.channelMask)
        // And the track the Builder actually built.
        val output = AudioTrackOutput()
        try {
            val track = output.builtFormat()
            assertEquals(AudioFormat.ENCODING_PCM_FLOAT, track.encoding)
            assertEquals(PocketSynthesizer.SAMPLE_RATE, track.sampleRate)
            assertEquals(AudioFormat.CHANNEL_OUT_MONO, track.channelMask)
        } finally {
            output.release()
        }
    }
}
