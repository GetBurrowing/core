import { describe, it, expect } from "vitest"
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
})
