package com.koboai.burrow.voice.pocket

import kotlin.math.abs
import kotlin.math.sqrt

/**
 * Whether a buffer of Pocket TTS output can be speech, checked on the RAW PCM
 * before anything of it is played (task 01a22e7c stage 1). On a Galaxy Z
 * Flip 5 a Pocket voice played a high-pitched whine: a GPU placement that had
 * never produced audio anyone listened to, with nothing checking the output.
 * Pure: no Android, no state.
 *
 * Refusal reasons, in the order they are tested:
 * - `non_finite`: any NaN or infinity. `coerceIn` in [PocketChunk] lets NaN
 *   through, since every comparison with NaN is false.
 * - `clipped`: a run of at least [CLIP_RUN_MS] at full scale, or more than
 *   [MAX_CLIPPED_FRACTION] of the samples at full scale.
 * - `silent`: overall RMS below [SILENT_RMS].
 * - `steady_tone`: for a buffer of at least [STEADY_MIN_MS], over [FRAME_MS]
 *   frames, both the frame-RMS and the zero-crossing-rate coefficients of
 *   variation are below their limits. Speech has syllabic energy modulation
 *   and alternates voiced and unvoiced sounds; a whine does neither.
 *
 * Calibration: real Pocket output on the CPU path, the warm-up sentence
 * ([PocketWarmUp.SENTENCE]) in all six voices, RAW PCM captured with the
 * debug `pocket_dump` on moon's API 35 x86_64 emulator, 2026-11-30 (3.5-5.8 s
 * each; the test fixture `pocket/marius_cpu_24k_f32le.bin` is the first 2 s of
 * marius). Measured, whole sentence:
 *
 *     voice    RMS dBFS  peak   RMS CV  ZCR CV
 *     marius   -29.9     0.25   1.33    1.16   (fixture, 2 s: -28.1, 0.25, 1.17, 1.15)
 *     alba     -19.3     0.60   0.82    1.54
 *     charles  -21.1     0.76   1.26    1.33
 *     eve      -22.8     0.69   1.25    1.27
 *     javert   -27.8     0.34   0.99    1.13
 *     mary     -19.8     0.74   1.14    1.36
 *
 * No sample was non-finite or at full scale. The same bytes read as 16-bit
 * PCM (the format-mismatch failure) measure RMS CV 0.018-0.024 and ZCR CV
 * 0.057-0.065 in every voice.
 */
object PocketSpeechCheck {
    sealed interface Verdict {
        data object Pass : Verdict

        data class Refuse(
            val reason: String,
        ) : Verdict
    }

    const val NON_FINITE = "non_finite"
    const val CLIPPED = "clipped"
    const val SILENT = "silent"
    const val STEADY_TONE = "steady_tone"

    /**
     * Full scale. The decoder's output is coerced into [-1, 1]
     * ([PocketChunk]), so a sample pinned at the rail reads 1.0; 0.999 is
     * that rail less one part in a thousand (about -0.01 dBFS); the real
     * output's highest peak was 0.76.
     */
    const val CLIP_LEVEL = 0.999f

    /**
     * 10 ms at full scale (240 samples at 24 kHz). One pitch period of a low
     * voice is at most ~12 ms, and speech crosses zero inside every period, so
     * a 10 ms run on the rail is a saturated decoder, never a waveform peak.
     */
    const val CLIP_RUN_MS = 10

    /**
     * More than 1% of samples at full scale. Real CPU output had no sample at
     * full scale at all (highest peak 0.76), so 1% is a margin for a louder
     * sentence, not a tuned value: a decoder that saturates in short bursts
     * spread over a sentence still crosses it.
     */
    const val MAX_CLIPPED_FRACTION = 0.01

    /**
     * RMS below 1e-3 (-60 dBFS) over the whole buffer. Real sentences
     * measured -19.3 to -29.9 dBFS, 30 dB or more above it; -60 dBFS is
     * inaudible at any normal volume, so nothing worth playing sits below it.
     */
    const val SILENT_RMS = 1e-3

    /**
     * 20 ms frames: short enough to resolve syllables (4-6 per second, so
     * 8-12 frames per syllable), long enough to hold two or more pitch
     * periods so the per-frame zero-crossing rate is stable within a sound.
     */
    const val FRAME_MS = 20

    /** The steady-tone test needs at least 1 s (50 frames, four or more syllables); a shorter buffer is not judged on it. */
    const val STEADY_MIN_MS = 1000

    /**
     * The frame-RMS coefficient of variation below which the energy counts as
     * steady. A pure tone measures ~0 and float bytes misread as 16-bit PCM
     * 0.024 at most; real sentences measured 0.82-1.33. 0.15 sits more than
     * five times under the lowest real sentence and six times over the
     * misread bytes. Alone it would not be enough: one 1 s window of javert
     * measured 0.125, which is why a refusal also needs [MAX_STEADY_ZCR_CV]
     * (that window's ZCR CV was far above it; the worst 1 s window of any
     * voice had both CVs at 0.65 or more).
     */
    const val MAX_STEADY_RMS_CV = 0.15

    /**
     * The zero-crossing-rate coefficient of variation below which the
     * spectrum counts as steady. A tone crosses zero at the same rate in every
     * frame (CV ~0) and misread bytes measured 0.065 at most; speech
     * alternates voiced sounds (low rate) with fricatives (high rate), and
     * real sentences measured 1.13-1.54. 0.15 is more than twice the misread
     * bytes and over seven times under the lowest real sentence.
     */
    const val MAX_STEADY_ZCR_CV = 0.15

    fun check(
        samples: FloatArray,
        rate: Int,
    ): Verdict {
        if (samples.any { !it.isFinite() }) return Verdict.Refuse(NON_FINITE)
        if (clipped(samples, rate)) return Verdict.Refuse(CLIPPED)
        if (rms(samples, 0, samples.size) < SILENT_RMS) return Verdict.Refuse(SILENT)
        if (steady(samples, rate)) return Verdict.Refuse(STEADY_TONE)
        return Verdict.Pass
    }

    /** The frame-RMS and zero-crossing-rate coefficients of variation over [FRAME_MS] frames; null below two frames. */
    fun variation(
        samples: FloatArray,
        rate: Int,
    ): Pair<Double, Double>? {
        val frame = rate * FRAME_MS / 1000
        val frames = samples.size / frame
        if (frame <= 0 || frames < 2) return null
        val rmsValues = DoubleArray(frames) { rms(samples, it * frame, (it + 1) * frame) }
        val zcrValues = DoubleArray(frames) { zcr(samples, it * frame, (it + 1) * frame) }
        return cv(rmsValues) to cv(zcrValues)
    }

    private fun clipped(
        samples: FloatArray,
        rate: Int,
    ): Boolean {
        val runLimit = rate * CLIP_RUN_MS / 1000
        var run = 0
        var total = 0
        for (s in samples) {
            if (abs(s) >= CLIP_LEVEL) {
                run++
                total++
                if (run >= runLimit) return true
            } else {
                run = 0
            }
        }
        return samples.isNotEmpty() && total.toDouble() / samples.size > MAX_CLIPPED_FRACTION
    }

    private fun steady(
        samples: FloatArray,
        rate: Int,
    ): Boolean {
        if (samples.size.toLong() * 1000 < rate.toLong() * STEADY_MIN_MS) return false
        val (rmsCv, zcrCv) = variation(samples, rate) ?: return false
        return rmsCv < MAX_STEADY_RMS_CV && zcrCv < MAX_STEADY_ZCR_CV
    }

    private fun rms(
        samples: FloatArray,
        from: Int,
        to: Int,
    ): Double {
        if (to <= from) return 0.0
        var sum = 0.0
        for (i in from until to) sum += samples[i].toDouble() * samples[i]
        return sqrt(sum / (to - from))
    }

    private fun zcr(
        samples: FloatArray,
        from: Int,
        to: Int,
    ): Double {
        var crossings = 0
        for (i in from + 1 until to) {
            if ((samples[i - 1] >= 0f) != (samples[i] >= 0f)) crossings++
        }
        return crossings.toDouble() / (to - from)
    }

    /** Standard deviation over mean; 0 when the mean is 0 (a constant, which is as steady as it gets). */
    private fun cv(values: DoubleArray): Double {
        val mean = values.average()
        if (mean <= 0.0) return 0.0
        var sum = 0.0
        for (v in values) sum += (v - mean) * (v - mean)
        return sqrt(sum / values.size) / mean
    }
}
