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

  // v3 stage 5 round 2 (W): liveness only. A recognizer that started and
  // stays quiet is ALIVE indefinitely (a quiet person is not a dead
  // recognizer). Unavailable means: never started, an automatic restart that
  // never starts, or a fatal error.
  describe("watchdog", () => {
    afterEach(() => {
      vi.useRealTimers()
    })

    const setup = () => {
      vi.useFakeTimers()
      const pushed = []
      const { win, made } = fakeRecognizerWin()
      const dt = new MeetingDeviceTranscription({ push: (e, p) => pushed.push([e, p]), win })
      return { pushed, made, dt }
    }

    it("a started recognizer that stays quiet for 120 s is never reported", () => {
      const { pushed, made, dt } = setup()
      dt.apply({ on: true })
      made[0].onstart()
      vi.advanceTimersByTime(120000)
      expect(pushed).toEqual([])
      expect(dt.running).toBe(true)
    })

    it("a recognizer that never starts is reported at 5 s", () => {
      const { pushed, made, dt } = setup()
      dt.apply({ on: true })
      vi.advanceTimersByTime(4900)
      expect(pushed).toEqual([])
      vi.advanceTimersByTime(200)
      expect(pushed).toEqual([["device_transcription_unavailable", {}]])
      expect(made[0].stopped).toBe(1)
      expect(dt.running).toBe(false)
    })

    it("an end whose automatic restart never starts is reported", () => {
      const { pushed, made, dt } = setup()
      dt.apply({ on: true })
      made[0].onstart()
      vi.advanceTimersByTime(30000)
      made[0].onend()
      expect(made.length).toBe(2)
      vi.advanceTimersByTime(5100)
      expect(pushed).toEqual([["device_transcription_unavailable", {}]])
    })

    it("an end whose restart does start is fine, and the cycle can repeat", () => {
      const { pushed, made, dt } = setup()
      dt.apply({ on: true })
      for (let i = 0; i < 5; i++) {
        made[i].onstart()
        vi.advanceTimersByTime(8000)
        made[i].onend()
      }
      made[5].onstart()
      vi.advanceTimersByTime(60000)
      expect(pushed).toEqual([])
    })

    it("no-speech and aborted errors are never reported; a quiet room keeps cycling", () => {
      const { pushed, made, dt } = setup()
      dt.apply({ on: true })
      for (let i = 0; i < 10; i++) {
        made[i].onstart()
        made[i].onerror({ error: i % 2 ? "aborted" : "no-speech" })
        made[i].onend()
      }
      made[10].onstart()
      vi.advanceTimersByTime(120000)
      expect(pushed).toEqual([])
    })

    it("fatal errors, network included, are reported", () => {
      for (const error of ["not-allowed", "service-not-allowed", "audio-capture", "network"]) {
        const { pushed, made, dt } = setup()
        dt.apply({ on: true })
        made[0].onstart()
        made[0].onerror({ error })
        expect(pushed).toEqual([["device_transcription_unavailable", {}]])
        vi.useRealTimers()
      }
    })

    it("stopping clears the watchdog", () => {
      const { pushed, dt } = setup()
      dt.apply({ on: true })
      dt.apply({ on: false })
      vi.advanceTimersByTime(60000)
      expect(pushed).toEqual([])
    })
  })
})
