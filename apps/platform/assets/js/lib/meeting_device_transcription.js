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
 * A liveness watchdog covers the recognizer that claims to run and never
 * does (v3 stage 5, review round 2): every start() (the first one and each
 * automatic restart after an `onend`) must fire `onstart` within
 * `startTimeoutMs` (5 s), else it is reported unavailable. A recognizer that
 * started and stays quiet is ALIVE, indefinitely: a quiet person is not a
 * dead recognizer, and on the device tier one report takes the room down.
 * `no-speech` and `aborted` errors are part of a quiet room's normal cycle.
 */

const FATAL_ERRORS = new Set([
  "not-allowed",
  "service-not-allowed",
  "audio-capture",
  "network",
  "language-not-supported",
])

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
  constructor({ push, win, lang, startTimeoutMs } = {}) {
    this._push = push
    this._win = win
    this._lang = lang || (win && win.navigator && win.navigator.language) || "en-US"
    this._startTimeoutMs = startTimeoutMs || 5000
    this._rec = null
    this._wanted = false
    this._reported = false
    this._startTimer = null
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
      if (this._rec === rec) this._clearTimers()
    }
    rec.onresult = (event) => this._onResult(event)
    rec.onerror = (event) => {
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

  // Each start() must reach `onstart` in time; a later start() replaces the
  // earlier one's timer.
  _armStart(rec) {
    this._clearTimers()
    this._startTimer = setTimeout(() => {
      this._startTimer = null
      if (this._rec === rec && this._wanted) this._dead()
    }, this._startTimeoutMs)
  }

  _clearTimers() {
    if (this._startTimer) clearTimeout(this._startTimer)
    this._startTimer = null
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
