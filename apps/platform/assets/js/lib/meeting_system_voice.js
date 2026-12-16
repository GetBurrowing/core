/**
 * The system voice for the meeting assistant's text-backup replies (task
 * 01a223a2 stage 4).
 *
 * When the assistant's own voice is offline its reply lands in the meeting
 * chat tagged `meeting_fallback = "text_backup"`, and the server pushes
 * `meeting:system-voice` `{id, text}`. This speaks it with the browser's
 * `speechSynthesis`, ONCE per message id. With no synthesis, or one that
 * errors, it pushes `system_voice_unavailable` (once), so the room reads
 * "Meeting Assistant can't speak right now. Replies appear in chat."
 */

export class MeetingSystemVoice {
  /**
   * @param {object} opts
   * @param {(event: string, payload: object) => void} opts.push
   * @param {Window} [opts.win]
   */
  constructor({ push, win } = {}) {
    this._push = push
    this._win = win
    this._spoken = new Set()
    this._reported = false
  }

  /** Apply a `meeting:system-voice` push. Returns true when it spoke. */
  speak({ id, text } = {}) {
    if (!id || !text || this._spoken.has(id)) return false
    this._spoken.add(id)

    const win = this._win
    const synth = win && win.speechSynthesis
    const Utterance = win && win.SpeechSynthesisUtterance
    if (!synth || typeof synth.speak !== "function" || !Utterance) {
      this._unavailable()
      return false
    }

    try {
      const utterance = new Utterance(text)
      utterance.onerror = (event) => {
        // A cancel by the page is not a failure of the voice.
        if (event && (event.error === "canceled" || event.error === "interrupted")) return
        this._unavailable()
      }
      synth.speak(utterance)
      return true
    } catch (_e) {
      this._unavailable()
      return false
    }
  }

  _unavailable() {
    if (this._reported) return
    this._reported = true
    this._push("system_voice_unavailable", {})
  }
}

export default MeetingSystemVoice
