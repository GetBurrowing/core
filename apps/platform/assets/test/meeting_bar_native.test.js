import { describe, it, expect, vi } from "vitest"
import { leave, toggleMic, watch } from "../js/lib/meeting_bar_native.js"
import * as island from "../js/meeting_bar_native_island.js"

// Task 01a2ba9f stage 2: the in-call strip drives the iOS app's NATIVE call
// on a page with no call client mounted.

function nativeWin(plugin) {
  return { Capacitor: { isNativePlatform: () => true, Plugins: { BurrowMeetings: plugin } } }
}

// `phase` / `meetingId` as the app's CallState reports them: a live call by
// default; `phase: "idle"` (and mic false) with no call; `phase: null`
// for an older build that sends no phase at all (null here: omitted).
function fakePlugin({
  mic = true,
  caps = { mic: true, camera: false, activeSpeakers: true },
  setMuted,
  phase = "connected",
  meetingId = "meeting-1",
} = {}) {
  const listeners = {}
  const plugin = {
    mic,
    phase,
    meetingId,
    state: vi.fn(async () => {
      const s = { mic: plugin.mic, camera: false }
      if (plugin.phase !== null) s.phase = plugin.phase
      if (plugin.meetingId !== null) s.meetingId = plugin.meetingId
      return s
    }),
    capabilities: vi.fn(async () => caps),
    setMuted:
      setMuted ||
      vi.fn(async ({ muted }) => {
        plugin.mic = !muted
        return { mic: plugin.mic }
      }),
    leave: vi.fn(async () => {}),
    addListener: vi.fn((event, fn) => {
      listeners[event] = fn
      return Promise.resolve({ remove: vi.fn() })
    }),
    emit: (event, data) => listeners[event] && listeners[event](data),
  }
  return plugin
}

const flush = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve()
}
const noClient = { getElementById: () => null }
const withClient = { getElementById: (id) => (id === "meeting-client" ? {} : null) }
const CAPS = { mic: true, camera: false, activeSpeakers: true }

describe("watch", () => {
  it("reports the call's confirmed state at once and on every change", async () => {
    const plugin = fakePlugin({ mic: true })
    const pushes = []
    const stop = watch(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))
    await flush()
    expect(pushes).toEqual([["meeting_bar_native", { live: true, mic: true, camera: false, caps: CAPS }]])

    plugin.emit("mediaChanged", { mic: false, camera: false })
    await flush()
    expect(pushes[1]).toEqual(["meeting_bar_native", { live: true, mic: false, camera: false, caps: CAPS }])

    // A mic the call will not report goes up as null: "status unavailable".
    plugin.emit("mediaChanged", {})
    await flush()
    expect(pushes[2][1].mic).toBe(null)
    stop()
  })

  it("stands back while a call client is mounted (it reports the call itself)", async () => {
    const plugin = fakePlugin()
    const pushes = []
    watch(nativeWin(plugin), withClient, (e, p) => pushes.push([e, p]))
    await flush()
    plugin.emit("mediaChanged", { mic: false })
    await flush()
    expect(pushes).toEqual([])
  })

  it("does nothing after stop, and nothing in a browser", async () => {
    const plugin = fakePlugin()
    const pushes = []
    const stop = watch(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))
    stop()
    plugin.emit("mediaChanged", { mic: false })
    await flush()
    expect(pushes).toEqual([])
    expect(watch({}, noClient, () => pushes.push(1))()).toBe(undefined)
    expect(pushes).toEqual([])
  })
})

describe("toggleMic", () => {
  it("shows pending first, then what the call CONFIRMED", async () => {
    const plugin = fakePlugin({ mic: true })
    const pushes = []
    expect(await toggleMic(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))).toBe("native")
    expect(plugin.setMuted).toHaveBeenCalledWith({ muted: true })
    expect(pushes).toEqual([
      ["meeting_bar_native", { live: true, pending: true, mic: true, camera: false, caps: CAPS }],
      ["meeting_bar_native", { live: true, mic: false, camera: false, caps: CAPS }],
    ])
  })

  it("unmutes a muted call", async () => {
    const plugin = fakePlugin({ mic: false })
    await toggleMic(nativeWin(plugin), noClient, () => {})
    expect(plugin.setMuted).toHaveBeenCalledWith({ muted: false })
  })

  it("a call that never confirms is read back, never reported as the ask", async () => {
    const plugin = fakePlugin({ mic: true, setMuted: vi.fn(() => new Promise(() => {})) })
    const pushes = []
    await toggleMic(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]), 5)
    expect(pushes[0][1].pending).toBe(true)
    // Still on: the read-back, not the requested off.
    expect(pushes[1]).toEqual(["meeting_bar_native", { live: true, mic: true, camera: false, caps: CAPS }])
  })

  it("a build that cannot drive the mic is not asked", async () => {
    const plugin = fakePlugin({ caps: { mic: false, camera: false, activeSpeakers: false } })
    const pushes = []
    expect(await toggleMic(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))).toBe("unsupported")
    expect(plugin.setMuted).not.toHaveBeenCalled()
    expect(pushes.some(([, p]) => p.pending)).toBe(false)
  })
})

describe("leave", () => {
  it("ends the native call through the plugin", async () => {
    const plugin = fakePlugin()
    expect(leave(nativeWin(plugin))).toBe(true)
    await flush()
    expect(plugin.leave).toHaveBeenCalledTimes(1)
  })

  it("is a no-op in a browser", () => {
    expect(leave({})).toBe(false)
  })
})

describe("the island", () => {
  // The global itself is asserted on the built bytes in
  // no_meeting_bar_native_in_app_bundle_test.mjs (this runs without a window).
  it("re-exports the three entry points", () => {
    expect({ leave: island.leave, toggleMic: island.toggleMic, watch: island.watch }).toEqual({ leave, toggleMic, watch })
  })
})

// Moore's review of task 01a2ba9f: the strip shows in the app as soon as the
// person is in a call on ANY device. With no call on the phone the plugin
// answers `phase: "idle"`, `mic: false`, and that went up as a confirmed
// "off", broadcast to every page the person has: the computer's strip read
// "Microphone off" over a live mic. Only a LIVE native call reports.
describe("only a live native call reports", () => {
  const visibleDoc = () => {
    const doc = new EventTarget()
    doc.getElementById = () => null
    doc.visibilityState = "visible"
    return doc
  }

  it("an idle plugin (no call on the phone) pushes nothing, on mount or on any event", async () => {
    const plugin = fakePlugin({ mic: false, phase: "idle", meetingId: null })
    const doc = visibleDoc()
    const pushes = []
    const stop = watch(nativeWin(plugin), doc, (e, p) => pushes.push([e, p]))
    await flush()
    plugin.emit("mediaChanged", { mic: false, camera: false })
    plugin.emit("appStateChanged", { active: true })
    doc.dispatchEvent(new Event("visibilitychange"))
    await flush()
    expect(pushes).toEqual([])
    stop()
  })

  it("an idle plugin's Mute asks nothing and reports nothing", async () => {
    const plugin = fakePlugin({ mic: false, phase: "idle", meetingId: null })
    const pushes = []
    expect(await toggleMic(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))).toBe("none")
    expect(plugin.setMuted).not.toHaveBeenCalled()
    expect(pushes).toEqual([])
  })

  it("a call that ends under a mute reports nothing after the pending", async () => {
    const plugin = fakePlugin({
      mic: true,
      setMuted: vi.fn(async () => {
        plugin.phase = "ended"
        plugin.mic = false
        return { mic: false }
      }),
    })
    const pushes = []
    expect(await toggleMic(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))).toBe("native")
    expect(pushes).toEqual([["meeting_bar_native", { live: true, pending: true, mic: true, camera: false, caps: CAPS }]])
  })

  it("a phase with no meetingId is no call", async () => {
    const plugin = fakePlugin({ mic: false, phase: "connected", meetingId: null })
    const pushes = []
    watch(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))
    await flush()
    expect(pushes).toEqual([])
  })

  it("an older build with no phase is unknown: not present, and never an off", async () => {
    const plugin = fakePlugin({ mic: false, phase: null })
    const pushes = []
    watch(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))
    await flush()
    plugin.emit("mediaChanged", { mic: false, camera: false })
    await flush()
    expect(pushes).toEqual([])
    expect(await toggleMic(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))).toBe("none")
    expect(pushes).toEqual([])
  })

  for (const ended of ["ended", "endedRemotely", "ended_by_host"]) {
    it(`a call that ends (${ended}) broadcasts no off`, async () => {
      const plugin = fakePlugin({ mic: true })
      const pushes = []
      const stop = watch(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))
      await flush()
      expect(pushes).toEqual([["meeting_bar_native", { live: true, mic: true, camera: false, caps: CAPS }]])

      // CallKit ends the call: the plugin's mediaChanged says mic false, then
      // callEnded, and state() reads the ended phase.
      plugin.phase = ended
      plugin.mic = false
      plugin.emit("mediaChanged", { mic: false, camera: false })
      plugin.emit("callEnded", { meetingId: "meeting-1" })
      await flush()
      expect(pushes.length).toBe(1)
      stop()
    })
  }

  it("a call that starts after mount reports, and a return to the foreground checks again", async () => {
    const plugin = fakePlugin({ mic: false, phase: "idle", meetingId: null })
    const doc = visibleDoc()
    const pushes = []
    const stop = watch(nativeWin(plugin), doc, (e, p) => pushes.push([e, p]))
    await flush()
    expect(pushes).toEqual([])

    // The call starts on the phone while the app is in the background.
    plugin.phase = "connected"
    plugin.meetingId = "meeting-1"
    plugin.mic = true
    doc.dispatchEvent(new Event("visibilitychange"))
    await flush()
    expect(pushes).toEqual([["meeting_bar_native", { live: true, mic: true, camera: false, caps: CAPS }]])

    plugin.mic = false
    plugin.emit("appStateChanged", { active: true })
    await flush()
    expect(pushes[1]).toEqual(["meeting_bar_native", { live: true, mic: false, camera: false, caps: CAPS }])

    // A mute from Control Centre on the live call still reports.
    plugin.emit("mediaChanged", { mic: true, camera: false })
    await flush()
    expect(pushes[2]).toEqual(["meeting_bar_native", { live: true, mic: true, camera: false, caps: CAPS }])
    stop()
  })

  it("a slower read from before a change never overwrites the later one", async () => {
    const plugin = fakePlugin({ mic: true })
    let release
    const pushes = []
    watch(nativeWin(plugin), noClient, (e, p) => pushes.push([e, p]))
    await flush()
    // The next read hangs; a later change resolves first.
    plugin.state.mockImplementationOnce(
      () => new Promise((r) => (release = () => r({ phase: "connected", meetingId: "meeting-1", mic: true }))),
    )
    plugin.emit("mediaChanged", { mic: true, camera: false })
    plugin.emit("mediaChanged", { mic: false, camera: false })
    await flush()
    release()
    await flush()
    expect(pushes.at(-1)).toEqual(["meeting_bar_native", { live: true, mic: false, camera: false, caps: CAPS }])
    expect(pushes.length).toBe(2)
  })
})
