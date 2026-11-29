import { describe, it, expect } from "vitest"
import { MeetingSystemVoice } from "../../js/lib/meeting_system_voice.js"

function synthWin() {
  const spoken = []
  class Utterance {
    constructor(text) {
      this.text = text
    }
  }
  return { win: { speechSynthesis: { speak: (u) => spoken.push(u) }, SpeechSynthesisUtterance: Utterance }, spoken }
}

describe("meeting_system_voice", () => {
  it("speaks a text-backup reply once per message id", () => {
    const pushed = []
    const { win, spoken } = synthWin()
    const sv = new MeetingSystemVoice({ push: (e, p) => pushed.push([e, p]), win })
    expect(sv.speak({ id: "m1", text: "We ship Tuesday." })).toBe(true)
    expect(sv.speak({ id: "m1", text: "We ship Tuesday." })).toBe(false)
    expect(spoken.map((u) => u.text)).toEqual(["We ship Tuesday."])
    expect(pushed).toEqual([])
  })

  it("reports system_voice_unavailable when synthesis is absent", () => {
    const pushed = []
    const sv = new MeetingSystemVoice({ push: (e, p) => pushed.push([e, p]), win: {} })
    sv.speak({ id: "m1", text: "a" })
    sv.speak({ id: "m2", text: "b" })
    expect(pushed).toEqual([["system_voice_unavailable", {}]])
  })

  it("reports when synthesis errors, but not on a cancel", () => {
    const pushed = []
    const { win, spoken } = synthWin()
    const sv = new MeetingSystemVoice({ push: (e, p) => pushed.push([e, p]), win })
    sv.speak({ id: "m1", text: "a" })
    spoken[0].onerror({ error: "canceled" })
    expect(pushed).toEqual([])
    spoken[0].onerror({ error: "synthesis-failed" })
    expect(pushed).toEqual([["system_voice_unavailable", {}]])
  })
})
