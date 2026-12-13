package com.koboai.burrow.voice.pocket

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.Random
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.sin

/** Test signals for [PocketSpeechCheck] (task 01a22e7c), and the real Pocket CPU fixture. */
object SpeechSignals {
    const val RATE = 24_000

    /** The fixture: about 2 s of RAW Pocket TTS output (Marius, CPU), 24 kHz mono float32 little-endian. Provenance: THIRD_PARTY.md. */
    const val FIXTURE = "/pocket/marius_cpu_24k_f32le.bin"

    fun fixtureBytes(): ByteArray = SpeechSignals::class.java.getResourceAsStream(FIXTURE)!!.use { it.readBytes() }

    fun fixture(): FloatArray = floats(fixtureBytes())

    fun floats(bytes: ByteArray): FloatArray {
        val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        return FloatArray(buffer.remaining()).also { buffer.get(it) }
    }

    fun bytes(samples: FloatArray): ByteArray {
        val buffer = ByteBuffer.allocate(samples.size * 4).order(ByteOrder.LITTLE_ENDIAN)
        samples.forEach { buffer.putFloat(it) }
        return buffer.array()
    }

    /** [bytes] read as little-endian 16-bit PCM and scaled to [-1, 1): the format-mismatch failure. */
    fun asPcm16(bytes: ByteArray): FloatArray {
        val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        return FloatArray(buffer.remaining()) { buffer.get(it) / 32_768f }
    }

    /** Noise under a 4 Hz syllabic envelope (raised cosine), peak 0.5: energy modulated as speech is. */
    fun speechLike(
        n: Int = 2 * RATE,
        seed: Long = 7,
    ): FloatArray {
        val random = Random(seed)
        return FloatArray(n) { i ->
            val envelope = 0.5 * (1 - cos(2 * PI * 4.0 * i / RATE))
            ((random.nextFloat() - 0.5f) * envelope).toFloat()
        }
    }

    fun sine(
        hz: Double,
        amplitude: Float = 0.5f,
        n: Int = 2 * RATE,
    ): FloatArray = FloatArray(n) { i -> amplitude * sin(2 * PI * hz * i / RATE).toFloat() }
}
