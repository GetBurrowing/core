import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"

/**
 * VoiceTab inside the Burrow Mac app (task 01a22e19 stage 2). The Mac app
 * marks its window with `window.BurrowDesktop` and never a forged
 * `window.Capacitor`. Inside it the hook must NEVER call getUserMedia, push
 * `voice_start` or build a LiveKit Room, for ANY reason the bridge gives or
 * when the bridge is missing, broken or its island fails to load: the
 * canvas's rule is that a broken bridge never means server transcription.
 * Assertions are on what reached the server (pushEvent), getUserMedia, the
 * LiveKit Room constructor and the bridge.
 */

const lk = vi.hoisted(() => ({ rooms: [] }))

vi.mock("livekit-client", async (importOriginal) => {
  const actual = await importOriginal()
  class Room {
    constructor() {
      lk.rooms.push(this)
      this.localParticipant = { setMicrophoneEnabled: () => Promise.resolve(), getTrackPublication: () => null }
    }
    on() {
      return this
    }
    connect() {
      return Promise.resolve()
    }
    disconnect() {
      return Promise.resolve()
    }
  }
  return { ...actual, Room }
})

import VoiceTab, { DESKTOP_NOTICE_TEXT } from "../../js/hooks/voice_tab.js"
import VoiceTabNative, { DESKTOP_POLL_MS } from "../../js/hooks/voice_tab_native_runtime.js"

const READY = { onDeviceSpeech: true, reason: null, locale: "en-US", testBuild: false, micPermission: "granted", host: "macos" }
const down = (reason, extra = {}) => ({ onDeviceSpeech: false, reason, locale: "en-US", micPermission: "granted", host: "macos", ...extra })

function fakeBridge({ caps = READY, prepare, start } = {}) {
  const listeners = {}
  let current = caps
  const plugin = {
    listeners,
    setCaps(next) {
      current = next
    },
    capabilities: vi.fn(() => (typeof current === "function" ? current() : Promise.resolve(current))),
    prepare: vi.fn(prepare || (() => Promise.reject(new Error("PREPARE_FAILED")))),
    start: vi.fn(start || (() => Promise.resolve({ started: true, route: null }))),
    stop: vi.fn(() => Promise.resolve({ text: "" })),
    cancel: vi.fn(() => Promise.resolve()),
    speak: vi.fn(() => Promise.resolve({})),
    stopSpeaking: vi.fn(() => Promise.resolve()),
    voices: vi.fn(() => Promise.resolve({ voices: [], default: null })),
    openSettings: vi.fn(() => Promise.resolve({ opened: true })),
    addListener: vi.fn((event, fn) => {
      listeners[event] = fn
      return { remove: vi.fn(() => delete listeners[event]) }
    }),
    emit(event, data) {
      if (listeners[event]) listeners[event](data)
    },
  }
  return plugin
}

// ── a tiny DOM ────────────────────────────────────────────────────────────

let docListeners
let winListeners
let noticeText
let headScripts

function fakeDocument() {
  docListeners = {}
  headScripts = []
  noticeText = { textContent: "Voice needs macOS 26 or later on this Mac. You can still type to Burrow." }
  return {
    visibilityState: "visible",
    getElementById: (id) => (id === DESKTOP_NOTICE_TEXT ? noticeText : null),
    createElement: (tag) => ({ tag, setAttribute() {}, appendChild() {}, remove() {} }),
    head: {
      appendChild(node) {
        headScripts.push(node)
      },
    },
    addEventListener: (t, fn) => ((docListeners[t] ||= []).push(fn)),
    removeEventListener: (t, fn) => (docListeners[t] = (docListeners[t] || []).filter((f) => f !== fn)),
  }
}

function install({ bridge, island = true, marker = true } = {}) {
  winListeners = {}
  const win = {
    __burrowVoiceNative: island ? VoiceTabNative : undefined,
    addEventListener: (t, fn) => ((winListeners[t] ||= []).push(fn)),
    removeEventListener: (t, fn) => (winListeners[t] = (winListeners[t] || []).filter((f) => f !== fn)),
  }
  if (marker) win.BurrowDesktop = { host: "macos", voiceBridge: 1, Plugins: bridge ? { BurrowVoice: bridge } : {} }
  vi.stubGlobal("window", win)
  return win
}

async function mount({ ariaDisabled = false } = {}) {
  const mic = {
    id: "mic",
    disabled: false,
    attrs: ariaDisabled ? { "aria-disabled": "true" } : {},
    getAttribute(k) {
      return k in this.attrs ? this.attrs[k] : null
    },
    setPointerCapture() {},
    releasePointerCapture() {},
    closest() {
      return this
    },
    getBoundingClientRect: () => ({ left: 0, right: 96, top: 0, bottom: 96 }),
  }
  const listeners = {}
  const pushed = []
  const el = {
    dataset: { userId: "u1", partnerId: "a1" },
    addEventListener: (type, fn) => (listeners[type] = fn),
    removeEventListener: (type) => delete listeners[type],
    querySelector: (sel) => (sel === "#mic" ? mic : null),
    querySelectorAll: () => [],
  }
  const gum = vi.fn(() => Promise.resolve({ getTracks: () => [{ stop() {} }] }))
  vi.stubGlobal("navigator", { mediaDevices: { getUserMedia: gum } })

  const hook = Object.create(VoiceTab)
  hook.el = el
  hook.pushEvent = (event, payload, cb) => {
    pushed.push([event, payload])
    if (event === "voice_start" && cb) cb({ ok: true, token: "tok", url: "ws://lk.test", room: "dm" })
    if (event === "voice_native_turn" && cb) cb({ ok: true })
  }
  hook.handleEvent = () => {}
  hook.mounted()
  const fire = (type, event) => listeners[type] && listeners[type](event)
  return {
    hook,
    mic,
    gum,
    pushed,
    events: () => pushed.map(([e]) => e),
    sent: (name) => pushed.filter(([e]) => e === name).map(([, p]) => p),
    press: async () => {
      fire("pointerdown", { target: mic, button: 0, pointerId: 1, clientX: 48, clientY: 48, preventDefault() {} })
      await settle()
      fire("pointerup", { target: mic, pointerId: 1 })
      await settle()
      fire("keydown", { target: mic, key: " ", preventDefault() {} })
      await settle()
      fire("keyup", { target: mic, key: " ", preventDefault() {} })
      fire("keydown", { target: mic, key: "Enter", preventDefault() {} })
      await settle()
    },
  }
}

const settle = async () => {
  for (let i = 0; i < 8; i++) await new Promise((r) => setTimeout(r, 0))
}

const focus = () => (winListeners.focus || []).forEach((fn) => fn({}))
const click = (action) => {
  const target = {
    getAttribute: (k) => (k === "data-desktop-action" ? action : null),
    closest(sel) {
      return sel === "[data-desktop-action]" ? this : null
    },
  }
  ;(docListeners.click || []).forEach((fn) => fn({ target }))
}

const expectNoServerPath = (t) => {
  expect(t.gum).not.toHaveBeenCalled()
  expect(t.events()).not.toContain("voice_start")
  expect(t.events()).not.toContain("voice_press")
  expect(lk.rooms.length).toBe(0)
}

beforeEach(() => {
  lk.rooms = []
  vi.stubGlobal("performance", { now: () => 0 })
  vi.stubGlobal("document", fakeDocument())
  vi.stubGlobal("requestAnimationFrame", (fn) => setTimeout(fn, 0))
})

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

// ── never the server path ─────────────────────────────────────────────────

describe("inside the Mac app a press never reaches the server path", () => {
  const REASONS = ["os_too_old", "unavailable", "locale_unsupported", "mic_restricted", "no_input_device", "speech_permission_restricted", "bogus"]

  for (const reason of REASONS) {
    it(`when the bridge says ${reason}`, async () => {
      const bridge = fakeBridge({ caps: down(reason) })
      install({ bridge })
      const t = await mount()
      await t.hook._probe
      await settle()
      const expected = reason === "bogus" ? "unknown" : reason
      expect(t.sent("voice_native_ready")).toEqual([{ available: false, reason: expected, host: "macos", initial: true }])
      await t.press()
      expectNoServerPath(t)
      expect(bridge.start).not.toHaveBeenCalled()
    })
  }

  it("when the plugin is missing: bridge_missing", async () => {
    install({ bridge: null })
    const t = await mount()
    await t.hook._probe
    expect(t.sent("voice_native_ready")).toEqual([{ available: false, reason: "bridge_missing", host: "macos", initial: true }])
    await t.press()
    expectNoServerPath(t)
  })

  it("when capabilities() throws: bridge_missing", async () => {
    const bridge = fakeBridge({ caps: () => Promise.reject(new Error("UNIMPLEMENTED")) })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    expect(t.sent("voice_native_ready").at(-1)).toMatchObject({ available: false, reason: "bridge_missing", host: "macos" })
    await t.press()
    expectNoServerPath(t)
  })

  it("when the island fails to load: bridge_missing", async () => {
    install({ bridge: fakeBridge(), island: false })
    const t = await mount()
    expect(headScripts.length).toBe(1)
    headScripts[0].onerror()
    await t.hook._probe
    expect(t.sent("voice_native_ready")).toEqual([{ available: false, reason: "bridge_missing", host: "macos", initial: true }])
    await t.press()
    expectNoServerPath(t)
  })

  it("while the probe is still out (a hanging bridge), a press does nothing", async () => {
    const bridge = fakeBridge({ caps: () => new Promise(() => {}) })
    install({ bridge })
    const t = await mount()
    await t.press()
    expectNoServerPath(t)
  })

  it("when the download fails: prepare_failed, and still no server path", async () => {
    const bridge = fakeBridge({ caps: down("assets_missing") })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    await settle()
    expect(t.sent("voice_native_ready")).toEqual([
      { available: false, reason: "assets_missing", host: "macos", initial: true },
      { available: false, reason: "prepare_failed", host: "macos" },
    ])
    await t.press()
    expectNoServerPath(t)
  })

  it("a browser (no marker) still takes today's path: the guard is Mac-only", async () => {
    vi.stubGlobal("window", { addEventListener() {}, removeEventListener() {} })
    const t = await mount()
    await t.hook._probe
    await t.press()
    expect(t.gum).toHaveBeenCalled()
    expect(t.events()).toContain("voice_start")
  })
})

// ── the device path on a ready Mac ────────────────────────────────────────

describe("a ready Mac", () => {
  it("announces the device path with host macos and starts turns on the bridge", async () => {
    const bridge = fakeBridge()
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    expect(t.sent("voice_native_ready")).toEqual([
      { available: true, reason: null, locale: "en-US", test_build: false, route: null, host: "macos", initial: true },
    ])
    expect(t.sent("voice_native_permission")).toEqual([])
    await t.press()
    expect(bridge.start).toHaveBeenCalled()
    expectNoServerPath(t)
  })

  it("a mic refused at the first tap is the notice line, pushed as a change", async () => {
    const bridge = fakeBridge({
      start: () => Promise.resolve({ started: false, reason: "mic_permission_denied", micPermission: "denied" }),
    })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    await t.press()
    expect(t.sent("voice_native_permission")[0]).toEqual({ mic: "denied" })
    expect(t.hook._desktopNotice).toBe("mic_permission_denied")
    expectNoServerPath(t)
  })

  it("a start refused no_input_device shows that line, not a mic failure", async () => {
    const bridge = fakeBridge({ start: () => Promise.resolve({ started: false, reason: "no_input_device" }) })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    await t.press()
    expect(t.sent("voice_native_ready").at(-1)).toEqual({ available: false, reason: "no_input_device", host: "macos" })
    expect(t.events()).not.toContain("voice_mic_failed")
  })
})

// ── the line clears: focus re-probe, polling, Retry, Open System Settings ──

describe("the notice line", () => {
  it("a denied mic present on open is initial; a grant in System Settings clears it at the next focus", async () => {
    const bridge = fakeBridge({ caps: { ...READY, micPermission: "denied" } })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    expect(t.sent("voice_native_permission")).toEqual([{ mic: "denied", host: "macos", initial: true }])

    // Focus with nothing changed: probed again, nothing pushed.
    focus()
    await settle()
    expect(bridge.capabilities).toHaveBeenCalledTimes(2)
    expect(t.sent("voice_native_ready").length).toBe(1)

    bridge.setCaps(READY)
    focus()
    await settle()
    expect(bridge.capabilities).toHaveBeenCalledTimes(3)
    expect(t.sent("voice_native_ready").at(-1)).toMatchObject({ available: true, host: "macos" })
    expect(t.sent("voice_native_ready").at(-1).initial).toBeUndefined()
    expect(t.hook._desktopNotice).toBe(null)

    // No line up: focus does not probe.
    focus()
    await settle()
    expect(bridge.capabilities).toHaveBeenCalledTimes(3)
  })

  it("focus re-probes a down line and goes native once the Mac is ready", async () => {
    const bridge = fakeBridge({ caps: down("mic_restricted") })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    bridge.setCaps(READY)
    focus()
    await settle()
    expect(t.sent("voice_native_ready").at(-1)).toMatchObject({ available: true, host: "macos" })
    await t.press()
    expect(bridge.start).toHaveBeenCalled()
    expectNoServerPath(t)
  })

  it("no microphone is polled, and clears when one is connected", async () => {
    vi.useFakeTimers()
    const bridge = fakeBridge({ caps: down("no_input_device") })
    install({ bridge })
    const t = await mount()
    await vi.advanceTimersByTimeAsync(0)
    await t.hook._probe
    expect(bridge.capabilities).toHaveBeenCalledTimes(1)
    await vi.advanceTimersByTimeAsync(DESKTOP_POLL_MS)
    expect(bridge.capabilities).toHaveBeenCalledTimes(2)
    bridge.setCaps(READY)
    await vi.advanceTimersByTimeAsync(DESKTOP_POLL_MS)
    expect(t.sent("voice_native_ready").at(-1)).toMatchObject({ available: true, host: "macos" })
    await vi.advanceTimersByTimeAsync(DESKTOP_POLL_MS * 3)
    expect(bridge.capabilities).toHaveBeenCalledTimes(3)
    t.hook.destroyed()
  })

  it("Open System Settings opens the Microphone pane", async () => {
    const bridge = fakeBridge({ caps: { ...READY, micPermission: "denied" } })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    click("open-settings")
    expect(bridge.openSettings).toHaveBeenCalledWith({ pane: "microphone" })
  })

  it("a tap on an aria-disabled mic re-announces: cleared, then set on the next frame", async () => {
    const bridge = fakeBridge({ caps: down("no_input_device") })
    install({ bridge })
    const t = await mount({ ariaDisabled: true })
    await t.hook._probe
    const text = noticeText.textContent
    const seen = []
    vi.stubGlobal("requestAnimationFrame", (fn) => {
      seen.push(noticeText.textContent)
      fn()
    })
    await t.press()
    expect(seen[0]).toBe("")
    expect(noticeText.textContent).toBe(text)
    expect(bridge.start).not.toHaveBeenCalled()
    expectNoServerPath(t)
  })

  it("destroyed() removes the focus and click listeners", async () => {
    install({ bridge: fakeBridge({ caps: down("os_too_old") }) })
    const t = await mount()
    await t.hook._probe
    expect((winListeners.focus || []).length).toBe(1)
    t.hook.destroyed()
    expect((winListeners.focus || []).length).toBe(0)
    expect((docListeners.click || []).length).toBe(0)
  })
})

// ── first-use speech download (stage 1 M2) ────────────────────────────────

describe("the speech download", () => {
  it("pushes whole percents from model {asset: speech}, then goes native", async () => {
    let done
    const bridge = fakeBridge({ caps: down("assets_missing"), prepare: () => new Promise((r) => (done = r)) })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    await settle()
    expect(t.sent("voice_native_ready")).toEqual([{ available: false, reason: "assets_missing", host: "macos", initial: true }])
    bridge.emit("model", { state: "downloading", received: 0, total: 0, asset: "speech" })
    bridge.emit("model", { state: "downloading", received: 10, total: 100, asset: "speech" })
    bridge.emit("model", { state: "downloading", received: 10.5, total: 100, asset: "speech" })
    bridge.emit("model", { state: "downloading", received: 50, total: 100 })
    bridge.emit("model", { state: "downloading", received: 42, total: 100, asset: "speech" })
    expect(t.sent("voice_desktop_progress")).toEqual([{ percent: 10 }, { percent: 42 }])
    await t.press()
    expectNoServerPath(t)
    expect(bridge.start).not.toHaveBeenCalled()

    done(READY)
    await settle()
    expect(t.sent("voice_native_ready").at(-1)).toMatchObject({ available: true, host: "macos" })
    expect(t.sent("voice_native_ready").at(-1).initial).toBeUndefined()
    expect(t.sent("voice_native_model")).toEqual([])
  })

  it("a failed download reads prepare_failed; Retry prepares again", async () => {
    const bridge = fakeBridge({ caps: down("assets_missing") })
    install({ bridge })
    const t = await mount()
    await t.hook._probe
    await settle()
    expect(bridge.prepare).toHaveBeenCalledTimes(1)
    expect(t.sent("voice_native_ready").at(-1)).toEqual({ available: false, reason: "prepare_failed", host: "macos" })
    click("retry")
    await settle()
    expect(bridge.prepare).toHaveBeenCalledTimes(2)
    expectNoServerPath(t)
  })
})
