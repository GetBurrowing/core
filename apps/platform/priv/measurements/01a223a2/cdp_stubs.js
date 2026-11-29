// Page stubs for the 01a223a2 meetings rig (task 01a223a2 v3 stage 4).
//
// Install with CDP `Page.addScriptToEvaluateOnNewDocument({source})` BEFORE
// navigating, in every page that joins the meeting. Headless Chrome has no
// working speech recognizer and no voices, so these stand in for both:
//
//   (i)   window.SpeechRecognition / webkitSpeechRecognition: a stub that
//         emits scripted FINAL results, so the device tier and
//         `stt_source: device` segments are observable. Real recognition
//         accuracy is NOT observable on this rig.
//         Control: window.__rig.recognizer
//           .enabled = true|false     emit nothing while false (default)
//           .noSpeechMs = 8000        like Chrome: a session that hears
//                                     nothing for this long fires a
//                                     `no-speech` error, then `end`; the
//                                     page restarts it with start(), which
//                                     fires `start` again. This cycle runs
//                                     whether or not .enabled is set.
//           .script  = ["sentence", ...]  emitted in order, one per gapMs
//           .gapMs   = 1500
//           .say("sentence")          emit one final result now
//           .fail("not-allowed")      fire onerror with that code, then onend
//   (ii)  speechSynthesis.speak spy: each utterance's text and time are
//         recorded in window.__spoken ([{text, at}]), and its start and end
//         events fire, so the page's system-voice path completes.
//   (iii) window.__rig.synthesis.unavailable = true makes speak() throw, to
//         drive `system_voice_unavailable`.
//
// Nothing here talks to the network.
;(() => {
  if (window.__rig) return

  const rig = {
    recognizer: { enabled: false, script: [], gapMs: 1500, noSpeechMs: 8000, active: [] },
    synthesis: { unavailable: false },
  }
  window.__rig = rig
  window.__spoken = []

  // ── (i) Recognizer stub ───────────────────────────────────────────────

  class StubRecognition {
    constructor() {
      this.continuous = false
      this.interimResults = false
      this.lang = "en-US"
      this.onresult = null
      this.onerror = null
      this.onend = null
      this.onstart = null
      this._listeners = {}
      this._running = false
      this._timer = null
    }

    addEventListener(type, fn) {
      ;(this._listeners[type] = this._listeners[type] || []).push(fn)
    }

    removeEventListener(type, fn) {
      this._listeners[type] = (this._listeners[type] || []).filter((f) => f !== fn)
    }

    _fire(type, event) {
      const handler = this["on" + type]
      if (typeof handler === "function") handler.call(this, event)
      for (const fn of this._listeners[type] || []) fn.call(this, event)
    }

    start() {
      if (this._running) throw new DOMException("already started", "InvalidStateError")
      this._running = true
      rig.recognizer.active.push(this)
      this._heardAt = Date.now()
      setTimeout(() => this._fire("start", {}), 0)
      this._tick()
    }

    _tick() {
      clearTimeout(this._timer)
      this._timer = setTimeout(() => {
        if (!this._running) return
        if (rig.recognizer.enabled && rig.recognizer.script.length > 0) {
          this._emit(rig.recognizer.script.shift())
        }
        if (Date.now() - this._heardAt >= rig.recognizer.noSpeechMs) {
          this._fire("error", { error: "no-speech" })
          return this._end()
        }
        this._tick()
      }, rig.recognizer.gapMs)
    }

    _emit(text) {
      const alternative = { transcript: String(text), confidence: 0.9 }
      const result = Object.assign([alternative], { isFinal: true, length: 1 })
      this._heardAt = Date.now()
      this._fire("result", { resultIndex: 0, results: [result] })
    }

    _end() {
      if (!this._running) return
      this._running = false
      clearTimeout(this._timer)
      rig.recognizer.active = rig.recognizer.active.filter((r) => r !== this)
      setTimeout(() => this._fire("end", {}), 0)
    }

    stop() {
      this._end()
    }

    abort() {
      this._end()
    }
  }

  rig.recognizer.say = (text) => {
    if (!rig.recognizer.enabled) return false
    rig.recognizer.active.forEach((r) => r._emit(text))
    return rig.recognizer.active.length > 0
  }

  rig.recognizer.fail = (code) => {
    rig.recognizer.active.slice().forEach((r) => {
      r._fire("error", { error: code || "not-allowed" })
      r._end()
    })
  }

  window.SpeechRecognition = StubRecognition
  window.webkitSpeechRecognition = StubRecognition

  // ── (ii) and (iii) Synthesis spy and switch ───────────────────────────

  const synth = window.speechSynthesis
  if (synth) {
    const spy = (utterance) => {
      if (rig.synthesis.unavailable) throw new Error("rig: speech synthesis unavailable")
      const text = utterance && typeof utterance.text === "string" ? utterance.text : ""
      window.__spoken.push({ text, at: Date.now() })
      const fire = (type) => {
        const handler = utterance && utterance["on" + type]
        if (typeof handler === "function") handler.call(utterance, { type, utterance })
        if (utterance && typeof utterance.dispatchEvent === "function") {
          try {
            utterance.dispatchEvent(new Event(type))
          } catch (_e) {
            // An utterance that rejects synthetic events still got its handler.
          }
        }
      }
      setTimeout(() => fire("start"), 0)
      setTimeout(() => fire("end"), 50)
    }

    try {
      Object.defineProperty(synth, "speak", { value: spy, configurable: true, writable: true })
    } catch (_e) {
      synth.speak = spy
    }
  }
})()
