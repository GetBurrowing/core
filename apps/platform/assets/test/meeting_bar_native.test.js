import { describe, it, expect, vi } from "vitest"
import { leave, toggleMic, watch } from "../js/lib/meeting_bar_native.js"
import * as island from "../js/meeting_bar_native_island.js"

// Task 01a2ba9f stage 2: the in-call strip drives the iOS app's NATIVE call
// on a page with no call client mounted.

function nativeWin(plugin) {
  return { Capacitor: { isNativePlatform: () => true, Plugins: { BurrowMeetings: plugin } } }
}

function fakePlugin({ mic = true, caps = { mic: true, camera: false, activeSpeakers: true }, setMuted } = {}) {
  const listeners = {}
  const plugin = {
    mic,
    state: vi.fn(async () => ({ mic: plugin.mic, camera: false })),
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
    expect(pushes).toEqual([["meeting_bar_native", { mic: true, camera: false, caps: CAPS }]])

    plugin.emit("mediaChanged", { mic: false, camera: false })
    await flush()
    expect(pushes[1]).toEqual(["meeting_bar_native", { mic: false, camera: false, caps: CAPS }])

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
      ["meeting_bar_native", { pending: true, mic: true, camera: false, caps: CAPS }],
      ["meeting_bar_native", { mic: false, camera: false, caps: CAPS }],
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
    expect(pushes[1]).toEqual(["meeting_bar_native", { mic: true, camera: false, caps: CAPS }])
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
