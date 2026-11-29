import { describe, it, expect, beforeEach } from "vitest"
import MeetingTranscript, { gapMarkerText } from "../../js/hooks/meeting_transcript.js"

/**
 * Gap markers in the transcript pane (task 01a223a2 stage 4): a
 * `kind: "gap"` entry pushed by the server renders as the marker, in both
 * canvas wordings, and NEVER as a speaker line or an interim.
 */

function installDocumentStub() {
  const listeners = {}
  globalThis.document = {
    addEventListener(type, fn) {
      listeners[type] = fn
    },
    removeEventListener(type) {
      delete listeners[type]
    },
    createElement() {
      return {
        _text: "",
        set textContent(v) {
          this._text = String(v)
        },
        get innerHTML() {
          return this._text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
        },
      }
    },
  }
  return listeners
}

function newHook() {
  const classes = new Set()
  const events = {}
  const hook = Object.create(MeetingTranscript)
  hook.el = {
    innerHTML: "",
    classList: { add: (c) => classes.add(c), remove: (c) => classes.delete(c), contains: (c) => classes.has(c) },
    scrollTop: 0,
    clientHeight: 500,
    scrollHeight: 100,
    listeners: {},
    addEventListener(type, fn) {
      this.listeners[type] = fn
    },
    removeEventListener() {},
  }
  hook.handleEvent = (name, fn) => {
    events[name] = fn
  }
  hook.mounted()
  return { hook, events }
}

// Local-time HH:MM, as the pane formats every time.
const hhmm = (iso) => {
  const d = new Date(iso)
  return `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`
}

const withGap = {
  kind: "gap",
  id: "g1",
  started_at: "2026-11-28T19:42:00Z",
  ended_at: "2026-11-28T19:43:00Z",
  took_over: "backup",
}
const noGap = { ...withGap, id: "g2", ended_at: "2026-11-28T19:42:00Z" }

describe("gap markers", () => {
  let listeners
  beforeEach(() => {
    listeners = installDocumentStub()
  })

  it("words both forms exactly, times from the entry", () => {
    const fmt = (ms) => hhmm(ms)
    expect(gapMarkerText(withGap, fmt)).toBe(
      `not transcribed ${hhmm(withGap.started_at)}–${hhmm(withGap.ended_at)} · a backup took over`,
    )
    expect(gapMarkerText(noGap, fmt)).toBe(`${hhmm(noGap.started_at)} · a backup took over · nothing was missed`)
    expect(gapMarkerText({ ...withGap, took_over: null }, fmt)).toBe(
      `not transcribed ${hhmm(withGap.started_at)}–${hhmm(withGap.ended_at)}`,
    )
  })

  it("renders a pushed gap entry as the marker, never a speaker line", () => {
    const { hook, events } = newHook()
    events["meeting:transcript-gaps"]({ entries: [withGap, noGap] })
    const html = hook.el.innerHTML
    expect((html.match(/data-role="transcript-gap"/g) || []).length).toBe(2)
    expect(html).not.toContain('data-role="transcript-line"')
    expect(html).not.toContain('data-role="transcript-speaker"')
    expect(html).toContain("a backup took over · nothing was missed")
    expect(html).toContain(`not transcribed ${hhmm(withGap.started_at)}`)
    expect(hook._interimLine).toBeNull()
  })

  it("sits in time order between speech and breaks the speaker group", () => {
    const { hook, events } = newHook()
    const before = Date.parse("2026-11-28T19:41:00Z")
    const after = Date.parse("2026-11-28T19:44:00Z")
    listeners["meeting:caption"]({ detail: { id: "a", speaker: "Ada", identity: "user:a", text: "first", final: true, timestamp: before } })
    listeners["meeting:caption"]({ detail: { id: "b", speaker: "Ada", identity: "user:a", text: "second", final: true, timestamp: after } })
    events["meeting:transcript-gaps"]({ entries: [withGap] })
    const html = hook.el.innerHTML
    const gapAt = html.indexOf('data-role="transcript-gap"')
    expect(html.indexOf("first")).toBeLessThan(gapAt)
    expect(html.indexOf("second")).toBeGreaterThan(gapAt)
    expect((html.match(/data-role="transcript-group"/g) || []).length).toBe(2)
  })

  it("a redelivered gap replaces its own entry; a non-gap entry is ignored", () => {
    const { hook, events } = newHook()
    events["meeting:transcript-gaps"]({ entries: [withGap, withGap, { kind: "segment", id: "x", text: "hi" }] })
    expect((hook.el.innerHTML.match(/data-role="transcript-gap"/g) || []).length).toBe(1)
    expect(hook._lines.length).toBe(1)
  })

  // v3 stage 5 (F3b): device back to primary writes a marker at the switch.
  // Nothing was lost, and no backup took over, so it says so plainly.
  it("words a return to the primary transcriber with no false takeover", () => {
    const fmt = (ms) => hhmm(ms)
    const back = { ...noGap, id: "g3", took_over: "primary" }
    expect(gapMarkerText(back, fmt)).toBe(`${hhmm(back.started_at)} · transcription is back · nothing was missed`)
    expect(gapMarkerText(back, fmt)).not.toContain("a backup took over")
  })
})

// v3 stage 5 (F1a): an accepted device segment reaches every page's pane,
// the speaker's included, as a pushed `meeting:transcript-line`.
describe("device transcript lines", () => {
  beforeEach(() => {
    installDocumentStub()
  })

  it("renders a pushed device line as a speaker line, in the speaker's group", () => {
    const { hook, events } = newHook()
    expect(typeof events["meeting:transcript-line"]).toBe("function")
    events["meeting:transcript-line"]({
      id: "d1",
      speaker: "Ada",
      identity: "user:a",
      text: "we ship tuesday",
      timestamp: Date.parse("2026-11-28T19:45:00Z"),
    })
    const html = hook.el.innerHTML
    expect(html).toContain('data-role="transcript-line"')
    expect(html).toContain("we ship tuesday")
    expect(html).toContain("Ada")
    // A redelivered line replaces itself rather than doubling.
    events["meeting:transcript-line"]({ id: "d1", speaker: "Ada", identity: "user:a", text: "we ship tuesday" })
    expect((hook.el.innerHTML.match(/we ship tuesday/g) || []).length).toBe(1)
  })
})
