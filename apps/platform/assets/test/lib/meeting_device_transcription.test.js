import { describe, it, expect, vi, afterEach } from "vitest"
import { MeetingDeviceTranscription, recognizerClass } from "../../js/lib/meeting_device_transcription.js"

function fakeRecognizerWin() {
  const made = []
  class FakeRecognizer {
    constructor() {
      this.started = 0
      this.stopped = 0
      made.push(this)
    }
    start() {
      this.started += 1
    }
    stop() {
      this.stopped += 1
    }
  }
  return { win: { webkitSpeechRecognition: FakeRecognizer, navigator: { language: "en-GB" } }, made }
}

const result = (text, isFinal = true) => Object.assign([{ transcript: text }], { isFinal })

describe("meeting_device_transcription", () => {
  it("finds the prefixed recognizer", () => {
    const { win } = fakeRecognizerWin()
    expect(recognizerClass(win)).toBe(win.webkitSpeechRecognition)
    expect(recognizerClass({})).toBeNull()
  })

  it("starts only on the server push, posts finals, and stops on recovery", () => {
    const pushed = []
    const { win, made } = fakeRecognizerWin()
    const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win })
    expect(made.length).toBe(0)

    dt.apply({ on: true })
    expect(made.length).toBe(1)
    expect(made[0].lang).toBe("en-GB")
    made[0].onresult({ resultIndex: 0, results: [result("  we ship tuesday "), result("ignored", false)] })
    expect(pushed).toEqual([["meeting_device_segment", { text: "we ship tuesday" }]])

    // It restarts after a silence-ended session while wanted.
    made[0].onend()
    expect(made.length).toBe(2)

    dt.apply({ on: false })
    expect(made[1].stopped).toBe(1)
    expect(dt.running).toBe(false)
  })

  it("with no recognizer it reports unavailable once, so the room reads down", () => {
    const pushed = []
    const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win: {} })
    dt.apply({ on: true })
    dt.apply({ on: true })
    expect(pushed).toEqual([["device_transcription_unavailable", {}]])
    // Retry tries again and may report again.
    dt.apply({ on: true, retry: true })
    expect(pushed.length).toBe(2)
  })

  it("a refused microphone is unavailable too", () => {
    const pushed = []
    const { win, made } = fakeRecognizerWin()
    const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win })
    dt.start()
    made[0].onerror({ error: "not-allowed" })
    expect(pushed).toEqual([["device_transcription_unavailable", {}]])
    expect(dt.running).toBe(false)
  })

  // v3 stage 5 (F3a): a recognizer that claims to run but never starts, or
  // starts and then goes silent with no result and no error while the mic is
  // live, is reported unavailable so the room reads down instead of quiet.
  describe("watchdog", () => {
    afterEach(() => {
      vi.useRealTimers()
    })

    it("reports unavailable when onstart never fires within the start window", () => {
      vi.useFakeTimers()
      const pushed = []
      const { win, made } = fakeRecognizerWin()
      const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win })
      dt.apply({ on: true })
      vi.advanceTimersByTime(4900)
      expect(pushed).toEqual([])
      vi.advanceTimersByTime(200)
      expect(pushed).toEqual([["device_transcription_unavailable", {}]])
      expect(made[0].stopped).toBe(1)
      expect(dt.running).toBe(false)
    })

    it("reports unavailable after a long window with no result and no error while the mic is live", () => {
      vi.useFakeTimers()
      const pushed = []
      const { win, made } = fakeRecognizerWin()
      const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win })
      dt.apply({ on: true })
      made[0].onstart()
      vi.advanceTimersByTime(20000)
      // A result resets the window.
      made[0].onresult({ resultIndex: 0, results: [result("still here")] })
      vi.advanceTimersByTime(29000)
      expect(pushed).toEqual([["meeting_device_segment", { text: "still here" }]])
      vi.advanceTimersByTime(2000)
      expect(pushed[1]).toEqual(["device_transcription_unavailable", {}])
    })

    it("a muted mic is not silence: no report while the mic is off", () => {
      vi.useFakeTimers()
      const pushed = []
      let micLive = false
      const { win, made } = fakeRecognizerWin()
      const dt = new MeetingDeviceTranscription({
        push: (e, p) => pushed.push([e, p]),
        win,
        micLive: () => micLive,
      })
      dt.apply({ on: true })
      made[0].onstart()
      vi.advanceTimersByTime(90000)
      expect(pushed).toEqual([])
      micLive = true
      vi.advanceTimersByTime(31000)
      expect(pushed).toEqual([["device_transcription_unavailable", {}]])
    })

    it("stopping clears the watchdog", () => {
      vi.useFakeTimers()
      const pushed = []
      const { win } = fakeRecognizerWin()
      const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win })
      dt.apply({ on: true })
      dt.apply({ on: false })
      vi.advanceTimersByTime(60000)
      expect(pushed).toEqual([])
    })
  })
})
