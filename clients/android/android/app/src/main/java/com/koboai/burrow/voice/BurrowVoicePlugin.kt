package com.koboai.burrow.voice

import android.Manifest
import android.content.ComponentCallbacks2
import android.content.Intent
import android.content.res.Configuration
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import com.getcapacitor.JSArray
import com.getcapacitor.JSObject
import com.getcapacitor.PermissionState
import com.getcapacitor.Plugin
import com.getcapacitor.PluginCall
import com.getcapacitor.PluginMethod
import com.getcapacitor.annotation.CapacitorPlugin
import com.getcapacitor.annotation.Permission
import com.getcapacitor.annotation.PermissionCallback
import com.koboai.burrow.BuildConfig
import com.koboai.burrow.voice.pocket.PocketManifest
import com.koboai.burrow.voice.pocket.PocketPlacement
import com.koboai.burrow.voice.pocket.PocketSpeaker
import com.koboai.burrow.voice.pocket.PocketVoice
import com.koboai.burrow.voice.pocket.PocketVoices
import org.json.JSONObject
import java.lang.ref.WeakReference
import java.util.Locale

/** The microphone grant, behind a seam for tests. */
interface MicPermission {
    /** "granted", "denied" or "undetermined": the iOS strings (JS acts only on "denied"). */
    fun status(): String

    /** Shows the system prompt; [done] gets whether it was granted. */
    fun request(
        call: PluginCall,
        done: (Boolean) -> Unit,
    )
}

/**
 * `BurrowVoice` (task 01a21e4a stage 1): the Voice tab on an Android phone
 * that can transcribe on the device. The mic's words are transcribed here and
 * the page sends them as text, as on iOS. Registered beside
 * `BurrowNativePlugin` in `MainActivity`, and exposed to the install's origin
 * by `NativeBridgeExposure.PLUGIN_IDS`.
 *
 * The contract is the iOS plugin's (`clients/ios/ios/App/App/Plugins/
 * BurrowVoicePlugin.swift`), names unchanged, because the page's JS
 * (`assets/js/lib/on_device_voice.js`, `hooks/voice_tab_native_runtime.js`)
 * checks only that the plugin is there. [METHODS] and [EVENTS] cover speech
 * input (stage 1), replies read by the system TextToSpeech (stage 2), and
 * Pocket TTS on the device (stage 3: `prepareModel`, `model`, the Pocket
 * rows in `voices`).
 *
 * ONE reply speaker is active at a time: [speaker] (system) or the Pocket
 * speaker ([pocket]). Every system stop (the
 * mic opening, the output device going away, a call, the app leaving the
 * foreground) reaches it.
 *
 * Every method hops to the main thread; the recognizer and the audio
 * callbacks live there.
 *
 * Never logs what was said, the reply, or a device name.
 */
@CapacitorPlugin(
    name = "BurrowVoice",
    permissions = [Permission(alias = BurrowVoicePlugin.MIC, strings = [Manifest.permission.RECORD_AUDIO])],
)
class BurrowVoicePlugin : Plugin() {
    // Seams: load() builds the real ones; tests set fakes and never call load().
    lateinit var transcriber: VoiceTranscribing
    lateinit var audio: VoiceAudioControl
    lateinit var micPermission: MicPermission
    var speaker: VoiceSpeaking = NoReplySpeaker
    var voiceCatalog: ReplyVoiceCatalog = NoVoices
    var languageTag: () -> String = { Locale.getDefault().toLanguageTag() }

    /** Pocket TTS; null where it is not wired (then no Pocket row and no Pocket speaker). */
    var pocket: PocketVoices? = null
    var isTestBuild: () -> Boolean = { BuildConfig.DEBUG }
    var openAppSettings: () -> Boolean = { false }

    /** Whether the screen is on (PowerManager.isInteractive): with it off, a fallback is announced aloud once. */
    var isInteractive: () -> Boolean = { true }

    /** Runs a method's body on the main thread. */
    var onMain: (() -> Unit) -> Unit = { task -> Handler(Looper.getMainLooper()).post(task) }

    /** Every event goes here; null sends it to the page. */
    var eventSink: ((String, JSObject) -> Unit)? = null

    private enum class Turn { IDLE, STARTING, LISTENING }

    private var turn = Turn.IDLE

    /** Bumped by every cancel and stop, so a start still waiting knows its turn was discarded meanwhile. */
    private var generation = 0

    /** The system permission prompt is up: the activity pauses under it, and that is not leaving Voice. */
    private var awaitingPermission = false
    private var permissionAnswer: ((Boolean) -> Unit)? = null

    /** The streamed reply in flight (`speakPart`), and the speaker reading it. */
    private var stream: String? = null
    private var streamSpeaker: VoiceSpeaking? = null

    /** The last streamed reply that was stopped: its later parts are dropped, never restarted from the middle. */
    private var droppedId: String? = null
    private var engine: AndroidTtsEngine? = null

    /** The streamed reply's part seq -> the reading speaker's seq (a spoken notice or a hand-off shifts it). */
    private var seqShift = 0

    /** The reply Pocket TTS is reading, and in which voice: a refusal mid-reply hands it to the system voice. */
    private var pocketReading: Pair<String, PocketVoice>? = null

    /** The last `voice` event sent: {chosen, speaking, reason}. */
    private var lastVoice: Triple<String?, String?, String?>? = null

    /** The spoken notice is said at most once per process. */
    private var spokenNoticeGiven = false

    override fun load() {
        val app = context.applicationContext
        live = WeakReference(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            if (!::transcriber.isInitialized) transcriber = OnDeviceTranscriber.forContext(app)
            if (!::audio.isInitialized) audio = SystemVoiceAudio(app)
        } else {
            if (!::transcriber.isInitialized) transcriber = OldOsTranscriber
            if (!::audio.isInitialized) audio = NoVoiceAudio
        }
        if (!::micPermission.isInitialized) micPermission = CapacitorMicPermission()
        if (speaker === NoReplySpeaker) {
            val tts = AndroidTtsEngine(app).also { engine = it }
            speaker = SystemReplySpeaker(tts, SystemReplyFocus(app)) { languageTag() }
            voiceCatalog = EngineVoiceCatalog(tts)
        }
        if (pocket == null) {
            pocket =
                PocketVoices.forContext(app) { data ->
                    emit("model", data)
                    modelChanged()
                }
        }
        isInteractive = { app.getSystemService(PowerManager::class.java)?.isInteractive != false }
        app.registerComponentCallbacks(
            object : ComponentCallbacks2 {
                override fun onTrimMemory(level: Int) {
                    onMain { pocket?.trim(level) }
                }

                override fun onConfigurationChanged(newConfig: Configuration) = Unit

                @Deprecated("Deprecated in Java")
                @Suppress("OVERRIDE_DEPRECATION")
                override fun onLowMemory() = Unit
            },
        )
        wireSystem()
        openAppSettings = {
            val intent =
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", app.packageName, null))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            runCatching { app.startActivity(intent) }.isSuccess
        }
    }

    private fun emit(
        name: String,
        data: JSObject,
    ) {
        if (name == "ended") VoiceTrace.log { "mic ended reason=${data.optString("reason")}" }
        if (name == "model") VoiceTrace.log { "model state=${data.optString("state")} received=${data.optLong("received")}" }
        val sink = eventSink
        if (sink != null) sink(name, data) else notifyListeners(name, data)
    }

    /** Routes the speaker's events to the page and watches for the reply's output device going away. */
    fun wireSystem() {
        speaker.onEvent = { event -> onSpeech(event) }
        pocket?.speakerOrNull?.onEvent = { event -> onSpeech(event) }
        audio.watchOutputLoss { stopEverything(REASON_ROUTE_LOST) }
    }

    private fun onSpeech(event: ReplySpeechEvent) {
        val reading = pocketReading
        if (reading != null && reading.first == event.id) {
            if (event.state == ReplySpeechEvent.STOPPED && event.reason == PocketSpeaker.REASON_REFUSED) {
                if (handOff(event, reading.second)) return
            }
            val ended = event.state == ReplySpeechEvent.FINISHED || event.state == ReplySpeechEvent.STOPPED
            if (ended) pocketReading = null
        }
        VoiceTrace.log { "speech id=${event.id} state=${event.state} reason=${event.reason ?: "-"}" }
        emit("speech", event.data())
        val ended = event.state == ReplySpeechEvent.FINISHED || event.state == ReplySpeechEvent.STOPPED
        if (ended && stream == event.id) {
            stream = null
            streamSpeaker = null
            if (event.state == ReplySpeechEvent.STOPPED) droppedId = event.id
        }
    }

    private val audioListener =
        object : VoiceAudioListener {
            override fun onInterrupted() = stopEverything(REASON_INTERRUPTED)

            override fun onRouteChanged() {
                if (turn == Turn.LISTENING) emitRoute()
            }
        }

    // MARK: Methods

    /** `{onDeviceSpeech, reason, locale, testBuild, micPermission}`, the iOS `capabilityPayload`. */
    @PluginMethod
    fun capabilities(call: PluginCall) {
        onMain { capabilityPayload { call.resolve(it) } }
    }

    /** Asks the system for the speech model (`assets_missing`), then resolves the fresh `capabilities()`. */
    @PluginMethod
    fun prepare(call: PluginCall) {
        onMain { transcriber.prepare { capabilityPayload { call.resolve(it) } } }
    }

    /**
     * Opens the mic -> `{started: true, route}` or `{started: false, reason}`.
     * Always stops the reply first (barge-in). Refusals:
     * - `mic_in_use`: a call or a meeting holds the audio, or another client records;
     * - `mic_permission_denied` (with `micPermission: "denied"`);
     * - `busy`: a turn is already open;
     * - `start_failed`, `cancelled`.
     */
    @PluginMethod
    fun start(call: PluginCall) {
        onMain { startTurn(call) { call.resolve(it) } }
    }

    /**
     * Release: closes the mic, then `final {text}` and `ended {reason:
     * "released"}`; with no words, only `ended {reason: "no_words"}`.
     * Resolves `{text}`.
     */
    @PluginMethod
    fun stop(call: PluginCall) {
        onMain { stopTurn { call.resolve(it) } }
    }

    /** Slide-off: discards the turn. Sends no event. */
    @PluginMethod
    fun cancel(call: PluginCall) {
        onMain {
            cancelTurn()
            call.resolve()
        }
    }

    /** The app's page in Settings, for the permission card. */
    @PluginMethod
    fun openSettings(call: PluginCall) {
        onMain { call.resolve(JSObject().put("opened", openAppSettings())) }
    }

    /**
     * `{voice}`: the iPhone keeps the Voice tab's reply-voice pick for turns
     * started from its Voice control or widget (task 01a21e75). Android has
     * no such surface yet, so it only resolves; the page keeps its own pick.
     */
    @PluginMethod
    fun rememberVoice(call: PluginCall) {
        call.resolve()
    }

    /**
     * `{id, text, voice?}`: reads the reply in `voice` (an id from `voices`)
     * or, without one, the best installed voice. Resolves `{spoken: true,
     * voice, fellBack}`; `fellBack` is true when the requested voice is not on
     * the phone and the default read it instead. Refused while the mic is open
     * (`listening`) and during a call (`mic_in_use`, with `unheard`).
     */
    @PluginMethod
    fun speak(call: PluginCall) {
        val id = call.getString("id")
        val text = call.getString("text")
        if (id.isNullOrEmpty() || text == null) return call.reject("id and text are required")
        val voice = call.getString("voice")
        onMain { call.resolve(speakReply(id, text, voice)) }
    }

    /**
     * `{id, seq, text, final, voice?}`: one sentence of a streamed reply. The
     * first part opens the reply and resolves as `speak` does; later parts of
     * the same id resolve `{spoken: true}`. Parts of a reply that was stopped
     * (the mic, a route loss) resolve `{spoken: false, reason: "stopped"}` and
     * are never spoken.
     */
    @PluginMethod
    fun speakPart(call: PluginCall) {
        val id = call.getString("id")
        val text = call.getString("text")
        if (id.isNullOrEmpty() || text == null) return call.reject("id and text are required")
        val seq = call.getInt("seq") ?: 0
        val final = call.getBoolean("final") ?: false
        val voice = call.getString("voice")
        onMain { call.resolve(speakPart(id, seq, text, final, voice)) }
    }

    /** `{reason?}`: stops the reply (`speech {state: "stopped", reason}`). */
    @PluginMethod
    fun stopSpeaking(call: PluginCall) {
        val reason = call.getString("reason") ?: "stopped"
        onMain {
            stopSpeakers(reason)
            call.resolve()
        }
    }

    /**
     * `{voices: [{id, name, quality, language, model?}], default}`: the Pocket
     * TTS rows first (where the gate allows and the language is English), then
     * the installed system voices, best first. `default` stays the best SYSTEM
     * voice: picking Pocket starts a 209 MB download.
     */
    @PluginMethod
    fun voices(call: PluginCall) {
        onMain { call.resolve(voiceList()) }
    }

    /**
     * `{voice?}`: starts the Pocket TTS download (and load) for the picked
     * voice; resolves `{state, received, total, reason}`, or `{state:
     * "absent", reason}` where the gate says no. `model` events follow on
     * each state change and progress step.
     */
    @PluginMethod
    fun prepareModel(call: PluginCall) {
        val voice = call.getString("voice")
        onMain { call.resolve(prepareModel(voice)) }
    }

    // MARK: Replies

    fun prepareModel(voice: String?): JSObject =
        pocket?.prepareModel(voice)
            ?: JSObject()
                .put("state", "absent")
                .put("received", 0)
                .put("total", 0)
                .put("reason", "unsupported")

    fun voiceList(): JSObject {
        val voices = ReplyVoicePicker.voices(languageTag(), voiceCatalog.installedVoices())
        val rows = JSArray()
        pocket?.rows(languageTag())?.forEach { rows.put(it) }
        voices.forEach { rows.put(it.data()) }
        return JSObject().put("voices", rows).put("default", voices.firstOrNull()?.id ?: JSONObject.NULL)
    }

    fun speakReply(
        id: String,
        text: String,
        requested: String? = null,
    ): JSObject {
        val size = text.length
        VoiceTrace.log { "speak id=$id chars=$size" }
        refuseReply(id)?.let { return it }
        val chosen = choose(requested)
        trace(id, chosen)
        chosen.speaker.unavailableReason(chosen.voice)?.let {
            reportVoice(chosen.requested, null, VOICE_NO_TTS)
            return unheard(id, it)
        }
        reportVoice(chosen.requested, chosen.voice, chosen.voiceReason)
        activate(chosen.speaker)
        stream = null
        streamSpeaker = null
        reading(id, chosen)
        val notice = spokenNotice(chosen)
        if (notice == null) {
            chosen.speaker.speak(id, text, chosen.voice)
        } else {
            chosen.speaker.begin(id, chosen.voice)
            chosen.speaker.append(id, 0, notice)
            chosen.speaker.append(id, 1, text)
            chosen.speaker.finish(id)
        }
        val result = JSObject().put("spoken", true).put("voice", chosen.voice ?: JSONObject.NULL).put("fellBack", chosen.fellBack)
        chosen.reason?.let { result.put("reason", it) }
        return result
    }

    fun speakPart(
        id: String,
        seq: Int,
        text: String,
        final: Boolean,
        requested: String? = null,
    ): JSObject {
        val size = text.length
        VoiceTrace.log { "part id=$id seq=$seq final=$final chars=$size" }
        val reading = streamSpeaker
        if (stream == id && reading != null) {
            reading.append(id, seq + seqShift, text)
            if (final) reading.finish(id)
            return JSObject().put("spoken", true)
        }
        if (droppedId == id) return JSObject().put("spoken", false).put("reason", "stopped")
        refuseReply(id)?.let { return it }
        val chosen = choose(requested)
        trace(id, chosen)
        chosen.speaker.unavailableReason(chosen.voice)?.let {
            reportVoice(chosen.requested, null, VOICE_NO_TTS)
            return unheard(id, it)
        }
        reportVoice(chosen.requested, chosen.voice, chosen.voiceReason)
        activate(chosen.speaker)
        chosen.speaker.begin(id, chosen.voice)
        stream = id
        streamSpeaker = chosen.speaker
        reading(id, chosen)
        val notice = spokenNotice(chosen)
        seqShift = 0
        if (notice != null) {
            chosen.speaker.append(id, 0, notice)
            seqShift = 1
        }
        chosen.speaker.append(id, seq + seqShift, text)
        if (final) chosen.speaker.finish(id)
        return JSObject()
            .put("spoken", true)
            .put("voice", chosen.voice ?: JSONObject.NULL)
            .put("fellBack", chosen.fellBack)
            .put("reason", chosen.reason ?: JSONObject.NULL)
    }

    private fun trace(
        id: String,
        chosen: Choice,
    ) {
        val engine = if (chosen.speaker === speaker) "system" else "pocket"
        val voice = chosen.voice ?: "-"
        val why = chosen.reason ?: "-"
        VoiceTrace.log { "choose id=$id voice=$voice fellBack=${chosen.fellBack} reason=$why speaker=$engine" }
    }

    private class Choice(
        val speaker: VoiceSpeaking,
        val voice: String?,
        val fellBack: Boolean,
        /** The speak result's `reason`, unchanged for older JS. */
        val reason: String?,
        /** The voice asked for (the `voice` event's `chosen`). */
        val requested: String?,
        /** The `voice` event's reason; null when [voice] is the one asked for. */
        val voiceReason: String? = null,
        /** The Pocket voice reading, when [speaker] is Pocket's. */
        val pocketVoice: PocketVoice? = null,
    )

    /**
     * The voice for a reply and the speaker that reads it. Picking Pocket TTS
     * before its model is ready starts the download; the best system voice
     * reads this reply meanwhile, with `fellBack` and `model_not_ready` (or
     * `unsupported` where the gate says no).
     */
    private fun choose(requested: String?): Choice {
        val installed = voiceCatalog.installedVoices()
        if (PocketManifest.isPocket(requested)) {
            val best = ReplyVoicePicker.best(languageTag(), installed)?.id
            val voice =
                PocketManifest.voiceFor(requested)
                    ?: return Choice(speaker, best, true, "unknown_voice", requested, VOICE_UNSUPPORTED)
            val voices = pocket
            // Refused on this phone (task 01a22e7c): straight to the system voice, no Pocket attempt.
            if (voices != null && voices.refused(voice)) {
                return Choice(speaker, best, true, VOICE_REFUSED, requested, VOICE_REFUSED)
            }
            return when (voices?.availability(voice) ?: PocketVoices.Availability.UNSUPPORTED) {
                PocketVoices.Availability.READY ->
                    Choice(voices!!.speaker().also { wire(it) }, voice.id, false, null, requested, null, voice)
                PocketVoices.Availability.NOT_READY -> {
                    // A failed download is not retried behind the reader's back: the pick (Retry) does that.
                    val failure = voices!!.failure(voice)
                    if (failure == null) voices.prepare(voice)
                    Choice(speaker, best, true, "model_not_ready", requested, notReadyReason(failure))
                }
                PocketVoices.Availability.UNSUPPORTED -> Choice(speaker, best, true, "unsupported", requested, VOICE_UNSUPPORTED)
            }
        }
        val (voice, fellBack) = ReplyVoicePicker.resolve(requested, languageTag(), installed)
        return Choice(speaker, voice?.id, fellBack, null, requested ?: voice?.id)
    }

    /**
     * Sends `voice {chosen, speaking, reason}` (task 01a22e7c) whenever the
     * voice reading differs from the one asked for, and once more when they
     * match again. A reply in the voice asked for, after one that was too,
     * sends nothing.
     */
    private fun reportVoice(
        chosen: String?,
        speaking: String?,
        reason: String?,
    ) {
        val next = Triple(chosen, speaking, reason)
        val last = lastVoice
        if (next == last) return
        lastVoice = next
        if (reason == null && last?.third == null) return
        VoiceTrace.log { "voice chosen=${chosen ?: "-"} speaking=${speaking ?: "-"} reason=${reason ?: "-"}" }
        val data =
            JSObject()
                .put("chosen", chosen ?: JSONObject.NULL)
                .put("speaking", speaking ?: JSONObject.NULL)
                .put("reason", reason ?: JSONObject.NULL)
        emit("voice", data)
    }

    /** A `model` event: a Pocket voice reported not ready (or not downloaded) that now is sends `voice` with no reason. */
    fun modelChanged() {
        val (chosen, _, reason) = lastVoice ?: return
        if (reason != VOICE_MODEL_NOT_READY && reason != VOICE_DOWNLOAD_FAILED) return
        val voice = PocketManifest.voiceFor(chosen) ?: return
        val voices = pocket ?: return
        if (voices.availability(voice) == PocketVoices.Availability.READY && !voices.refused(voice)) {
            reportVoice(chosen, voice.id, null)
        }
    }

    private fun reading(
        id: String,
        chosen: Choice,
    ) {
        pocketReading = chosen.pocketVoice?.let { id to it }
    }

    /**
     * "I'll answer with the system voice." before the reply, once per process,
     * when a fallback begins while the screen is off (01a223a2's rule).
     */
    private fun spokenNotice(chosen: Choice): String? {
        if (chosen.voiceReason == null || chosen.speaker !== speaker) return null
        return spokenNotice()
    }

    private fun spokenNotice(): String? {
        if (spokenNoticeGiven || isInteractive()) return null
        spokenNoticeGiven = true
        return SPOKEN_NOTICE
    }

    /**
     * Pocket refused a sentence of reply [ReplySpeechEvent.id] mid-reply
     * (task 01a22e7c): the refusal is remembered, the system voice reads what
     * was not spoken and every later part, and nothing of the refused audio
     * played. False when no system voice can read it either (`no_tts`): the
     * stop then goes to the page as it is.
     */
    private fun handOff(
        event: ReplySpeechEvent,
        voice: PocketVoice,
    ): Boolean {
        pocketReading = null
        pocket?.recordRefusal(voice)
        val best = ReplyVoicePicker.best(languageTag(), voiceCatalog.installedVoices())?.id
        if (speaker.unavailableReason(best) != null) {
            reportVoice(voice.id, null, VOICE_NO_TTS)
            return false
        }
        reportVoice(voice.id, best, VOICE_REFUSED)
        VoiceTrace.log { "handoff id=${event.id} sentences=${event.unspoken.size} final=${event.final}" }
        val lines = listOfNotNull(spokenNotice()) + event.unspoken
        speaker.begin(event.id, best)
        lines.forEachIndexed { i, line -> speaker.append(event.id, i, line) }
        val streaming = stream == event.id
        if (streaming) {
            streamSpeaker = speaker
            seqShift = lines.size - event.nextSeq
        }
        if (event.final || !streaming) speaker.finish(event.id)
        return true
    }

    private fun wire(reader: VoiceSpeaking) {
        if (reader.onEvent == null) reader.onEvent = { event -> onSpeech(event) }
    }

    /** Makes [reader] the one active speaker: the other stops (`replaced`). */
    private fun activate(reader: VoiceSpeaking) {
        if (reader !== speaker) speaker.stop(REASON_REPLACED)
        pocket?.speakerOrNull?.let { if (it !== reader) it.stop(REASON_REPLACED) }
    }

    /** Stops whichever reply voice is playing (the other is idle and sends nothing). */
    private fun stopSpeakers(reason: String) {
        speaker.stop(reason)
        pocket?.speakerOrNull?.stop(reason)
    }

    /** The refusals shared by `speak` and `speakPart`; null when the reply may play. */
    private fun refuseReply(id: String): JSObject? {
        if (turn != Turn.IDLE) return JSObject().put("spoken", false).put("reason", "listening")
        if (audio.inCall) return unheard(id, "mic_in_use")
        return null
    }

    private fun unheard(
        id: String,
        reason: String,
    ): JSObject {
        emit("speech", ReplySpeechEvent(id, ReplySpeechEvent.UNHEARD, reason).data())
        return JSObject().put("spoken", false).put("reason", reason)
    }

    // MARK: Turn

    fun capabilityPayload(done: (JSObject) -> Unit) {
        transcriber.capabilityInputs { inputs ->
            val capability = VoiceCapability.decide(inputs)
            done(
                JSObject()
                    .put("onDeviceSpeech", capability.onDeviceSpeech)
                    .put("reason", capability.reason ?: JSONObject.NULL)
                    .put("locale", capability.locale ?: JSONObject.NULL)
                    .put("testBuild", isTestBuild())
                    .put("micPermission", micPermission.status()),
            )
        }
    }

    fun startTurn(
        call: PluginCall,
        done: (JSObject) -> Unit,
    ) {
        VoiceTrace.log { "mic start turn=$turn" }
        stopSpeakers(REASON_MIC_OPENED)
        if (turn != Turn.IDLE) return done(refusal("busy"))
        if (audio.inCall || audio.othersRecording) return done(refusal("mic_in_use"))
        turn = Turn.STARTING
        val mine = generation
        when (micPermission.status()) {
            GRANTED -> open(mine, done)
            DENIED -> {
                turn = Turn.IDLE
                done(permissionDenied())
            }
            else -> {
                awaitingPermission = true
                micPermission.request(call) { granted ->
                    awaitingPermission = false
                    when {
                        generation != mine -> done(refusal("cancelled"))
                        granted -> open(mine, done)
                        else -> {
                            turn = Turn.IDLE
                            done(permissionDenied())
                        }
                    }
                }
            }
        }
    }

    private fun open(
        mine: Int,
        done: (JSObject) -> Unit,
    ) {
        val started =
            transcriber.start(
                onPartial = { text -> if (generation == mine) emit("partial", JSObject().put("text", text)) },
                onFailure = { reason -> if (generation == mine) stopEverything(reason) },
            )
        if (!started) {
            turn = Turn.IDLE
            return done(refusal("start_failed"))
        }
        audio.beginCapture(audioListener)
        turn = Turn.LISTENING
        emitRoute()
        done(JSObject().put("started", true).put("route", audio.routeLabel ?: JSONObject.NULL))
    }

    fun stopTurn(done: (JSObject) -> Unit) {
        when (turn) {
            Turn.IDLE -> done(JSObject().put("text", ""))
            Turn.STARTING -> {
                // Released before the mic opened: nothing was heard.
                cancelTurn()
                emit("ended", JSObject().put("reason", "no_words"))
                done(JSObject().put("text", ""))
            }
            Turn.LISTENING -> {
                turn = Turn.IDLE
                generation++
                transcriber.finish { raw ->
                    val text = raw.trim()
                    // A new turn may already hold the capture.
                    if (turn == Turn.IDLE) audio.endCapture()
                    if (text.isEmpty()) {
                        emit("ended", JSObject().put("reason", "no_words"))
                    } else {
                        emit("final", JSObject().put("text", text))
                        emit("ended", JSObject().put("reason", "released"))
                    }
                    done(JSObject().put("text", text))
                }
            }
        }
    }

    fun cancelTurn() {
        if (turn == Turn.IDLE) return
        generation++
        turn = Turn.IDLE
        transcriber.cancel()
        audio.endCapture()
    }

    /** Stops the reply and discards any turn, with [reason] (iOS `stopEverything`). */
    private fun stopEverything(reason: String) {
        stopSpeakers(reason)
        endTurn(reason)
    }

    /** Discards any turn, with [reason]; the reply is left alone. */
    private fun endTurn(reason: String) {
        if (turn == Turn.IDLE) return
        cancelTurn()
        emit("ended", JSObject().put("reason", reason))
    }

    private fun emitRoute() {
        emit("route", JSObject().put("label", audio.routeLabel ?: JSONObject.NULL))
    }

    private fun refusal(reason: String): JSObject = JSObject().put("started", false).put("reason", reason)

    private fun permissionDenied(): JSObject = refusal("mic_permission_denied").put("micPermission", DENIED)

    // MARK: Lifecycle

    /**
     * Leaving the app stops the turn natively: the page's JS may already be
     * suspended. A pause (the permission prompt, split screen) ends only the
     * turn; going to the background (`onStop`) also stops the reply.
     */
    public override fun handleOnPause() {
        if (!awaitingPermission) endTurn(REASON_BACKGROUND)
    }

    public override fun handleOnStop() {
        stopEverything(REASON_BACKGROUND)
    }

    public override fun handleOnDestroy() {
        stopEverything(REASON_BACKGROUND)
        audio.unwatchOutputLoss()
        engine?.shutdown()
        engine = null
    }

    // MARK: Permission

    @Suppress("UNUSED_PARAMETER") // Capacitor calls it with the saved call
    @PermissionCallback
    private fun micPermissionResult(call: PluginCall) {
        val answer = permissionAnswer ?: return
        permissionAnswer = null
        answer(getPermissionState(MIC) == PermissionState.GRANTED)
    }

    private inner class CapacitorMicPermission : MicPermission {
        override fun status(): String =
            when (getPermissionState(MIC)) {
                PermissionState.GRANTED -> GRANTED
                PermissionState.DENIED -> DENIED
                else -> "undetermined"
            }

        override fun request(
            call: PluginCall,
            done: (Boolean) -> Unit,
        ) {
            permissionAnswer = done
            requestPermissionForAlias(MIC, call, "micPermissionResult")
        }
    }

    companion object {
        /** The loaded plugin, for the debug-only VOICE receiver (src/debug). */
        @Volatile
        internal var live: WeakReference<BurrowVoicePlugin>? = null

        const val MIC = "microphone"
        private const val GRANTED = "granted"
        private const val DENIED = "denied"
        const val REASON_MIC_OPENED = "mic_opened"
        const val REASON_BACKGROUND = "background"
        const val REASON_INTERRUPTED = "interrupted"
        const val REASON_ROUTE_LOST = "route_lost"
        const val REASON_REPLACED = "replaced"

        /** The `voice` event's reasons (task 01a22e7c). */
        const val VOICE_MODEL_NOT_READY = "model_not_ready"
        const val VOICE_DOWNLOAD_FAILED = "download_failed"
        const val VOICE_REFUSED = "refused"
        const val VOICE_UNSUPPORTED = "unsupported"
        const val VOICE_NO_TTS = "no_tts"
        val VOICE_REASONS = listOf(VOICE_MODEL_NOT_READY, VOICE_DOWNLOAD_FAILED, VOICE_REFUSED, VOICE_UNSUPPORTED, VOICE_NO_TTS)

        /** Said once per process, before the reply, when a fallback begins with the screen off. */
        const val SPOKEN_NOTICE = "I'll answer with the system voice."

        /** A failed store's reason -> the `voice` event's: a failed speech check is `refused`, anything else `download_failed`. */
        fun notReadyReason(failure: String?): String =
            when (failure) {
                null -> VOICE_MODEL_NOT_READY
                PocketPlacement.FAILED_REASON -> VOICE_REFUSED
                else -> VOICE_DOWNLOAD_FAILED
            }

        /** The `@PluginMethod`s, in the iOS names (BurrowVoiceMethodsTest pins both). */
        val METHODS =
            listOf(
                "capabilities",
                "prepare",
                "start",
                "stop",
                "cancel",
                "openSettings",
                "rememberVoice",
                "speak",
                "speakPart",
                "stopSpeaking",
                "voices",
                "prepareModel",
            )

        /** The events this plugin sends, in the iOS names. */
        val EVENTS = listOf("partial", "final", "ended", "route", "speech", "model", "voice")
    }
}

/** Below API 31 there is no on-device recognizer: `os_too_old`, and today's Voice tab stays. */
object OldOsTranscriber : VoiceTranscribing {
    override fun capabilityInputs(done: (VoiceCapabilityInputs) -> Unit) = done(VoiceCapabilityInputs(Build.VERSION.SDK_INT))

    override fun prepare(done: () -> Unit) = done()

    override fun start(
        onPartial: (String) -> Unit,
        onFailure: (String) -> Unit,
    ): Boolean = false

    override fun finish(done: (String) -> Unit) = done("")

    override fun cancel() = Unit
}

object NoVoices : ReplyVoiceCatalog {
    override fun installedVoices(): List<ReplyVoice> = emptyList()
}

object NoVoiceAudio : VoiceAudioControl {
    override val inCall = false
    override val othersRecording = false
    override val routeLabel: String? = null

    override fun beginCapture(listener: VoiceAudioListener) = Unit

    override fun endCapture() = Unit

    override fun watchOutputLoss(onLost: () -> Unit) = Unit

    override fun unwatchOutputLoss() = Unit
}
