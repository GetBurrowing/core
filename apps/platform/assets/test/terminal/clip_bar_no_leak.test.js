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

const SENTINEL_URL = "https://claude.ai/oauth/authorize?state=sentinel-url-4c1d"
const SENTINEL_CODE = "sentinel-code-9e2b"
const SENTINELS = ["sentinel-url-4c1d", "sentinel-code-9e2b"]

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

function rig({ clipboardText = SENTINEL_CODE, readRejects = false, confirm = true } = {}) {
  // A wrapped terminal screen holding the sentinel link, as xterm's buffer gives it.
  const rows = [
    { text: "Open this link:", isWrapped: false },
    { text: SENTINEL_URL.slice(0, 30), isWrapped: false },
    { text: SENTINEL_URL.slice(30), isWrapped: true },
    { text: "Paste code here >", isWrapped: false },
  ]
  const allowed = { writeText: [], openLink: [], termPaste: [] }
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
  const els = { text: el(), host: el(), icon: el(), paste: el(), open: el(), copy: el(), screen: el() }
  const bar = createClipBar(els, {
    clipboard,
    copy: (text) => copyText(text, { clipboard, fallback: () => false }),
    term: {
      lastUrl: () => findLastUrl(joinWrappedRows(rows)),
      visibleText: () => joinWrappedRows(rows).join("\n"),
    },
    guardedPaste,
    openLink: (event, url) => {
      allowed.openLink.push(url)
      return true
    },
    schedule: () => () => {},
  })
  bar.setConnected(true)
  bar.setMode("rw")
  bar.refreshLink()
  return { bar, els, allowed }
}

const hits = () =>
  records.filter((r) => SENTINELS.some((s) => r.text.includes(s))).map((r) => `${r.sink}: ${r.text.slice(0, 80)}`)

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
