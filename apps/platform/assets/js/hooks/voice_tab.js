// VoiceTab — hold-to-talk on the Voice tab (task 01a1557a-eab7 stage 3).
//
// Mounted on #voice-area (PlatformWeb.Components.Voice.voice_area/1). It owns
// the microphone and the LiveKit room; the server (PlatformWeb.VoiceLive)
// owns every word on screen and decides the talk state from what this hook
// pushes.
//
// ## The failure this is written against
//
// A screen that says "listening" while nothing is captured (the warning in
// meeting_push_to_talk.js). So `voice_press`, the event that makes the server
// render "listening…", is pushed only once the LOCAL mic publication is
// unmuted and its MediaStreamTrack is `live`. Until then nothing is pushed.
//
// ## Flow
//
//   1. First press: getUserMedia asks for the mic. Refused -> push
//      `voice_mic_blocked` (the server renders the blocked line) and NOTHING
//      else: no voice_start, no voice_press.
//   2. Granted -> push `voice_start`; the reply carries {ok, token, url, room}.
//      Connect, publish the mic and keep it MUTED outside a turn.
//   3. A turn: unmute, check the track is live, push `voice_press`; at the end
//      mute and push `voice_release` {duration_ms}.
//
// ## A press never fails silently
//
// Every way a press can end before `voice_press` that is not a refusal pushes
// `voice_mic_failed` {reason}, and the server renders "Couldn't start the
// microphone. Hold to try again.":
//
//   * no_api: navigator.mediaDevices or getUserMedia is missing (settings
//     cannot fix that, so it is not the blocked line);
//   * timeout: getUserMedia did not settle within MIC_TIMEOUT_MS (seen in
//     WKWebView). A stream that arrives later has its tracks stopped and
//     records permission as granted; a timeout never records a refusal;
//   * not_live: the published track is not live after unmute;
//   * reply_timeout: no voice_start reply within MIC_TIMEOUT_MS.
//
// None of them pushes voice_press, and the next press starts a fresh attempt.
// MIC_TIMEOUT_MS is 10s: a granted getUserMedia resolves well under a second,
// but the first iOS microphone prompt holds the promise until it is answered.
//
// ## Hold vs tap (master-mobile.html :1074-1169)
//
// pointerdown starts the turn. At pointerup, a press of HOLD_MS or longer
// ends it; a shorter tap leaves it toggled on (`voice_toggled`) and the next
// tap ends it. pointercancel ends it. Pointer capture, as
// meeting_push_to_talk.js takes it. Keyboard, on #mic only (the listeners are
// on this element, so a key pressed with focus elsewhere never reaches them):
// Space down/up holds, repeats ignored; Enter toggles. No global key listener.
//
// ## Captions: the `voice:caption` seam
//
// LiveKit TranscriptionReceived is re-dispatched as a DOM CustomEvent
// `voice:caption` {identity, text, final, id}. The hook listens for that event
// whether or not a room is connected and pushes FINAL segments only, as
// `voice_turn` {who, text, at, final: true, segment_id}: who "me" for identity
// "user:<self>", "agent" for "agent:<partner id>"; anything else is ignored.
// `segment_id` is the LiveKit segment id (null when the caption has none); the
// server posts each turn into the DM and dedupes a re-delivered segment id. The seam is deliberate,
// so a browser test can inject captions without a worker.
//
// ## On the device (task 01a20dc5 stage 3)
//
// In the iOS app, on an iPhone whose `BurrowVoice` plugin can transcribe on
// the device (`onDeviceVoiceCapability()`, lib/on_device_voice.js), mounted()
// pushes `voice_native_ready` and sets `this._native`. From then on a press
// NEVER calls getUserMedia, `voice_start` or a LiveKit Room:
//
//   * press -> `plugin.start()` (which stops any reply first). `{started:
//     true}` pushes `voice_native_mic {state: "held"}` (and "toggled" for a
//     tap); a refusal pushes `voice_native_mic {state: "in_use"}`,
//     `voice_native_permission {mic: "denied"}` or `voice_mic_failed`.
//   * `partial` events write the words still forming into
//     #voice-native-pending with textContent (never innerHTML).
//   * release -> `plugin.stop()` -> "Sending" -> `voice_native_turn {text,
//     client_turn_id}` with a reply, under MIC_TIMEOUT_MS. ok: the pending
//     words go (the server's confirmed turn takes their place). Not ok, a
//     timeout or the socket down: "Not sent" with Retry, which resends the
//     SAME client_turn_id (the server posts it once). No words: "No words
//     heard" for NO_WORDS_MS, nothing pushed.
//   * The pointer leaving the mic, or a vertical drag from it, while held
//     cancels the turn (`plugin.cancel()`); nothing is sent.
//   * A turn is capped at TURN_CAP_MS: "10 seconds left" at TURN_WARN_MS,
//     then it sends as if released.
//   * `voice_native_speak` -> `plugin.speak`; `voice_native_stop` -> cancel
//     and `stopSpeaking`; the plugin's `speech` and `route` events are pushed
//     back as `voice_native_speaking` and `voice_native_route`.
//
// Mic release (the core #289 rule): `_disconnect()` (destroyed(), a
// `voice_disconnect`) also cancels the native turn and stops speaking, a
// `start()` that resolves after `_connGen` moved is cancelled at once, and
// the page going hidden (visibilitychange, pagehide) does the same. Nothing
// here touches the meetings plugin. Transcript and reply text are never
// logged.
//
// ## In the Burrow Mac app (task 01a22e19)
//
// The Mac app marks its window with `window.BurrowDesktop` (never a forged
// `window.Capacitor`). Inside it this hook NEVER calls getUserMedia, pushes
// `voice_start` or builds a LiveKit Room, whatever the bridge says: a bridge
// that is missing, throws, hangs or whose island fails to load is
// `voice_native_ready {available: false, reason: "bridge_missing", host:
// "macos"}`, and VoiceLive draws "Voice isn't available in this version of
// the app." A press on an `aria-disabled` mic (a Mac notice is up) only
// re-announces the notice: the live region is cleared, then its text is set
// again on the next animation frame, because a live region does not
// re-announce identical text.

import { Room, RoomEvent, Track } from "livekit-client"
import { paintBars } from "./lib/ptt_waveform"
import {
  announceActiveDevice,
  handleDevicesChanged,
  preferredDeviceId,
  registerRoom,
  roomDefaults,
  seedInUse,
  unregisterRoom,
} from "../lib/media_devices"
import {
  CAPTION_EVENT,
  HOLD_MS,
  MIC_TIMEOUT_MS,
  NO_WORDS_MS,
  TIMED_OUT,
  TURN_CAP_MS,
  TURN_WARN_MS,
  localClock,
  now,
  withTimeout,
} from "./voice_tab_shared"

export { CAPTION_EVENT, HOLD_MS, MIC_TIMEOUT_MS, NO_WORDS_MS, TURN_CAP_MS, TURN_WARN_MS }

export const VOICE_NATIVE_ISLAND = "/assets/js/voice_native_island.js"

// Loads the voice_native island (its script sets window.__burrowVoiceNative),
// only inside the native app with the BurrowVoice plugin registered; the real
// question (can this phone transcribe?) is onDeviceVoiceCapability() there.
// Off the app it resolves null; any throw or a failed load is "not available".
function loadVoiceNative() {
  return new Promise((resolve, reject) => {
    const cap = window.Capacitor
    const capacitor = cap && cap.isNativePlatform && cap.isNativePlatform() === true && cap.Plugins && cap.Plugins.BurrowVoice
    if (!capacitor && !desktopHost()) return resolve(null)
    const ready = () => window.__burrowVoiceNative && resolve(window.__burrowVoiceNative)
    if (ready()) return
    const script = document.createElement("script")
    script.src = VOICE_NATIVE_ISLAND
    script.onload = () => ready() || reject()
    script.onerror = reject
    document.head.appendChild(script)
  })
}

// Inside the Burrow Mac app's window (with or without a working bridge).
function desktopHost() {
  return typeof window !== "undefined" && !!window.BurrowDesktop && typeof window.BurrowDesktop === "object"
}

export const DESKTOP_NOTICE_TEXT = "voice-desktop-notice-text"

function ariaDisabled(mic) {
  return !!mic && typeof mic.getAttribute === "function" && mic.getAttribute("aria-disabled") === "true"
}

const LEFT = Symbol("left during connect")
const METER_MS = 90
const SILENCE = 128

function stopTracks(stream) {
  if (stream && typeof stream.getTracks === "function") {
    stream.getTracks().forEach((t) => t.stop())
  }
}

function micOf(event) {
  const t = event && event.target
  if (!t) return null
  if (t.id === "mic") return t
  return typeof t.closest === "function" ? t.closest("#mic") : null
}

const VoiceTab = {
  mounted() {
    this._phase = "idle" // idle | arming | live
    this._seq = 0
    this._attempt = 0
    this._toggled = false
    this._downInTurn = false
    this._spaceHeld = false
    this._pressAt = 0
    this._turnAt = 0
    this._permission = null
    this._room = null
    this._pub = null
    // Bumped by every _disconnect(): a _connect still awaiting the server or
    // LiveKit when the user leaves sees it changed and releases its room.
    this._connGen = 0
    this._meterTimer = null
    this._analyser = null
    this._downAt = null
    this._desktop = desktopHost()

    this._onPointerDown = (e) => this._pointerDown(e)
    this._onPointerUp = (e) => this._pointerUp(e)
    this._onPointerCancel = (e) => this._pointerCancel(e)
    this._onKeyDown = (e) => this._keyDown(e)
    this._onKeyUp = (e) => this._keyUp(e)
    this._onCaption = (e) => this._caption(e)

    this.el.addEventListener("pointerdown", this._onPointerDown)
    this.el.addEventListener("pointerup", this._onPointerUp)
    this.el.addEventListener("pointercancel", this._onPointerCancel)
    this.el.addEventListener("keydown", this._onKeyDown)
    this.el.addEventListener("keyup", this._onKeyUp)
    document.addEventListener(CAPTION_EVENT, this._onCaption)

    this.handleEvent("voice_disconnect", () => this._disconnect())
    this.handleEvent("voice_reset", () => this._abandon())
    this.handleEvent("voice_focus_mic", () => {
      const mic = this._mic()
      if (mic && typeof mic.focus === "function") mic.focus()
    })

    this._pinTranscript()
    this._probe = this._probeNative()
  },

  destroyed() {
    this.el.removeEventListener("pointerdown", this._onPointerDown)
    this.el.removeEventListener("pointerup", this._onPointerUp)
    this.el.removeEventListener("pointercancel", this._onPointerCancel)
    this.el.removeEventListener("keydown", this._onKeyDown)
    this.el.removeEventListener("keyup", this._onKeyUp)
    document.removeEventListener(CAPTION_EVENT, this._onCaption)
    if (this._observer) this._observer.disconnect()
    this._destroyed = true
    this._disconnect()
    if (this._native) this._unlistenNative()
    if (typeof this._desktopTeardown === "function") this._desktopTeardown()
  },

  // ── state ─────────────────────────────────────────────────────────────

  inTurn() {
    return this._phase !== "idle"
  },

  phase() {
    return this._phase
  },

  _mic() {
    return this.el.querySelector ? this.el.querySelector("#mic") : null
  },

  // ── pointer ───────────────────────────────────────────────────────────

  _pointerDown(e) {
    const mic = micOf(e)
    if (ariaDisabled(mic)) return this._reannounce()
    if (!mic || mic.disabled) return
    if (typeof e.button === "number" && e.button !== 0) return
    if (typeof e.preventDefault === "function") e.preventDefault()
    try {
      if (e.pointerId != null && typeof mic.setPointerCapture === "function") {
        mic.setPointerCapture(e.pointerId)
      }
    } catch (_e) {
      // The pointer already ended; pointerup will not come for it.
      return
    }
    this._pressAt = now()
    this._downAt = { x: e.clientX, y: e.clientY }
    if (this.inTurn()) {
      // A press during a toggled turn: its release ends the turn.
      this._downInTurn = true
      return
    }
    this._downInTurn = false
    this._toggled = false
    this._begin()
  },

  _pointerUp(e) {
    const mic = micOf(e)
    this._downAt = null
    if (!mic) return
    try {
      if (e.pointerId != null && typeof mic.releasePointerCapture === "function") {
        mic.releasePointerCapture(e.pointerId)
      }
    } catch (_e) {
      // already released
    }
    const held = now() - this._pressAt
    if (this._downInTurn) {
      this._downInTurn = false
      this._end()
      return
    }
    if (!this.inTurn()) return
    if (held < HOLD_MS) this._toggle()
    else this._end()
  },

  _pointerCancel(e) {
    if (!micOf(e)) return
    this._downAt = null
    this._downInTurn = false
    this._toggled = false
    if (this._native) this._nativeCancel()
    else this._end()
  },

  // ── keyboard (on #mic only) ───────────────────────────────────────────

  _keyDown(e) {
    const mic = micOf(e)
    if (ariaDisabled(mic) && (e.key === " " || e.key === "Enter")) {
      if (typeof e.preventDefault === "function") e.preventDefault()
      if (!e.repeat) this._reannounce()
      return
    }
    if (!mic || mic.disabled) return
    if (e.key === " ") {
      if (typeof e.preventDefault === "function") e.preventDefault()
      if (e.repeat || this._spaceHeld) return
      if (this.inTurn()) return
      this._spaceHeld = true
      this._toggled = false
      this._pressAt = now()
      this._begin()
    } else if (e.key === "Enter") {
      if (typeof e.preventDefault === "function") e.preventDefault()
      if (e.repeat) return
      if (this.inTurn()) {
        this._end()
      } else {
        this._pressAt = now()
        this._begin()
        this._toggle()
      }
    }
  },

  _keyUp(e) {
    if (!micOf(e) || e.key !== " ") return
    if (typeof e.preventDefault === "function") e.preventDefault()
    if (!this._spaceHeld) return
    this._spaceHeld = false
    this._end()
  },

  // ── a turn ────────────────────────────────────────────────────────────

  _toggle() {
    this._toggled = true
    if (this._phase === "live") this.pushEvent("voice_toggled", {})
  },

  async _begin() {
    // The Mac app never takes the server path (task 01a22e19).
    if (this._desktop) return this._reannounce()
    const seq = ++this._seq
    const attempt = ++this._attempt
    this._phase = "arming"
    const stale = () => seq !== this._seq || this._phase !== "arming"
    // A failure is reported even after the release (a hold that let go
    // while getUserMedia hung still gets a line), but not once a newer
    // press has started its own attempt.
    const fail = (reason) => {
      if (seq === this._seq) this._reset()
      if (attempt === this._attempt) this.pushEvent("voice_mic_failed", { reason })
    }

    const permission = await this._ensurePermission()
    if (permission === "denied") {
      if (seq === this._seq) this._reset()
      this.pushEvent("voice_mic_blocked", {})
      return
    }
    if (permission !== "granted") {
      fail(permission)
      return
    }
    if (stale()) return

    if (!this._room) {
      const connected = await this._connect()
      if (connected === "reply_timeout") {
        fail("reply_timeout")
        return
      }
      if (connected !== true) {
        if (seq === this._seq) this._reset()
        return
      }
    }
    if (stale()) return

    const live = await this._unmute()
    if (!live) {
      fail("not_live")
      await this._mute()
      return
    }
    if (stale()) {
      await this._mute()
      return
    }

    this._phase = "live"
    this._turnAt = now()
    this.pushEvent("voice_press", {})
    if (this._toggled) this.pushEvent("voice_toggled", {})
    this._startMeter()
  },

  _end() {
    const wasLive = this._phase === "live"
    this._seq++
    this._reset()
    if (!wasLive) return
    this._stopMeter()
    this._mute()
    this.pushEvent("voice_release", { duration_ms: Math.round(now() - this._turnAt) })
  },

  // The server refused the press, or a partner change: leave the turn
  // without pushing anything.
  _abandon() {
    this._seq++
    const wasLive = this._phase === "live"
    this._reset()
    this._stopMeter()
    if (wasLive) this._mute()
  },

  _reset() {
    this._phase = "idle"
    this._toggled = false
    this._spaceHeld = false
  },

  // ── microphone + room ────────────────────────────────────────────────

  // "granted" | "denied" (a real refusal) | "no_api" | "timeout".
  async _ensurePermission() {
    if (this._permission === "granted") return "granted"
    const md = typeof navigator !== "undefined" ? navigator.mediaDevices : null
    if (!md || typeof md.getUserMedia !== "function") return "no_api"

    let request
    try {
      // The remembered microphone (task 01a1f4c5 stage 1), NON-exact: a
      // device that is gone falls back to the browser's choice instead of
      // failing the press.
      const deviceId = preferredDeviceId("audioinput")
      request = Promise.resolve(md.getUserMedia({ audio: deviceId ? { deviceId } : true }))
    } catch (_err) {
      this._permission = "denied"
      return "denied"
    }
    try {
      const stream = await withTimeout(request, MIC_TIMEOUT_MS)
      if (stream === TIMED_OUT) {
        // The stream may still come: release it, and let the next press
        // skip the prompt. A late refusal records nothing.
        request.then(
          (late) => {
            stopTracks(late)
            this._permission = "granted"
          },
          () => {},
        )
        return "timeout"
      }
      stopTracks(stream)
      this._permission = "granted"
      return "granted"
    } catch (_err) {
      this._permission = "denied"
      return "denied"
    }
  },

  // The voice_start reply, or TIMED_OUT after MIC_TIMEOUT_MS.
  _start() {
    if (this._desktop) return Promise.resolve({ ok: false })
    const reply = new Promise((resolve) => {
      this.pushEvent("voice_start", {}, (r) => resolve(r))
    })
    return withTimeout(reply, MIC_TIMEOUT_MS)
  },

  // true | false | "reply_timeout"
  //
  // A leave (destroyed() or voice_disconnect, both through _disconnect)
  // can land while this awaits voice_start, room.connect or
  // setMicrophoneEnabled. `_disconnect` then finds no room to release, so
  // this checks `_connGen` after each await and, once superseded, disconnects
  // the room it built (which stops the mic track) instead of adopting it.
  async _connect() {
    const gen = this._connGen
    const left = () => gen !== this._connGen
    const reply = await this._start()
    if (left()) return false
    if (reply === TIMED_OUT) return "reply_timeout"
    if (!reply || reply.ok !== true || !reply.token || !reply.url) return false

    // No camera here: the Voice tab never publishes video.
    //
    // stopMicTrackOnMute: a release mutes, and without it livekit-client
    // only disables the MediaStreamTrack, so the capture (and the browser's
    // mic-in-use indicator) stays on between turns. With it the track is
    // stopped on mute and re-acquired by the next unmute.
    const room = new Room({
      adaptiveStream: true,
      dynacast: true,
      ...roomDefaults({ video: false }),
      publishDefaults: { stopMicTrackOnMute: true },
    })
    room.on(RoomEvent.TranscriptionReceived, (segments, participant) =>
      this._transcription(segments, participant),
    )
    room.on(RoomEvent.TrackSubscribed, (track) => this._attachAudio(track))
    room.on(RoomEvent.MediaDevicesChanged, () => {
      handleDevicesChanged(room, { kinds: ["audioinput", "audiooutput"] }).catch(() => {})
    })
    room.on(RoomEvent.ActiveDeviceChanged, (kind, deviceId) =>
      announceActiveDevice(kind, deviceId),
    )
    room.on(RoomEvent.Disconnected, () => {
      unregisterRoom(room)
      if (this._room === room) {
        this._room = null
        this._pub = null
        this._abandon()
      }
    })

    try {
      await room.connect(reply.url, reply.token)
      if (left()) throw LEFT
      await room.localParticipant.setMicrophoneEnabled(true)
      if (left()) throw LEFT
      const pub = room.localParticipant.getTrackPublication(Track.Source.Microphone)
      if (!pub) throw new Error("no microphone publication")
      this._room = room
      this._pub = pub
      registerRoom(room, "voice")
      // The mic published with no ActiveDeviceChanged: record the device it
      // is on, so an unplug can say which one went (stage 5 round 2).
      await seedInUse(room, { kinds: ["audioinput", "audiooutput"] }).catch(() => {})
      await this._mute()
      return true
    } catch (err) {
      try {
        await room.disconnect()
      } catch (_e) {
        // already gone
      }
      if (err === LEFT) return false
      this.pushEvent("voice_connect_failed", {})
      return false
    }
  },

  async _unmute() {
    const pub = this._pub
    if (!pub) return false
    try {
      if (typeof pub.unmute === "function") await pub.unmute()
    } catch (_e) {
      return false
    }
    const mst = pub.track && pub.track.mediaStreamTrack
    return !pub.isMuted && !!mst && mst.readyState === "live" && mst.enabled !== false
  },

  async _mute() {
    const pub = this._pub
    if (!pub || typeof pub.mute !== "function") return
    try {
      await pub.mute()
    } catch (_e) {
      // the track is gone; nothing is captured either way
    }
  },

  _disconnect() {
    this._connGen++
    this._abandon()
    const room = this._room
    this._room = null
    this._pub = null
    if (room) {
      unregisterRoom(room)
      try {
        room.disconnect()
      } catch (_e) {
        // already gone
      }
    }
    const audio = this.el.querySelector ? this.el.querySelector("#voice-audio") : null
    if (audio) audio.replaceChildren()
  },

  _attachAudio(track) {
    if (!track || track.kind !== "audio" || typeof track.attach !== "function") return
    const audio = this.el.querySelector ? this.el.querySelector("#voice-audio") : null
    if (!audio) return
    audio.appendChild(track.attach())
  },

  // ── on the device (task 01a20dc5 stage 3): the voice_native island ────

  // Only inside the iOS app with a BurrowVoice plugin is the island fetched;
  // a browser, Android or an older app build never downloads it and keeps
  // today's path. Any failure to load it is the same as "not available".
  //
  // Inside the Mac app a missing island is `bridge_missing`, never today's
  // path.
  _probeNative() {
    return loadVoiceNative()
      .then((runtime) => {
        if (this._destroyed) return
        if (!runtime) return this._desktop ? this._desktopBridgeMissing() : undefined
        Object.assign(this, runtime)
        return this._probeOnDevice()
      })
      .catch(() => {
        if (this._desktop && !this._destroyed) this._desktopBridgeMissing()
      })
  },

  _desktopBridgeMissing() {
    this._desktopNotice = "bridge_missing"
    this.pushEvent("voice_native_ready", { available: false, reason: "bridge_missing", host: "macos", initial: true })
  },

  // A press on an aria-disabled mic: the notice is read again.
  _reannounce() {
    const node =
      typeof document !== "undefined" && typeof document.getElementById === "function"
        ? document.getElementById(DESKTOP_NOTICE_TEXT)
        : null
    if (!node) return
    const text = node.textContent
    node.textContent = ""
    const again = () => {
      node.textContent = text
    }
    if (typeof requestAnimationFrame === "function") requestAnimationFrame(again)
    else setTimeout(again, 16)
  },

  // ── captions ──────────────────────────────────────────────────────────

  _transcription(segments, participant) {
    if (!segments || segments.length === 0) return
    const identity = (participant && participant.identity) || ""
    for (const seg of segments) {
      document.dispatchEvent(
        new CustomEvent(CAPTION_EVENT, {
          detail: {
            identity,
            text: seg.text || "",
            final: seg.final === true,
            id: typeof seg.id === "string" ? seg.id : null,
          },
        }),
      )
    }
  },

  _caption(e) {
    const d = e && e.detail
    if (!d || d.final !== true || typeof d.text !== "string") return
    const text = d.text.trim()
    if (text === "") return
    const { userId, partnerId } = this.el.dataset || {}
    let who = null
    if (userId && d.identity === `user:${userId}`) who = "me"
    else if (partnerId && d.identity === `agent:${partnerId}`) who = "agent"
    if (!who) return
    const segment_id = typeof d.id === "string" && d.id !== "" ? d.id : null
    this.pushEvent("voice_turn", { who, text, at: localClock(), final: true, segment_id })
  },

  // ── meter ─────────────────────────────────────────────────────────────

  _bars() {
    return this.el.querySelectorAll ? Array.from(this.el.querySelectorAll("[data-meter-bar]")) : []
  },

  _startMeter() {
    this._stopMeter()
    const mst = this._pub && this._pub.track && this._pub.track.mediaStreamTrack
    const Ctx = typeof window !== "undefined" && (window.AudioContext || window.webkitAudioContext)
    if (!mst || !Ctx || typeof MediaStream === "undefined") return
    try {
      const ctx = new Ctx()
      const src = ctx.createMediaStreamSource(new MediaStream([mst]))
      const analyser = ctx.createAnalyser()
      analyser.fftSize = 256
      src.connect(analyser)
      const data = new Uint8Array(analyser.fftSize)
      this._analyser = { ctx, analyser }
      const bars = this._bars()
      this._meterTimer = setInterval(() => {
        analyser.getByteTimeDomainData(data)
        let sum = 0
        for (let i = 0; i < data.length; i++) {
          const v = (data[i] - SILENCE) / SILENCE
          sum += v * v
        }
        paintBars(bars, Math.sqrt(sum / data.length))
      }, METER_MS)
    } catch (_e) {
      this._analyser = null
    }
  },

  _stopMeter() {
    if (this._meterTimer) clearInterval(this._meterTimer)
    this._meterTimer = null
    if (this._analyser) {
      try {
        this._analyser.ctx.close()
      } catch (_e) {
        // closed
      }
    }
    this._analyser = null
    for (const b of this._bars()) b.style.transform = ""
  },

  // ── transcript pinned to newest ──────────────────────────────────────

  _pinTranscript() {
    const scroller = typeof document !== "undefined" ? document.getElementById("voice-scroll") : null
    if (!scroller || typeof MutationObserver === "undefined") return
    const pin = () => {
      scroller.scrollTop = scroller.scrollHeight
    }
    this._observer = new MutationObserver(pin)
    this._observer.observe(scroller, { childList: true, subtree: true })
    pin()
  },
}

export default VoiceTab
