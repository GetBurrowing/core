package com.koboai.burrow.voice.pocket

import android.os.SystemClock
import com.koboai.burrow.voice.VoiceTrace

/** Every placement tried failed [PocketSpeechCheck] on the warm-up; the model store goes `Failed("speech_check")`. */
class PocketSpeechRefused(
    val reason: String,
) : Exception("speech_check $reason")

/**
 * Which placement Pocket TTS runs on (task 01a22e7c stage 1). The model
 * loads on GPU wherever the delegate hands out buffers, a placement no one
 * had listened to before a Galaxy Z Flip 5 played a whine with it. So the
 * warm-up's PCM must pass [PocketSpeechCheck] before the model is Ready:
 * - it passes: keep the placement (a GPU that is correct keeps its speed);
 * - it refuses while a graph is on GPU: free everything, reload with every
 *   graph on CPU ([PocketEngine.forceCpu]), warm up and check again;
 * - it refuses on CPU too: throw [PocketSpeechRefused].
 *
 * The RTF returned is the one of the placement that passed, so a phone whose
 * CPU is too slow is marked `too_slow` honestly instead of whining.
 */
object PocketPlacement {
    const val FAILED_REASON = "speech_check"

    fun prepare(
        engine: PocketEngine,
        clock: () -> Long = SystemClock::elapsedRealtime,
    ): Double {
        val placements = engine.load()
        val first = warmUp(engine, placements, clock)
        if (first.second == null) return first.first.rtf
        if (!placements.contains("GPU")) throw PocketSpeechRefused(first.second!!)
        engine.forceCpu()
        val cpu = engine.load()
        val second = warmUp(engine, cpu, clock)
        second.second?.let { throw PocketSpeechRefused(it) }
        return second.first.rtf
    }

    /** The warm-up and its refusal reason, or null when it passed. */
    private fun warmUp(
        engine: PocketEngine,
        placements: String,
        clock: () -> Long,
    ): Pair<PocketWarmUp.Result, String?> {
        val result = PocketWarmUp.run(engine, clock = clock)
        val verdict = PocketSpeechCheck.check(result.pcm, PocketWarmUp.SAMPLE_RATE)
        val reason = (verdict as? PocketSpeechCheck.Verdict.Refuse)?.reason
        VoiceTrace.log {
            "pocket speech_check warmup placements=$placements n=${result.pcm.size} " +
                "verdict=${if (reason == null) "pass" else "refuse"} reason=${reason ?: "none"}"
        }
        return result to reason
    }
}
