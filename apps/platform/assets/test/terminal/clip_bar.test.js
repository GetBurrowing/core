// The phone clipboard bar (task 01a225af stage 2). Node environment, no jsdom:
// elements are small stubs that record text, classes and the disabled state.

import { describe, it, expect, vi } from "vitest"
import { FLASH_MS, MESSAGES, createClipBar, hostBudget } from "../../js/terminal/clip_bar.js"
import { needsConfirm } from "../../js/terminal/paste.js"

function el() {
  const classes = new Set()
  const attrs = new Map()
  return {
    textContent: "",
    disabled: false,
    classList: {
      add: (c) => classes.add(c),
      remove: (c) => classes.delete(c),
      contains: (c) => classes.has(c),
    },
    setAttribute: (k, v) => attrs.set(k, String(v)),
    removeAttribute: (k) => attrs.delete(k),
    getAttribute: (k) => (attrs.has(k) ? attrs.get(k) : null),
  }
}

const URL_A = "https://claude.ai/oauth/authorize?code=true&state=made-up"
const URL_B = "https://example.org/first"

function setup({ clipboardText = "", readRejects = false, copyOk = true, confirm = true, nativeCopy } = {}) {
  const els = {
    text: el(),
    host: el(),
    icon: el(),
    paste: el(),
    open: el(),
    copy: el(),
    screen: el(),
    full: el(),
  }
  els.full.classList.add("terminal-clip-off")
  const timers = []
  const schedule = vi.fn((fn, ms) => {
    const t = { fn, ms, cancelled: false }
    timers.push(t)
    return () => (t.cancelled = true)
  })
  const fire = () => {
    for (const t of timers.splice(0)) if (!t.cancelled) t.fn()
  }
  const terminalInput = []
  const confirmAsked = []
  const term = { url: null, screen: "line one\nline two", lastUrl: () => term.url, visibleText: () => term.screen }
  // The shape of the island's guardedPaste: ask first for more than one line.
  const guardedPaste = vi.fn(async (text) => {
    if (needsConfirm(text)) {
      confirmAsked.push(text)
      if (!confirm) return false
    }
    terminalInput.push(text)
    return true
  })
  const clipboard = {
    readText: vi.fn(() => (readRejects ? Promise.reject(new Error("NotAllowedError")) : Promise.resolve(clipboardText))),
  }
  const copied = []
  const copy = vi.fn(async (text) => {
    copied.push(text)
    return copyOk
  })
  const openLink = vi.fn(() => true)
  const bar = createClipBar(els, { clipboard, copy, term, guardedPaste, openLink, schedule, budget: () => 40, nativeCopy })
  return { bar, els, term, fire, schedule, terminalInput, confirmAsked, copied, openLink, guardedPaste, clipboard }
}

const line = (els) => ({
  text: els.text.textContent,
  host: els.host.textContent,
  tick: !els.icon.classList.contains("terminal-clip-off"),
  idle: els.text.classList.contains("terminal-clip-idle"),
})

describe("host line states", () => {
  it("starts on No link yet with everything disabled", () => {
    const { els } = setup()
    expect(line(els)).toEqual({ text: "No link yet", host: "", tick: false, idle: true })
    for (const k of ["paste", "open", "copy", "screen"]) expect(els[k].disabled).toBe(true)
  })

  it("names the host of the last link, never the link itself", () => {
    const { bar, els, term } = setup()
    bar.setConnected(true)
    expect(line(els).text).toBe("No link yet")
    term.url = URL_A
    bar.refreshLink()
    expect(line(els)).toEqual({ text: "Link to", host: "claude.ai", tick: false, idle: false })
    expect(els.text.textContent + els.host.textContent).not.toContain("oauth")
    expect(els.open.getAttribute("aria-label")).toBe("Open link to claude.ai")
    expect(els.copy.getAttribute("aria-label")).toBe("Copy link to claude.ai")
    expect(els.open.disabled).toBe(false)
    expect(els.copy.disabled).toBe(false)
  })

  it("shows the real host of a userinfo trick, ellipsized from the start", () => {
    const { bar, els, term } = setup()
    bar.setConnected(true)
    term.url = "https://claude.ai@evil.example/x"
    bar.refreshLink()
    expect(els.host.textContent).toBe("evil.example")
  })

  it("a newer link replaces the old one; no link on screen clears the stale one (01a22883)", () => {
    const { bar, els, term } = setup()
    bar.setConnected(true)
    term.url = URL_B
    bar.refreshLink()
    expect(els.host.textContent).toBe("example.org")
    term.url = URL_A
    bar.refreshLink()
    expect(els.host.textContent).toBe("claude.ai")
    term.url = null
    bar.refreshLink()
    expect(bar.link).toBe(null)
    expect(line(els)).toEqual({ text: "No link yet", host: "", tick: false, idle: true })
    expect(els.open.disabled).toBe(true)
    expect(els.copy.disabled).toBe(true)
  })

  it("the session ending clears the link and disables all four", () => {
    const { bar, els, term } = setup()
    bar.setConnected(true)
    bar.setMode("rw")
    term.url = URL_A
    bar.refreshLink()
    bar.setConnected(false)
    expect(bar.link).toBe(null)
    expect(line(els).text).toBe("Session ended. Link forgotten.")
    expect(line(els).host).toBe("")
    for (const k of ["paste", "open", "copy", "screen"]) expect(els[k].disabled).toBe(true)
    expect(els.open.getAttribute("aria-label")).toBe("Open link")
  })

  it("budgets host characters by width", () => {
    expect(hostBudget(390)).toBe(40)
    expect(hostBudget(320)).toBe(31)
  })
})

describe("Paste", () => {
  it("is disabled in read-only and enabled in rw", () => {
    const { bar, els } = setup()
    bar.setConnected(true)
    expect(els.paste.disabled).toBe(true)
    expect(els.paste.getAttribute("disabled")).toBe("")
    bar.setMode("rw")
    expect(els.paste.disabled).toBe(false)
    expect(els.paste.getAttribute("disabled")).toBe(null)
    bar.setMode("ro")
    expect(els.paste.disabled).toBe(true)
  })

  it("does nothing in read-only, even if called", async () => {
    const { bar, clipboard } = setup({ clipboardText: "code" })
    bar.setConnected(true)
    await bar.paste()
    expect(clipboard.readText).not.toHaveBeenCalled()
  })

  it("pastes one line through the guard and says Pasted with the tick", async () => {
    const { bar, els, terminalInput, confirmAsked, guardedPaste } = setup({ clipboardText: "made-up-code-123" })
    bar.setConnected(true)
    bar.setMode("rw")
    await bar.handle("paste")
    expect(guardedPaste).toHaveBeenCalledWith("made-up-code-123")
    expect(confirmAsked).toEqual([])
    expect(terminalInput).toEqual(["made-up-code-123"])
    expect(line(els)).toMatchObject({ text: "Pasted", tick: true })
    expect(els.text.textContent).not.toContain("made-up")
  })

  it("routes a multi-line clipboard through the confirm guard", async () => {
    const yes = setup({ clipboardText: "line one\nline two", confirm: true })
    yes.bar.setConnected(true)
    yes.bar.setMode("rw")
    await yes.bar.paste()
    expect(yes.confirmAsked).toEqual(["line one\nline two"])
    expect(yes.terminalInput).toEqual(["line one\nline two"])

    const no = setup({ clipboardText: "line one\nline two", confirm: false })
    no.bar.setConnected(true)
    no.bar.setMode("rw")
    await no.bar.paste()
    expect(no.confirmAsked).toEqual(["line one\nline two"])
    expect(no.terminalInput).toEqual([])
    expect(line(no.els).text).toBe("No link yet")
  })

  it("says Nothing to paste for an empty clipboard", async () => {
    const { bar, els, guardedPaste } = setup({ clipboardText: "" })
    bar.setConnected(true)
    bar.setMode("rw")
    await bar.paste()
    expect(guardedPaste).not.toHaveBeenCalled()
    expect(line(els)).toMatchObject({ text: MESSAGES.nothing, tick: false })
  })

  it("swallows a refused clipboard read and says so", async () => {
    const { bar, els, guardedPaste } = setup({ readRejects: true })
    bar.setConnected(true)
    bar.setMode("rw")
    await expect(bar.paste()).resolves.toBeUndefined()
    expect(guardedPaste).not.toHaveBeenCalled()
    expect(line(els)).toMatchObject({ text: "Paste blocked. Try Paste again.", tick: false })
  })

  it("swallows a guard that throws", async () => {
    const { bar, guardedPaste } = setup({ clipboardText: "x" })
    guardedPaste.mockImplementationOnce(() => Promise.reject(new Error("boom")))
    bar.setConnected(true)
    bar.setMode("rw")
    await expect(bar.paste()).resolves.toBeUndefined()
  })
})

describe("Open, Copy and Copy screen", () => {
  it("Copy writes the LAST link and flashes Link copied, then reverts", async () => {
    const { bar, els, term, copied, fire, schedule } = setup()
    bar.setConnected(true)
    term.url = URL_B
    bar.refreshLink()
    term.url = URL_A
    bar.refreshLink()
    await bar.handle("copy")
    expect(copied).toEqual([URL_A])
    expect(line(els)).toEqual({ text: "Link copied", host: "", tick: true, idle: false })
    expect(schedule).toHaveBeenLastCalledWith(expect.any(Function), FLASH_MS)
    fire()
    expect(line(els)).toEqual({ text: "Link to", host: "claude.ai", tick: false, idle: false })
  })

  it("a second flash replaces the first and its timer", async () => {
    const { bar, els, term, fire } = setup()
    bar.setConnected(true)
    term.url = URL_A
    bar.refreshLink()
    await bar.copyLink()
    await bar.copyScreen()
    expect(line(els).text).toBe("Screen copied")
    fire()
    expect(line(els).text).toBe("Link to")
  })

  it("Copy screen copies the visible text", async () => {
    const { bar, els, copied } = setup()
    bar.setConnected(true)
    expect(els.screen.disabled).toBe(false)
    await bar.handle("screen")
    expect(copied).toEqual(["line one\nline two"])
    expect(line(els)).toMatchObject({ text: "Screen copied", tick: true })
  })

  it("a failed copy says so instead of claiming it worked", async () => {
    const { bar, els, term } = setup({ copyOk: false })
    bar.setConnected(true)
    term.url = URL_A
    bar.refreshLink()
    await bar.copyLink()
    expect(line(els)).toMatchObject({ text: "Couldn't copy", tick: false })
  })

  it("Open hands the last link to the shared opener", () => {
    const { bar, term, openLink } = setup()
    bar.setConnected(true)
    expect(bar.open()).toBe(false)
    expect(openLink).not.toHaveBeenCalled()
    term.url = URL_A
    bar.refreshLink()
    bar.handle("open", "evt")
    expect(openLink).toHaveBeenCalledWith("evt", URL_A)
  })

  it("does nothing before a session connects", async () => {
    const { bar, term, copied, openLink } = setup()
    term.url = URL_A
    bar.refreshLink()
    expect(bar.link).toBe(null)
    await bar.copyScreen()
    bar.open()
    expect(copied).toEqual([])
    expect(openLink).not.toHaveBeenCalled()
  })
})

describe("a link the program copied (OSC 52, task 01a22883)", () => {
  const FULL = "https://claude.com/cai/oauth/authorize?code=true&state=" + "A".repeat(43)
  const CUT = FULL.slice(0, 47)
  const fullShown = (els) => !els.full.classList.contains("terminal-clip-off")
  // The screen as the CLI leaves it: the link cut at the width, then its rest.
  const ON_SCREEN = [CUT, FULL.slice(47, 94), FULL.slice(94), "", "  Paste code here if prompted >"].join("\n")

  it("in the app: it becomes the current link and goes to the native clipboard, no button", async () => {
    const native = vi.fn(async () => true)
    const { bar, els, copied, term } = setup({ nativeCopy: native })
    term.screen = ON_SCREEN
    bar.setConnected(true)
    await bar.programCopied(FULL)
    expect(native).toHaveBeenCalledWith(FULL)
    expect(bar.link).toBe(FULL)
    expect(line(els)).toEqual({ text: "Full link copied", host: "", tick: true, idle: false })
    expect(fullShown(els)).toBe(false)
    expect(copied).toEqual([])
  })

  it("in Safari (no native copy): it offers Copy full link, and a tap copies the whole link", async () => {
    const { bar, els, copied, fire, term } = setup()
    term.screen = ON_SCREEN
    bar.setConnected(true)
    await bar.programCopied(FULL)
    expect(bar.link).toBe(FULL)
    expect(fullShown(els)).toBe(true)
    expect(els.open.disabled).toBe(false)
    await bar.handle("full")
    expect(copied).toEqual([FULL])
    expect(line(els).text).toBe("Full link copied")
    expect(fullShown(els)).toBe(false)
    fire()
    expect(line(els)).toEqual({ text: "Link to", host: "claude.com", tick: false, idle: false })
  })

  it("an app build whose copyText refuses or rejects falls back to the button", async () => {
    for (const native of [vi.fn(async () => false), vi.fn(async () => Promise.reject(new Error("UNIMPLEMENTED")))]) {
      const { bar, els, term } = setup({ nativeCopy: native })
      term.screen = ON_SCREEN
      bar.setConnected(true)
      await bar.programCopied(FULL)
      expect(fullShown(els)).toBe(true)
    }
  })

  it("survives a redraw that shows the link cut at the width, and is cleared when no link is on screen", async () => {
    const { bar, els, term } = setup()
    bar.setConnected(true)
    term.url = CUT
    term.screen = CUT
    bar.refreshLink()
    await bar.programCopied(FULL)
    bar.refreshLink()
    expect(bar.link).toBe(FULL)
    expect(fullShown(els)).toBe(true)
    term.url = null
    term.screen = "line one\nline two"
    bar.refreshLink()
    expect(bar.link).toBe(null)
    expect(fullShown(els)).toBe(false)
    expect(els.open.disabled).toBe(true)
  })

  it("stays while a short screen shows only its later rows, and goes when they go", async () => {
    const { bar, els, term } = setup()
    term.screen = ON_SCREEN
    bar.setConnected(true)
    await bar.programCopied(FULL)
    // The head scrolled above the top: lastUrl finds nothing, the tail rows are there.
    term.url = null
    term.screen = [FULL.slice(47, 94), FULL.slice(94), "", "  Paste code here if prompted >"].join("\n")
    bar.refreshLink()
    expect(bar.link).toBe(FULL)
    expect(fullShown(els)).toBe(true)
    // A row shorter than SHOWN_PART_CHARS is not enough.
    term.screen = "AAAAAAA\n  Paste code here if prompted >"
    bar.refreshLink()
    expect(bar.link).toBe(null)
  })

  it("a different link on screen replaces it; non-web and disconnected are ignored", async () => {
    const { bar, els, term } = setup()
    term.screen = ON_SCREEN
    await bar.programCopied(FULL)
    expect(bar.link).toBe(null)
    bar.setConnected(true)
    await bar.programCopied("javascript:alert(1)")
    expect(bar.link).toBe(null)
    await bar.programCopied(FULL)
    expect(bar.link).toBe(FULL)
    term.url = URL_B
    term.screen = URL_B + "\nline two"
    bar.refreshLink()
    expect(bar.link).toBe(URL_B)
    expect(fullShown(els)).toBe(false)
    await bar.programCopied(FULL)
    bar.setConnected(false)
    expect(bar.link).toBe(null)
    expect(fullShown(els)).toBe(false)
  })

  it("a link the screen does not show is refused: no link, no native copy, no Copy full link", async () => {
    const screens = [
      "line one\nline two",
      // A 15-char piece of it is one short of SHOWN_PART_CHARS.
      ["line one", FULL.slice(60, 75), "line two"].join("\n"),
    ]
    for (const screen of screens) {
      const native = vi.fn(async () => true)
      const app = setup({ nativeCopy: native })
      app.term.screen = screen
      app.bar.setConnected(true)
      await app.bar.programCopied(FULL)
      expect(native).toHaveBeenCalledTimes(0)
      expect(app.bar.link).toBe(null)
      expect(fullShown(app.els)).toBe(false)
      expect(line(app.els)).toEqual({ text: "No link yet", host: "", tick: false, idle: true })

      // Safari: nothing to tap either.
      const safari = setup()
      safari.term.screen = screen
      safari.bar.setConnected(true)
      await safari.bar.programCopied(FULL)
      expect(safari.bar.link).toBe(null)
      expect(fullShown(safari.els)).toBe(false)
      await safari.bar.handle("full")
      expect(safari.copied).toEqual([])
    }
  })

  it("a refused link leaves the current link alone", async () => {
    const native = vi.fn(async () => true)
    const { bar, els, term } = setup({ nativeCopy: native })
    term.url = URL_B
    term.screen = URL_B
    bar.setConnected(true)
    bar.refreshLink()
    await bar.programCopied(FULL)
    expect(native).toHaveBeenCalledTimes(0)
    expect(bar.link).toBe(URL_B)
    expect(fullShown(els)).toBe(false)
  })

  it("a 16+ char run of it on a visible row is enough (positive control)", async () => {
    const native = vi.fn(async () => true)
    const app = setup({ nativeCopy: native })
    app.term.screen = ["line one", FULL.slice(47, 94), "line two"].join("\n")
    app.bar.setConnected(true)
    await app.bar.programCopied(FULL)
    expect(native).toHaveBeenCalledTimes(1)
    expect(native).toHaveBeenCalledWith(FULL)
    expect(app.bar.link).toBe(FULL)

    const safari = setup()
    safari.term.screen = ["line one", FULL.slice(47, 63), "line two"].join("\n")
    safari.bar.setConnected(true)
    await safari.bar.programCopied(FULL)
    expect(safari.bar.link).toBe(FULL)
    expect(fullShown(safari.els)).toBe(true)
  })
})
