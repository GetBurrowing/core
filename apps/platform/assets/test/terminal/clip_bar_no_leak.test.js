// No-leak harness for the phone clipboard bar (task 01a225af stage 3).
//
// The link and the code are credentials. They may reach exactly three places:
// the clipboard (writeText), the opener (openLink) and the terminal as typed
// input (term.paste). This drives the real bar (clip_bar.js), the real paste
// guard (paste.js createGuardedPaste, which the island uses) and the real copy
// helper (copyText) with every other way out of the page instrumented, and
// asserts the sentinels reach none of them.
//
// Every instrument is proven live first (a probe through each must be
// recorded), so a dead instrument fails the test instead of passing it.

import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import { createClipBar } from "../../js/terminal/clip_bar.js"
import { createGuardedPaste } from "../../js/terminal/paste.js"
import { findLastUrl, joinWrappedRows } from "../../js/terminal/links.js"
import { copyText } from "../../js/hooks/copy_to_clipboard.js"
import { registerOsc52 } from "../../js/terminal/osc52.js"
import { createLinkProvider, lastUrl, visibleText } from "../../js/terminal/buffer_links.js"
import { fakeTerm, fixtureRows, fixtureUri } from "./login_fixture.js"

const SENTINEL_URL = "https://claude.ai/oauth/authorize?state=sentinel-url-4c1d"
const SENTINEL_CODE = "sentinel-code-9e2b"
const SENTINELS = ["sentinel-url-4c1d", "sentinel-code-9e2b"]

// The captured long sign-in URL (task 01a22883 fixture, 9 hard-broken rows at
// 40 cols) with every placeholder value swapped for a sentinel of the same
// length, so each row fragment and the joined URL are recognisable in a sink.
const FIX_TAG = "fxsentinel"
const fill = (n) => FIX_TAG.repeat(Math.ceil(n / FIX_TAG.length)).slice(0, n)
const sentinelize = (text) => text.replace(/A{4,}/g, (run) => fill(run.length))
const FIXTURE_URL = sentinelize(fixtureUri("long40"))
const FIXTURE_ROWS = (() => {
  const rows = fixtureRows("long40")
  const first = rows.findIndex((r) => r.text.startsWith("https://"))
  let at = 0
  return rows.map((r, i) => {
    if (i < first || at >= FIXTURE_URL.length) return r
    const text = FIXTURE_URL.slice(at, at + r.text.length)
    at += r.text.length
    return { ...r, text }
  })
})()

// ---- instruments ------------------------------------------------------------

let records
const record = (sink, args) => records.push({ sink, text: flatten(args) })

function flatten(value) {
  try {
    if (typeof value === "string") return value
    if (value instanceof ArrayBuffer) return Buffer.from(value).toString("latin1")
    if (ArrayBuffer.isView(value)) return Buffer.from(value.buffer, value.byteOffset, value.byteLength).toString("latin1")
    if (value instanceof Error) return `${value.message} ${value.stack ?? ""}`
    if (Array.isArray(value)) return value.map(flatten).join(" ")
    if (value && typeof value === "object") return JSON.stringify(value)
    return String(value)
  } catch {
    return String(value)
  }
}

function storage(name) {
  const data = new Map()
  return {
    setItem: (k, v) => {
      record(name, [k, v])
      data.set(String(k), String(v))
    },
    getItem: (k) => (data.has(String(k)) ? data.get(String(k)) : null),
    removeItem: (k) => data.delete(String(k)),
    clear: () => data.clear(),
    dump: () => [...data.entries()].flat().join(" "),
  }
}

const CONSOLE_METHODS = Object.keys(console).filter((k) => typeof console[k] === "function")

function install() {
  records = []
  for (const m of CONSOLE_METHODS) vi.spyOn(console, m).mockImplementation((...a) => record(`console.${m}`, a))
  vi.stubGlobal("fetch", vi.fn(async (url, init) => {
    record("fetch", [url, init?.body])
    return { ok: true }
  }))
  vi.stubGlobal(
    "XMLHttpRequest",
    class {
      open(...a) {
        record("xhr.open", a)
      }
      send(body) {
        record("xhr.send", [body])
      }
      setRequestHeader() {}
    },
  )
  vi.stubGlobal(
    "WebSocket",
    class {
      constructor(url) {
        this.url = url
      }
      send(data) {
        record(`ws.send ${this.url}`, [data])
      }
      close() {}
    },
  )
  vi.stubGlobal("navigator", {
    sendBeacon: (url, data) => {
      record("sendBeacon", [url, data])
      return true
    },
  })
  vi.stubGlobal("indexedDB", { open: (...a) => record("indexedDB.open", a) })
  vi.stubGlobal("localStorage", storage("localStorage"))
  vi.stubGlobal("sessionStorage", storage("sessionStorage"))
}

const pushEvent = (event, payload, cb) => record("pushEvent", [event, payload])

let unhandled
const onUnhandled = (reason) => unhandled.push(flatten(reason))

beforeEach(() => {
  install()
  unhandled = []
  process.on("unhandledRejection", onUnhandled)
})

afterEach(() => {
  process.off("unhandledRejection", onUnhandled)
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
})

// ---- the page, faked only where the browser is ---------------------------

function rig({ clipboardText = SENTINEL_CODE, readRejects = false, confirm = true, termApi = null, native = false } = {}) {
  // A wrapped terminal screen holding the sentinel link, as xterm's buffer gives it.
  const rows = [
    { text: "Open this link:", isWrapped: false },
    { text: SENTINEL_URL.slice(0, 30), isWrapped: false },
    { text: SENTINEL_URL.slice(30), isWrapped: true },
    { text: "Paste code here >", isWrapped: false },
  ]
  const allowed = { writeText: [], openLink: [], termPaste: [], nativeCopy: [] }
  const clipboard = {
    readText: () => (readRejects ? Promise.reject(new Error("NotAllowedError")) : Promise.resolve(clipboardText)),
    writeText: async (text) => {
      allowed.writeText.push(text)
    },
  }
  const term = {
    paste: (text) => allowed.termPaste.push(text),
  }
  const guardedPaste = createGuardedPaste({
    getTerm: () => term,
    getMode: () => "rw",
    confirm: async () => confirm,
  })
  const el = () => {
    const classes = new Set()
    return {
      textContent: "",
      disabled: false,
      classList: { add: (c) => classes.add(c), remove: (c) => classes.delete(c) },
      setAttribute() {},
      removeAttribute() {},
    }
  }
  const els = { text: el(), host: el(), icon: el(), paste: el(), open: el(), copy: el(), screen: el(), full: el() }
  const bar = createClipBar(els, {
    clipboard,
    copy: (text) => copyText(text, { clipboard, fallback: () => false }),
    term: termApi ?? {
      lastUrl: () => findLastUrl(joinWrappedRows(rows)),
      visibleText: () => joinWrappedRows(rows).join("\n"),
    },
    guardedPaste,
    openLink: (event, url) => {
      allowed.openLink.push(url)
      return true
    },
    schedule: () => () => {},
    nativeCopy: native
      ? async (text) => {
          allowed.nativeCopy.push(text)
          return true
        }
      : null,
  })
  bar.setConnected(true)
  bar.setMode("rw")
  bar.refreshLink()
  return { bar, els, allowed }
}

const hits = (sentinels = SENTINELS) =>
  records.filter((r) => sentinels.some((s) => r.text.includes(s))).map((r) => `${r.sink}: ${r.text.slice(0, 80)}`)

const storageDump = () => `${localStorage.dump()} ${sessionStorage.dump()}`

// ---- tests ------------------------------------------------------------------

describe("the no-leak instruments are live", () => {
  it("records a probe through every instrument", async () => {
    for (const m of CONSOLE_METHODS) console[m](`probe-${m}`)
    await fetch("/probe", { body: "probe-fetch" })
    const xhr = new XMLHttpRequest()
    xhr.open("POST", "/probe-xhr")
    xhr.send("probe-xhr-body")
    new WebSocket("wss://probe.invalid/ws").send("probe-ws")
    new WebSocket("wss://probe.invalid/ws").send(new TextEncoder().encode("probe-ws-bytes"))
    navigator.sendBeacon("/probe", "probe-beacon")
    indexedDB.open("probe-idb")
    localStorage.setItem("probe", "probe-local")
    sessionStorage.setItem("probe", "probe-session")
    pushEvent("probe", { v: "probe-push" })

    const seen = (sink, text) => records.some((r) => r.sink === sink && r.text.includes(text))
    for (const m of CONSOLE_METHODS) expect(seen(`console.${m}`, `probe-${m}`), `console.${m}`).toBe(true)
    expect(CONSOLE_METHODS).toEqual(expect.arrayContaining(["log", "info", "warn", "error", "debug", "trace"]))
    expect(seen("fetch", "probe-fetch")).toBe(true)
    expect(seen("xhr.open", "/probe-xhr")).toBe(true)
    expect(seen("xhr.send", "probe-xhr-body")).toBe(true)
    expect(seen("ws.send wss://probe.invalid/ws", "probe-ws")).toBe(true)
    expect(seen("ws.send wss://probe.invalid/ws", "probe-ws-bytes")).toBe(true)
    expect(seen("sendBeacon", "probe-beacon")).toBe(true)
    expect(seen("indexedDB.open", "probe-idb")).toBe(true)
    expect(seen("localStorage", "probe-local")).toBe(true)
    expect(seen("sessionStorage", "probe-session")).toBe(true)
    expect(seen("pushEvent", "probe-push")).toBe(true)
  })

  it("the hit finder sees a sentinel written to a sink", () => {
    console.log(`x ${SENTINEL_CODE}`)
    expect(hits()).toHaveLength(1)
  })
})

describe("the link and the code reach only the clipboard, the opener and the terminal", () => {
  it("Open, Copy link and Copy screen", async () => {
    const { bar, els, allowed } = rig()
    expect(bar.link).toBe(SENTINEL_URL)

    await bar.handle("open")
    await bar.handle("copy")
    await bar.handle("screen")

    expect(allowed.openLink).toEqual([SENTINEL_URL])
    expect(allowed.writeText[0]).toBe(SENTINEL_URL)
    expect(allowed.writeText[1]).toContain(SENTINEL_URL)
    expect(hits()).toEqual([])
    expect(storageDump()).not.toMatch(/sentinel/)
    expect(els.text.textContent + els.host.textContent).not.toMatch(/sentinel/)
    expect(unhandled).toEqual([])
  })

  it("OSC 52 (the CLI's c to copy): the link reaches the native clipboard, or the page clipboard on a tap, and nowhere else", async () => {
    const osc = (rigged) => {
      let handler
      registerOsc52({ parser: { registerOscHandler: (_id, fn) => ((handler = fn), { dispose() {} }) } }, (u) =>
        rigged.bar.programCopied(u),
      )
      return (payload) => handler(payload)
    }
    const b64 = btoa(SENTINEL_URL)

    const app = rig({ native: true })
    expect(osc(app)(";" + b64)).toBe(true)
    await Promise.resolve()
    expect(app.allowed.nativeCopy).toEqual([SENTINEL_URL])
    expect(app.allowed.writeText).toEqual([])

    const safari = rig()
    osc(safari)(";" + b64)
    await safari.bar.handle("full")
    expect(safari.allowed.writeText).toEqual([SENTINEL_URL])
    expect(safari.allowed.nativeCopy).toEqual([])

    for (const r of [app, safari]) {
      expect(r.els.text.textContent + r.els.host.textContent).not.toMatch(/sentinel/)
    }
    expect(hits()).toEqual([])
    expect(storageDump()).not.toMatch(/sentinel/)
    expect(unhandled).toEqual([])
  })

  it("a one-line Paste puts the code in the terminal and nowhere else", async () => {
    const { bar, els, allowed } = rig({ clipboardText: SENTINEL_CODE })
    await bar.handle("paste")
    // The required positive: the code DOES reach the terminal as input.
    expect(allowed.termPaste).toEqual([SENTINEL_CODE])
    expect(hits()).toEqual([])
    expect(storageDump()).not.toMatch(/sentinel/)
    expect(els.text.textContent).toBe("Pasted")
    expect(unhandled).toEqual([])
  })

  it("a two-line Paste, confirmed and declined", async () => {
    const two = `${SENTINEL_CODE}\n${SENTINEL_URL}`

    const yes = rig({ clipboardText: two, confirm: true })
    await yes.bar.paste()
    expect(yes.allowed.termPaste).toEqual([two])

    const no = rig({ clipboardText: two, confirm: false })
    await no.bar.paste()
    expect(no.allowed.termPaste).toEqual([])

    expect(hits()).toEqual([])
    expect(storageDump()).not.toMatch(/sentinel/)
    expect(unhandled).toEqual([])
  })

  it("a refused clipboard read leaks nothing and throws nothing", async () => {
    const { bar, els, allowed } = rig({ readRejects: true })
    await expect(bar.paste()).resolves.toBeUndefined()
    expect(allowed.termPaste).toEqual([])
    expect(els.text.textContent).toBe("Paste blocked. Try Paste again.")
    expect(records.filter((r) => r.sink !== "pushEvent")).toEqual([])
    expect(unhandled).toEqual([])
  })

  it("drives the whole set with no record in any instrument at all", async () => {
    const { bar } = rig()
    await bar.handle("open")
    await bar.handle("copy")
    await bar.handle("screen")
    await bar.handle("paste")
    bar.setConnected(false)
    expect(records).toEqual([])
  })
})

describe("the captured hard-broken sign-in URL, joined, reaches only the clipboard and the opener", () => {
  it("the sentinel fixture is the real layout: 9 rows that join to one URL", () => {
    expect(FIXTURE_URL).toHaveLength(346)
    expect(FIXTURE_URL).toContain(FIX_TAG)
    const urlRows = FIXTURE_ROWS.filter((r) => FIXTURE_URL.includes(r.text) && r.text.length > 0)
    expect(urlRows).toHaveLength(9)
    expect(FIXTURE_ROWS.every((r) => r.isWrapped === false)).toBe(true)
  })

  it("Open, Copy link, Copy screen and a tap on every row, through buffer_links over the fixture", async () => {
    const term = fakeTerm(FIXTURE_ROWS, 40)
    const { bar, allowed } = rig({ termApi: { lastUrl: () => lastUrl(term), visibleText: () => visibleText(term) } })
    expect(bar.link).toBe(FIXTURE_URL)

    await bar.handle("open")
    await bar.handle("copy")
    await bar.handle("screen")

    const tapped = []
    const provider = createLinkProvider(term, (event, url) => tapped.push(url))
    for (let y = 1; y <= FIXTURE_ROWS.length; y++) {
      provider.provideLinks(y, (links) => links?.forEach((l) => l.activate({}, l.text)))
    }

    expect(allowed.openLink).toEqual([FIXTURE_URL])
    expect(allowed.writeText[0]).toBe(FIXTURE_URL)
    expect(tapped).toHaveLength(9)
    expect(new Set(tapped)).toEqual(new Set([FIXTURE_URL]))
    expect(hits([FIX_TAG])).toEqual([])
    expect(storageDump()).not.toMatch(FIX_TAG)
    expect(records).toEqual([])
    expect(unhandled).toEqual([])
  })

  it("the hit finder sees a fixture fragment written to a sink", () => {
    console.log(FIXTURE_ROWS.find((r) => r.text.includes(FIX_TAG)).text)
    expect(hits([FIX_TAG])).toHaveLength(1)
  })
})
