import { describe, it, expect, beforeEach, vi } from "vitest"
import MeetingBar, { nativeCallOwnsMedia, toggleLocalMedia } from "../../js/hooks/meeting_bar.js"
import { classify, watch } from "../../js/lib/meeting_bar_conn.js"
import { registerRoom, __resetForTests as resetDevices } from "../../js/lib/media_devices.js"

// Task 01a2ba9f stage 4 review. Inside the iPhone app (a BurrowMeetings
// plugin on the page) only a call MeetingClient handed to the plugin (a
// calendar meeting, a DM call: a payload with a meeting id) is native. A
// channel call there is a web Room, registered as the page's "meeting" room.
// The strip read every call in the app as native: a live web Room showed
// "Microphone status unavailable" on Tasks and had no Mute.

function appWindow({ room = null } = {}) {
  const listeners = new Map()
  const plugin = {
    state: vi.fn(async () => ({})),
    setMuted: vi.fn(async () => ({})),
    capabilities: vi.fn(async () => ({ mic: true })),
  }
  return {
    __livekit_room: room,
    __livekitRoom: room,
    navigator: { onLine: true },
    Capacitor: { isNativePlatform: () => true, Plugins: { BurrowMeetings: plugin } },
    plugin,
    addEventListener(type, cb) {
      listeners.set(type, [...(listeners.get(type) || []), cb])
    },
    removeEventListener(type, cb) {
      listeners.set(type, (listeners.get(type) || []).filter((f) => f !== cb))
    },
    dispatchEvent(event) {
      for (const cb of [...(listeners.get(event.type) || [])]) cb(event)
      return true
    },
  }
}

function webRoom({ mic = true } = {}) {
  const lp = {
    identity: "user:me",
    isMicrophoneEnabled: mic,
    isCameraEnabled: false,
    setMicrophoneEnabled: vi.fn(async (on) => {
      lp.isMicrophoneEnabled = on
    }),
    setCameraEnabled: vi.fn(async () => {}),
  }
  return { state: "connected", localParticipant: lp, on() {}, off() {} }
}

// No call client (#meeting-client) on the page: Tasks, Calendar.
const noClientDoc = { getElementById: () => null, addEventListener() {}, removeEventListener() {} }

beforeEach(() => resetDevices())

describe("nativeCallOwnsMedia inside the app", () => {
  it("a channel call's web Room is not native", () => {
    const room = webRoom()
    registerRoom(room, "meeting")
    expect(nativeCallOwnsMedia(appWindow({ room }))).toBe(false)
  })

  it("a call handed to the plugin (no web Room) is native", () => {
    expect(nativeCallOwnsMedia(appWindow())).toBe(true)
  })

  it("a native call's camera-only companion Room does not make it a web call", () => {
    // The companion sits on window.__livekit_room but is never registered
    // as the "meeting" room (meeting_client.js `_adoptRoom`).
    expect(nativeCallOwnsMedia(appWindow({ room: webRoom() }))).toBe(true)
  })

  it("outside the app nothing is native, Room or not", () => {
    const win = appWindow()
    win.Capacitor.isNativePlatform = () => false
    expect(nativeCallOwnsMedia(win)).toBe(false)
  })
})

describe("the strip's Mute inside the app, with no call client mounted", () => {
  it("mutes a channel call's web Room itself and reports the confirmed state", async () => {
    const room = webRoom({ mic: true })
    registerRoom(room, "meeting")
    const win = appWindow({ room })
    const push = vi.fn()

    const how = await toggleLocalMedia("mic", { win, doc: noClientDoc, push })

    expect(how).toBe("room")
    expect(room.localParticipant.setMicrophoneEnabled).toHaveBeenCalledWith(false)
    expect(win.plugin.setMuted).not.toHaveBeenCalled()
    expect(push).toHaveBeenCalledWith("meeting_media_confirmed", { mic: false, camera: false })
  })

  it("asks the plugin for a native call (no web Room)", async () => {
    const win = appWindow()
    const island = { toggleMic: vi.fn(async () => "native") }
    win.__burrow_meeting_bar_native = island
    const push = vi.fn()

    const how = await toggleLocalMedia("mic", { win, doc: noClientDoc, push })

    expect(how).toBe("native")
    expect(island.toggleMic).toHaveBeenCalledTimes(1)
    expect(push).not.toHaveBeenCalledWith("meeting_media_confirmed", expect.anything())
  })
})

describe("the strip's connection watch inside the app", () => {
  it("a channel call's dropped web Room is a loss, not a native call", () => {
    vi.useFakeTimers()
    try {
      const room = { ...webRoom(), state: "disconnected" }
      registerRoom(room, "meeting")
      const win = appWindow({ room })
      const pushes = []
      const stop = watch(win, noClientDoc, (e, p) => pushes.push([e, p]), {
        native: () => nativeCallOwnsMedia(win),
      })
      win.dispatchEvent(new CustomEvent("livekit:room-disconnected"))
      vi.advanceTimersByTime(5000)
      expect(pushes).toContainEqual(["meeting_bar_conn", { state: "lost", reconnect: true }])
      stop()
    } finally {
      vi.useRealTimers()
    }
  })

  it("classify takes the strip's decision over its own plugin check", () => {
    const win = appWindow({ room: { state: "disconnected" } })
    expect(classify(win, noClientDoc, { native: true })).toEqual({ state: "connected" })
    expect(classify(win, noClientDoc, { native: false })).toEqual({ state: "lost", reconnect: true })
  })
})

describe("the strip hook inside the app", () => {
  const flush = async () => {
    for (let i = 0; i < 10; i++) await Promise.resolve()
  }

  function mount(win) {
    const conn = { watch: vi.fn(() => () => {}) }
    const native = { watch: vi.fn(() => () => {}) }
    win.__burrow_meeting_bar_conn = conn
    win.__burrow_meeting_bar_native = native
    globalThis.window = win
    globalThis.document = noClientDoc
    globalThis.CustomEvent = class {
      constructor(type, init = {}) {
        this.type = type
        this.detail = init.detail
      }
    }
    const hook = Object.create(MeetingBar)
    hook.el = { dataset: {}, getAttribute: () => null, querySelector: () => null, querySelectorAll: () => [] }
    hook.pushEventTo = () => {}
    hook.pushEvent = () => {}
    hook.handleEvent = () => {}
    hook.mounted()
    return { hook, conn, native }
  }

  it("a channel call's web Room: no native watcher, and the connection watch is told it is web", async () => {
    const room = webRoom()
    registerRoom(room, "meeting")
    const { hook, conn, native } = mount(appWindow({ room }))
    await flush()

    expect(native.watch).not.toHaveBeenCalled()
    expect(conn.watch).toHaveBeenCalledTimes(1)
    const opts = conn.watch.mock.calls[0][3]
    expect(opts.native()).toBe(false)
    hook.destroyed()
    delete globalThis.window
    delete globalThis.document
  })

  it("a native call: the native watcher runs and the connection watch is told it is native", async () => {
    const { hook, conn, native } = mount(appWindow())
    await flush()

    expect(native.watch).toHaveBeenCalledTimes(1)
    expect(conn.watch.mock.calls[0][3].native()).toBe(true)
    hook.destroyed()
    delete globalThis.window
    delete globalThis.document
  })
})
