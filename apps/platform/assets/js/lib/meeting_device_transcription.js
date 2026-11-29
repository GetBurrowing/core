/**
 * On-device transcription for a meeting (task 01a223a2 stage 4).
 *
 * When the room's server transcription is not working, the server pushes
 * `meeting:transcription-device` `{on: true}` and this recognizer runs on the
 * viewer's OWN microphone (the browser's `SpeechRecognition`, or the
 * prefixed `webkitSpeechRecognition`). Each final phrase is posted as
 * `meeting_device_segment`; the server attributes it to this socket's user
 * only and refuses it once server transcription is back. `{on: false}` stops
 * it.
 *
 * With no recognizer, or one the browser refuses (permission, service
 * error), it pushes `device_transcription_unavailable` so the meeting shows
 * the down notice rather than going quiet.
 *
 * A watchdog covers the recognizer that claims to run and does nothing
 * (v3 stage 5, review F3a): no `onstart` within `startTimeoutMs` (5 s) of
 * start(), or, once started, no result and no error for `silenceMs` (30 s)
 * while the viewer's mic is live (`micLive()`), reports it unavailable too.
 * A muted mic is not silence, so that window only counts while it is live.
 */

const FATAL_ERRORS = new Set(["not-allowed", "service-not-allowed", "audio-capture", "language-not-supported"])

export function recognizerClass(win = typeof window !== "undefined" ? window : undefined) {
  if (!win) return null
  return win.SpeechRecognition || win.webkitSpeechRecognition || null
}

export class MeetingDeviceTranscription {
  /**
   * @param {object} opts
   * @param {(event: string, payload: object) => void} opts.push  LiveView pushEvent
   * @param {Window} [opts.win]
   * @param {string} [opts.lang]
   */
  constructor({ push, win, lang, micLive, startTimeoutMs, silenceMs } = {}) {
    this._push = push
    this._win = win
    this._lang = lang || (win && win.navigator && win.navigator.language) || "en-US"
    this._micLive = typeof micLive === "function" ? micLive : () => true
    this._startTimeoutMs = startTimeoutMs || 5000
    this._silenceMs = silenceMs || 30000
    this._rec = null
    this._wanted = false
    this._reported = false
    this._startTimer = null
    this._silenceTimer = null
    this._quietMs = 0
  }

  get running() {
    return !!this._rec
  }

  /** Apply a `meeting:transcription-device` push. */
  apply({ on, retry } = {}) {
    if (on) {
      if (retry) this._reported = false
      this.start()
    } else {
      this.stop()
    }
  }

  start() {
    this._wanted = true
    if (this._rec) return
    const Recognizer = recognizerClass(this._win)
    if (!Recognizer) return this._unavailable()

    let rec
    try {
      rec = new Recognizer()
    } catch (_e) {
      return this._unavailable()
    }
    rec.continuous = true
    rec.interimResults = false
    rec.lang = this._lang
    rec.onstart = () => {
      if (this._rec !== rec) return
      this._clearStartTimer()
      this._armSilence()
    }
    rec.onresult = (event) => {
      this._quietMs = 0
      this._onResult(event)
    }
    rec.onerror = (event) => {
      this._quietMs = 0
      if (event && FATAL_ERRORS.has(event.error)) {
        this._clearTimers()
        this._rec = null
        this._wanted = false
        this._unavailable()
      }
    }
    // A recognizer ends on silence; keep it going while it is wanted.
    rec.onend = () => {
      if (this._rec !== rec) return
      this._rec = null
      if (this._wanted) this.start()
    }
    this._rec = rec
    try {
      rec.start()
    } catch (_e) {
      this._rec = null
      this._wanted = false
      this._unavailable()
      return
    }
    this._armStart(rec)
  }

  stop() {
    this._wanted = false
    this._clearTimers()
    const rec = this._rec
    this._rec = null
    if (rec) {
      try {
        rec.stop()
      } catch (_e) {
        // already stopped
      }
    }
  }

  // ── Watchdog ───────────────────────────────────────────────────────────

  _armStart(rec) {
    if (this._startTimer) return
    this._startTimer = setTimeout(() => {
      this._startTimer = null
      if (this._rec === rec && this._wanted) this._dead()
    }, this._startTimeoutMs)
  }

  // Ticks once a second; only a live mic adds to the quiet window.
  _armSilence() {
    if (this._silenceTimer) return
    this._quietMs = 0
    this._silenceTimer = setInterval(() => {
      if (!this._wanted) return this._clearTimers()
      if (this._micLive()) this._quietMs += 1000
      if (this._quietMs >= this._silenceMs) this._dead()
    }, 1000)
  }

  _clearStartTimer() {
    if (this._startTimer) clearTimeout(this._startTimer)
    this._startTimer = null
  }

  _clearTimers() {
    this._clearStartTimer()
    if (this._silenceTimer) clearInterval(this._silenceTimer)
    this._silenceTimer = null
    this._quietMs = 0
  }

  // The recognizer claims to run and does nothing: stop it and say so.
  _dead() {
    const rec = this._rec
    this._wanted = false
    this._clearTimers()
    this._rec = null
    if (rec) {
      try {
        rec.stop()
      } catch (_e) {
        // already stopped
      }
    }
    this._unavailable()
  }

  _onResult(event) {
    const results = (event && event.results) || []
    for (let i = event.resultIndex || 0; i < results.length; i++) {
      const result = results[i]
      if (!result || !result.isFinal) continue
      const text = result[0] && typeof result[0].transcript === "string" ? result[0].transcript.trim() : ""
      if (text) this._push("meeting_device_segment", { text })
    }
  }

  _unavailable() {
    if (this._reported) return
    this._reported = true
    this._push("device_transcription_unavailable", {})
  }
}

export default MeetingDeviceTranscription
