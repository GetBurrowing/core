package com.koboai.burrow.voice.pocket

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.os.SystemClock
import com.koboai.burrow.voice.ReplyFocus
import com.koboai.burrow.voice.ReplyPartQueue
import com.koboai.burrow.voice.ReplySpeechEvent
import com.koboai.burrow.voice.VoiceSpeaking
import com.koboai.burrow.voice.VoiceTrace
import java.io.File
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** The Pocket TTS engine, as the speaker and the store need it. Called on one worker thread only. */
interface PocketEngine {
    val isLoaded: Boolean

    /** Loads the graphs (idempotent); returns the placements, e.g. "lm:GPU dectx:CPU dec:GPU". */
    fun load(): String

    /** 24 kHz mono PCM for [text] in [voice]; empty when [cancelled] cut it short. */
    fun synthesize(
        text: String,
        voice: String,
        cancelled: () -> Boolean,
    ): FloatArray

    /** Frees the graphs; the next use loads them again. */
    fun release()

    /**
     * Every graph on CPU from now on (task 01a22e7c): frees the graphs, and
     * every later load skips the GPU attempt. The fallback after a GPU
     * placement failed [PocketSpeechCheck].
     */
    fun forceCpu()
}

/** [PocketSynthesizer] over the downloaded files in [directory]. */
class LiteRtPocketEngine(
    private val directory: File,
) : PocketEngine {
    private var synthesizer: PocketSynthesizer? = null
    private var cpuOnly = false

    override val isLoaded: Boolean get() = synthesizer != null

    @Synchronized
    override fun load(): String = (synthesizer ?: PocketSynthesizer(directory, cpuOnly).also { synthesizer = it }).placements

    @Synchronized
    override fun forceCpu() {
        release()
        cpuOnly = true
    }

    @Synchronized
    override fun synthesize(
        text: String,
        voice: String,
        cancelled: () -> Boolean,
    ): FloatArray {
        load()
        return synthesizer!!.synthesize(text, voice, cancelled).audio
    }

    @Synchronized
    override fun release() {
        synthesizer?.close()
        synthesizer = null
    }
}

/** The warm-up that decides `too_slow`: one fixed sentence, synthesis time over audio time. */
object PocketWarmUp {
    /** About four seconds of speech, a typical reply sentence. */
    const val SENTENCE = "Here is a short sentence, about as long as a typical spoken reply."

    /** The warm-up's RAW PCM (for [PocketSpeechCheck]) and its RTF. */
    class Result(
        val pcm: FloatArray,
        val rtf: Double,
    )

    fun run(
        engine: PocketEngine,
        voice: String = PocketManifest.VOICE,
        clock: () -> Long = SystemClock::elapsedRealtime,
    ): Result {
        val start = clock()
        val pcm = engine.synthesize(SENTENCE, voice) { false }
        val ms = clock() - start
        val audioMs = pcm.size * 1000.0 / SAMPLE_RATE
        return Result(pcm, if (audioMs <= 0) Double.MAX_VALUE else ms / audioMs)
    }

    fun rtf(
        engine: PocketEngine,
        voice: String = PocketManifest.VOICE,
        clock: () -> Long = SystemClock::elapsedRealtime,
    ): Double = run(engine, voice, clock).rtf

    const val SAMPLE_RATE = 24_000
}

/** Plays PCM buffers back to back. [AudioTrackOutput] is the real one. */
interface PcmOutput {
    /** Queues [samples] after anything already queued; [done] (any thread) once they have played. */
    fun play(
        samples: FloatArray,
        done: () -> Unit,
    )

    /** Stops at once and drops everything queued; no [done] follows. */
    fun stop()

    fun release()
}

/**
 * The agent's reply read by Pocket TTS on the device (task 01a21e4a stage 3).
 * Mirrors iOS `PocketSpeaker`: a synthesis worker produces PCM one sentence
 * (part) at a time, and each buffer plays as soon as it exists, so sentence 1
 * plays while sentence 2 synthesizes. The text is never logged.
 *
 * [stop] is synchronous: the output is paused and flushed, in-flight
 * synthesis is told to stop, and exactly one `stopped` is sent. A generation
 * guard drops every late result (a sentence that finishes synthesizing, or a
 * buffer that finishes playing, after its reply was stopped or replaced).
 */
class PocketSpeaker(
    private val engine: PocketEngine,
    private val output: PcmOutput,
    private val focus: ReplyFocus,
    private val worker: Executor,
    private val post: (() -> Unit) -> Unit,
    /** For the debug trace's synthesis times. */
    private val clock: () -> Long = SystemClock::elapsedRealtime,
) : VoiceSpeaking {
    override var onEvent: ((ReplySpeechEvent) -> Unit)? = null

    private class Reply(
        val id: String,
        val voice: String,
        val generation: Int,
    ) {
        val parts = ReplyPartQueue()
        val texts = ArrayDeque<String>()
        var synthesizing = false
        var scheduled = 0
        var played = 0
        var final = false
        var started = false
        var sentences = 0
    }

    /** Read by the worker too, so a stopped reply's synthesis gives up early. */
    private val generation = AtomicInteger(0)
    private var current: Reply? = null

    override val isSpeaking: Boolean get() = current != null

    override fun unavailableReason(voiceId: String?): String? = null

    override fun begin(
        id: String,
        voiceId: String?,
    ) {
        stop(REASON_REPLACED)
        val voice = PocketManifest.voiceFor(voiceId)?.name ?: PocketManifest.VOICE
        current = Reply(id, voice, generation.incrementAndGet())
        focus.request()
    }

    override fun append(
        id: String,
        seq: Int,
        text: String,
    ) {
        val reply = current?.takeIf { it.id == id } ?: return
        reply.parts
            .add(seq, text)
            .filter { it.isNotBlank() }
            .forEach { reply.texts.addLast(it) }
        pump(reply)
    }

    override fun finish(id: String) {
        val reply = current?.takeIf { it.id == id } ?: return
        reply.final = true
        reply.parts
            .flush()
            .filter { it.isNotBlank() }
            .forEach { reply.texts.addLast(it) }
        pump(reply)
        finishIfDone(reply)
    }

    override fun stop(reason: String) {
        val reply = current ?: return
        // Cleared and bumped first: every late result is then dropped.
        current = null
        generation.incrementAndGet()
        output.stop()
        focus.abandon()
        onEvent?.invoke(ReplySpeechEvent(reply.id, ReplySpeechEvent.STOPPED, reason))
    }

    /** Frees the model when nothing is speaking (`onTrimMemory`); it loads again for the next reply. */
    fun releaseIfIdle() {
        if (current != null) return
        worker.execute { if (current == null) engine.release() }
    }

    /** Synthesizes the next sentence, one at a time, in order. */
    private fun pump(reply: Reply) {
        if (reply.synthesizing || reply.texts.isEmpty() || current !== reply) return
        val text = reply.texts.removeFirst()
        reply.synthesizing = true
        val mine = reply.generation
        val n = ++reply.sentences
        val rid = reply.id
        worker.execute {
            val start = clock()
            val pcm =
                try {
                    engine.synthesize(text, reply.voice) { generation.get() != mine }
                } catch (_: Exception) {
                    null
                }
            val ms = clock() - start
            val audioMs = (pcm?.size ?: 0) * 1000L / PocketWarmUp.SAMPLE_RATE
            VoiceTrace.log { "pocket sentence id=$rid n=$n synth_ms=$ms audio_ms=$audioMs current=${generation.get() == mine}" }
            post { synthesized(mine, n, text, pcm) }
        }
    }

    private fun synthesized(
        mine: Int,
        n: Int,
        text: String,
        pcm: FloatArray?,
    ) {
        // The generation guard: a sentence of a stopped or replaced reply is dropped.
        if (generation.get() != mine) return
        val reply = current ?: return
        reply.synthesizing = false
        if (pcm == null) {
            current = null
            generation.incrementAndGet()
            output.stop()
            focus.abandon()
            onEvent?.invoke(ReplySpeechEvent(reply.id, ReplySpeechEvent.STOPPED, "system"))
            return
        }
        // The speech check, on the RAW PCM, before shaping and before play
        // (task 01a22e7c): a refused sentence is never played, not even in part.
        if (pcm.isNotEmpty()) {
            val verdict = PocketSpeechCheck.check(pcm, PocketWarmUp.SAMPLE_RATE)
            val reason = (verdict as? PocketSpeechCheck.Verdict.Refuse)?.reason
            val rid = reply.id
            val outcome = if (reason == null) "pass" else "refuse"
            VoiceTrace.log { "pocket speech_check id=$rid n=$n verdict=$outcome reason=${reason ?: "none"}" }
            if (reason != null) {
                refuse(reply, text)
                return
            }
        }
        val shaped = shaped(pcm)
        if (shaped.isNotEmpty()) {
            reply.scheduled++
            output.play(shaped) { post { played(mine) } }
            if (!reply.started) {
                reply.started = true
                onEvent?.invoke(ReplySpeechEvent(reply.id, ReplySpeechEvent.STARTED))
            }
        }
        pump(reply)
        finishIfDone(reply)
    }

    /**
     * Stops [reply] because sentence [text] failed the speech check: nothing
     * more of it plays, and `stopped`/`refused` carries [text] and every
     * sentence not yet synthesized, in order, for the system voice.
     */
    private fun refuse(
        reply: Reply,
        text: String,
    ) {
        val unspoken = listOf(text) + reply.texts + reply.parts.flush().filter { it.isNotBlank() }
        current = null
        generation.incrementAndGet()
        output.stop()
        focus.abandon()
        val event = ReplySpeechEvent(reply.id, ReplySpeechEvent.STOPPED, REASON_REFUSED, unspoken, reply.parts.nextSeq, reply.final)
        onEvent?.invoke(event)
    }

    private fun played(mine: Int) {
        if (generation.get() != mine) return
        val reply = current ?: return
        reply.played++
        finishIfDone(reply)
    }

    private fun finishIfDone(reply: Reply) {
        if (current !== reply || !reply.final || reply.synthesizing || reply.texts.isNotEmpty()) return
        if (reply.played < reply.scheduled) return
        current = null
        generation.incrementAndGet()
        focus.abandon()
        onEvent?.invoke(ReplySpeechEvent(reply.id, ReplySpeechEvent.FINISHED))
    }

    companion object {
        const val REASON_REPLACED = "replaced"

        /** A sentence failed [PocketSpeechCheck]; the event carries the unspoken texts. */
        const val REASON_REFUSED = "refused"

        /** The decoder's start-up frame, dropped from every sentence (one Mimi frame at 24 kHz). */
        const val STARTUP_MS = 80
        const val FADE_IN_MS = 10
        const val FADE_OUT_MS = 5

        /**
         * A sentence's PCM as it is played, as iOS `PocketSpeaker.shaped`:
         * each sentence is a fresh synthesis whose Mimi decoder starts from
         * zeroed state, so the first decoder frame is dropped, then a short
         * linear fade-in and fade-out, so no buffer starts or ends on a step.
         */
        fun shaped(
            samples: FloatArray,
            sampleRate: Int = PocketWarmUp.SAMPLE_RATE,
        ): FloatArray {
            val trim = sampleRate * STARTUP_MS / 1000
            if (samples.size <= trim) return FloatArray(0)
            val out = samples.copyOfRange(trim, samples.size)
            val fadeIn = minOf(sampleRate * FADE_IN_MS / 1000, out.size)
            for (i in 0 until fadeIn) out[i] *= i.toFloat() / fadeIn
            val fadeOut = minOf(sampleRate * FADE_OUT_MS / 1000, out.size)
            for (i in 0 until fadeOut) out[out.size - 1 - i] *= i.toFloat() / fadeOut
            return out
        }
    }
}

/**
 * An `AudioTrack`: 24 kHz mono float, USAGE_ASSISTANT / CONTENT_TYPE_SPEECH,
 * streamed. Buffers are written in order on one writer thread; each one's
 * `done` fires when the playback head passes its last frame.
 */
class AudioTrackOutput : PcmOutput {
    /** What the track is built with (task 01a22e7c: pinned by a test, so the format cannot drift from the synthesizer's). */
    data class Format(
        val encoding: Int,
        val sampleRate: Int,
        val channelMask: Int,
    )

    companion object {
        /** 32-bit float, the synthesizer's 24 kHz, mono: exactly what [PocketSynthesizer] produces. */
        val FORMAT = Format(AudioFormat.ENCODING_PCM_FLOAT, PocketSynthesizer.SAMPLE_RATE, AudioFormat.CHANNEL_OUT_MONO)
    }

    private val rate = FORMAT.sampleRate
    private val writer = Executors.newSingleThreadExecutor()
    private val watcher = Executors.newSingleThreadScheduledExecutor()
    private val epoch = AtomicInteger(0)
    private val marks = ArrayDeque<Pair<Long, () -> Unit>>()
    private var written = 0L

    private val track: AudioTrack =
        AudioTrack
            .Builder()
            .setAudioAttributes(
                AudioAttributes
                    .Builder()
                    .setUsage(AudioAttributes.USAGE_ASSISTANT)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build(),
            ).setAudioFormat(
                AudioFormat
                    .Builder()
                    .setEncoding(FORMAT.encoding)
                    .setSampleRate(FORMAT.sampleRate)
                    .setChannelMask(FORMAT.channelMask)
                    .build(),
            ).setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(rate * 4 / 2)
            .build()

    /** The format the track was built with, read back from it (tests). */
    internal fun builtFormat(): Format = Format(track.audioFormat, track.sampleRate, track.format.channelMask)

    init {
        watcher.scheduleWithFixedDelay({ fireDue() }, 20, 20, TimeUnit.MILLISECONDS)
    }

    override fun play(
        samples: FloatArray,
        done: () -> Unit,
    ) {
        val mine = epoch.get()
        writer.execute {
            if (epoch.get() != mine) return@execute
            if (track.playState != AudioTrack.PLAYSTATE_PLAYING) track.play()
            var offset = 0
            while (offset < samples.size && epoch.get() == mine) {
                val n = track.write(samples, offset, samples.size - offset, AudioTrack.WRITE_NON_BLOCKING)
                if (n < 0) break
                offset += n
                if (n == 0) Thread.sleep(10)
            }
            if (epoch.get() != mine) return@execute
            synchronized(marks) {
                written += samples.size
                marks.addLast(written to done)
            }
        }
    }

    private fun fireDue() {
        val head = track.playbackHeadPosition.toLong() and 0xffffffffL
        val due = mutableListOf<() -> Unit>()
        synchronized(marks) {
            while (marks.isNotEmpty() && marks.first().first <= head) due.add(marks.removeFirst().second)
        }
        due.forEach { it() }
    }

    /** Synchronous: the track is paused and flushed before this returns; the writer gives up its buffer. */
    override fun stop() {
        epoch.incrementAndGet()
        synchronized(marks) {
            marks.clear()
            written = 0
        }
        runCatching {
            track.pause()
            // A flushed track counts frames from zero again.
            track.flush()
        }
    }

    override fun release() {
        stop()
        writer.execute { track.release() }
        writer.shutdown()
        watcher.shutdownNow()
    }
}
