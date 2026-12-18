import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import MeetingClient from "../../js/hooks/meeting_client.js"
import { RoomEvent, Track } from "livekit-client"
import { createElement, installFakeDocument, serialize } from "../lib/fake_dom.js"

// Task 01a06925 stage 2: `_join` constructs `new Room(...)` from
// livekit-client when it has no room to adopt. Swap ONLY the Room class for
// a recording fake (RoomEvent / Track stay real) so the reconnect tests can
// assert that a fresh connection was made, and with which token.
const livekitFake = vi.hoisted(() => ({ created: [], connectedName: null, connectError: null }))

vi.mock("livekit-client", async (importOriginal) => {
  const actual = await importOriginal()
  class Room {
    constructor(opts) {
      this.opts = opts
      this.name = ""
      this.state = "disconnected"
      this.connectArgs = null
      this.connectCalls = 0
      this.disconnectCalls = 0
      this._handlers = new Map()
      this.remoteParticipants = new Map()
      this.localParticipant = {
        identity: "user:fresh",
        name: "Fresh",
        isLocal: true,
        isCameraEnabled: false,
        isMicrophoneEnabled: false,
        trackPublications: new Map(),
        setCameraCalls: [],
        setMicCalls: [],
        setCameraEnabled(v) {
          this.setCameraCalls.push(v)
          this.isCameraEnabled = v
          return Promise.resolve()
        },
        setMicrophoneEnabled(v) {
          this.setMicCalls.push(v)
          this.isMicrophoneEnabled = v
          return Promise.resolve()
        },
      }
      livekitFake.created.push(this)
    }
    on(event, cb) {
      const list = this._handlers.get(event) || []
      list.push(cb)
      this._handlers.set(event, list)
      return this
    }
    off(event, cb) {
      const list = this._handlers.get(event) || []
      const i = list.indexOf(cb)
      if (i >= 0) list.splice(i, 1)
      return this
    }
    listenerCount(event) {
      return (this._handlers.get(event) || []).length
    }
    connect(url, token) {
      this.connectCalls += 1
      this.connectArgs = [url, token]
      // A test that sets `connectError` gets a rejected connect, as LiveKit
      // gives for an unreachable server (task 01a28136 stage 2).
      if (livekitFake.connectError) return Promise.reject(livekitFake.connectError)
      this.state = "connected"
      // LiveKit reports the granted room's name after connect; the test
      // declares which room the token it hands over was minted for.
      this.name = livekitFake.connectedName
      return Promise.resolve()
    }
    disconnect() {
      this.disconnectCalls += 1
      this.state = "disconnected"
      return Promise.resolve()
    }
  }
  return { ...actual, Room }
})

/**
 * Tests for the `MeetingClient` hook's v2 local self-view reparenting
 * (task 019e42f6 v2 — "Switching Active Tab In Meeting Drops Video").
 *
 * v1 kept the local camera alive across mode switches but left it in a
 * fixed free-floating PiP, which broke the gallery layout (Alex rejected
 * the placement). v2 keeps ONE persistent local <video> with the camera
 * track attached EXACTLY ONCE, and on each stage-mode change MOVES it
 * (appendChild) into the dock for the active mode — never detaching the
 * track during a reparent.
 *
 * The hook runs in the default vitest `node` env (no jsdom), so we build a
 * minimal fake `document` exposing the parking slot + the two per-mode
 * docks, plus `createElement` / `querySelector` / `requestAnimationFrame`.
 * The fake track records `detach` calls — the load-bearing assertion is
 * that detach is NEVER called while merely reparenting.
 */

// ── Fakes ────────────────────────────────────────────────────────────────

function fakeNode(attrs = {}) {
  const node = {
    dataset: { ...attrs },
    style: {},
    className: "",
    children: [],
    parentElement: null,
    appendChild(child) {
      if (child.parentElement) {
        const prev = child.parentElement
        const i = prev.children.indexOf(child)
        if (i >= 0) prev.children.splice(i, 1)
      }
      child.parentElement = this
      this.children.push(child)
      return child
    },
    remove() {
      if (this.parentElement) {
        const i = this.parentElement.children.indexOf(this)
        if (i >= 0) this.parentElement.children.splice(i, 1)
        this.parentElement = null
      }
    },
  }
  return node
}

// A LiveKit-style video track recording attach/detach element args.
function fakeTrack(source = "camera") {
  return {
    kind: "video",
    source,
    attachCalls: [],
    detachCalls: [],
    attach(el) {
      this.attachCalls.push(el === undefined ? null : el)
    },
    detach(el) {
      this.detachCalls.push(el === undefined ? null : el)
      return el ? [el] : []
    },
  }
}

// Build a fake document with a parking slot and (optionally) docks.
function buildDocument({ galleryDock = true, stripDock = true, stageMode = "gallery" } = {}) {
  const parking = fakeNode({ role: "local-self-view" })
  const gallery = galleryDock
    ? fakeNode({ localVideoDock: "", dockMode: "gallery" })
    : null
  const strip = stripDock
    ? fakeNode({ localVideoDock: "", dockMode: "strip" })
    : null
  const centerStage = fakeNode({ pane: "center-stage", stageMode })

  return {
    _parking: parking,
    _gallery: gallery,
    _strip: strip,
    _centerStage: centerStage,
    createElement(_tag) {
      return fakeNode()
    },
    querySelector(sel) {
      if (sel === '[data-role="local-self-view"]') return parking
      if (sel === '[data-pane="center-stage"]') return centerStage
      if (sel === '[data-local-video-dock][data-dock-mode="gallery"]') return gallery
      if (sel === '[data-local-video-dock][data-dock-mode="strip"]') return strip
      return null
    },
  }
}

function buildHook() {
  const hook = Object.create(MeetingClient)
  hook._localVideoEl = null
  hook._localVideoTrack = null
  // Phoenix always gives a MOUNTED hook a `pushEvent`; the join paths now
  // report remote media state through it (task 01a0740c stage 2), so a
  // fixture without one asserts against a hook shape that cannot exist.
  // Records rather than throwing — the pushes themselves are asserted in
  // `meeting_client_media_states.test.js`.
  hook.pushedEvents = []
  hook.pushEvent = (event, payload) => hook.pushedEvents.push([event, payload])
  return hook
}

describe("MeetingClient — local self-view reparenting (v2)", () => {
  let rafQueue

  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, error() {} }
    rafQueue = []
    globalThis.requestAnimationFrame = (cb) => rafQueue.push(cb)
  })

  afterEach(() => {
    delete globalThis.document
    delete globalThis.requestAnimationFrame
  })

  function flushRaf() {
    const q = rafQueue
    rafQueue = []
    q.forEach((cb) => cb())
  }

  it("attaches the camera track ONCE into a single persistent element and docks it (gallery)", () => {
    globalThis.document = buildDocument({ stageMode: "gallery" })
    const hook = buildHook()
    const track = fakeTrack()

    hook._attachLocalVideo(track)

    // Exactly one element minted + the track attached to it once.
    expect(hook._localVideoEl).not.toBeNull()
    expect(track.attachCalls).toEqual([hook._localVideoEl])
    expect(hook._localVideoEl.style.transform).toBe("scaleX(-1)")
    // Docked into the gallery dock for gallery mode.
    expect(hook._localVideoEl.parentElement).toBe(globalThis.document._gallery)
  })

  it("_dockLocalVideo('strip') moves the element to the strip dock without detaching", () => {
    globalThis.document = buildDocument({ stageMode: "gallery" })
    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)
    expect(hook._localVideoEl.parentElement).toBe(globalThis.document._gallery)

    hook._dockLocalVideo("canvas") // non-gallery → strip dock

    expect(hook._localVideoEl.parentElement).toBe(globalThis.document._strip)
    // The element left the gallery dock.
    expect(globalThis.document._gallery.children).not.toContain(hook._localVideoEl)
    // The track was NEVER detached during the reparent.
    expect(track.detachCalls).toEqual([])
  })

  it("gallery → strip → gallery leaves exactly one element and NEVER detaches the track", () => {
    globalThis.document = buildDocument({ stageMode: "gallery" })
    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)
    const el = hook._localVideoEl

    hook._dockLocalVideo("screen") // strip
    hook._dockLocalVideo("whiteboard") // strip
    hook._dockLocalVideo("gallery") // back to gallery

    // Same single element throughout.
    expect(hook._localVideoEl).toBe(el)
    expect(el.parentElement).toBe(globalThis.document._gallery)
    // Track attached once, detached zero times across all reparents.
    expect(track.attachCalls).toEqual([el])
    expect(track.detachCalls).toEqual([])
    // No duplicate left in the strip dock.
    expect(globalThis.document._strip.children).not.toContain(el)
  })

  it("retries on the next frame when the target dock isn't in the DOM yet", () => {
    // Start with NO gallery dock (LV patch hasn't landed the cell yet).
    globalThis.document = buildDocument({ galleryDock: false, stageMode: "gallery" })
    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)

    // No gallery dock → the element parks rather than orphan-floats.
    expect(hook._localVideoEl.parentElement).toBe(globalThis.document._parking)

    // The dock appears, then the queued retry runs.
    globalThis.document._gallery = fakeNode({ localVideoDock: "", dockMode: "gallery" })
    const realQuery = globalThis.document.querySelector.bind(globalThis.document)
    globalThis.document.querySelector = (sel) =>
      sel === '[data-local-video-dock][data-dock-mode="gallery"]'
        ? globalThis.document._gallery
        : realQuery(sel)

    flushRaf()
    expect(hook._localVideoEl.parentElement).toBe(globalThis.document._gallery)
  })

  it("toggle off (suspend) then on (re-attach) reuses the SAME element and re-docks", () => {
    globalThis.document = buildDocument({ stageMode: "canvas" })
    const hook = buildHook()
    const track1 = fakeTrack()
    hook._attachLocalVideo(track1)
    const el = hook._localVideoEl
    expect(el.parentElement).toBe(globalThis.document._strip)

    // Camera OFF: detach the track from our element, park it, keep element.
    hook._suspendLocalVideo()
    expect(track1.detachCalls).toEqual([el])
    expect(hook._localVideoTrack).toBeNull()
    expect(hook._localVideoEl).toBe(el)
    expect(el.parentElement).toBe(globalThis.document._parking)

    // Camera ON with a brand-new track: same element, re-attached, re-docked.
    const track2 = fakeTrack()
    hook._attachLocalVideo(track2)
    expect(hook._localVideoEl).toBe(el)
    expect(track2.attachCalls).toEqual([el])
    expect(el.parentElement).toBe(globalThis.document._strip)
  })

  it("teardown detaches the track and removes the element", () => {
    globalThis.document = buildDocument({ stageMode: "gallery" })
    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)
    const el = hook._localVideoEl

    hook._teardownLocalVideo()

    expect(track.detachCalls).toEqual([el])
    expect(hook._localVideoEl).toBeNull()
    expect(hook._localVideoTrack).toBeNull()
    expect(el.parentElement).toBeNull()
  })

  // ── updated() re-dock after an LV patch (flash-close-kills-video) ────────
  // On `/meetings` the gallery dock lives inside the server `:for` over
  // participants with no `phx-update="ignore"`, so any LV re-render (closing
  // the "Meeting started" flash, a presence update, a control toggle) lets
  // morphdom replace the dock node and orphan the JS-injected <video>. The
  // `updated()` lifecycle re-docks the persistent element into the
  // (possibly fresh) dock — moving only the element, never re-attaching the
  // live track.
  it("updated() re-docks the orphaned local <video> after an LV patch (gallery)", () => {
    globalThis.document = buildDocument({ stageMode: "gallery" })
    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)
    const el = hook._localVideoEl
    expect(el.parentElement).toBe(globalThis.document._gallery)

    // Simulate an LV patch (morphdom) that replaced the gallery dock node:
    // the JS-injected <video> is orphaned (no parent) and a brand-new dock
    // node is now what querySelector resolves to.
    el.remove()
    expect(el.parentElement).toBeNull()
    const freshGallery = fakeNode({ localVideoDock: "", dockMode: "gallery" })
    globalThis.document._gallery = freshGallery
    const realQuery = globalThis.document.querySelector.bind(globalThis.document)
    globalThis.document.querySelector = (sel) =>
      sel === '[data-local-video-dock][data-dock-mode="gallery"]'
        ? freshGallery
        : realQuery(sel)

    hook.updated()

    // Re-parented into the NEW dock; the live track was never re-attached
    // or detached during the re-dock.
    expect(hook._localVideoEl).toBe(el)
    expect(el.parentElement).toBe(freshGallery)
    expect(track.attachCalls).toEqual([el])
    expect(track.detachCalls).toEqual([])
  })

  it("updated() re-docks into the strip dock when the stage is non-gallery", () => {
    globalThis.document = buildDocument({ stageMode: "canvas" })
    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)
    const el = hook._localVideoEl
    expect(el.parentElement).toBe(globalThis.document._strip)

    el.remove()
    const freshStrip = fakeNode({ localVideoDock: "", dockMode: "strip" })
    globalThis.document._strip = freshStrip
    const realQuery = globalThis.document.querySelector.bind(globalThis.document)
    globalThis.document.querySelector = (sel) =>
      sel === '[data-local-video-dock][data-dock-mode="strip"]'
        ? freshStrip
        : realQuery(sel)

    hook.updated()

    expect(el.parentElement).toBe(freshStrip)
    expect(track.detachCalls).toEqual([])
  })

  it("updated() is a no-op when there is no local video", () => {
    globalThis.document = buildDocument({ stageMode: "gallery" })
    const hook = buildHook()
    expect(hook._localVideoEl).toBeNull()

    // Must not throw and must not mint an element.
    expect(() => hook.updated()).not.toThrow()
    expect(hook._localVideoEl).toBeNull()
  })
})

/**
 * Tests for the reconnect-survival lifecycle (task 019e4b3e stages 1-4 —
 * "Meeting Module Participant List not reflective").
 *
 * Per ORG_MEMORY "render_hook bypasses JS hooks — verify the JS layer
 * separately": Alex's bug lived ENTIRELY in the JS hook lifecycle (a
 * transient LiveView socket drop re-mounting the hook, whose destroyed()
 * disconnected the LiveKit room and killed the media session). An LV
 * render_hook test alone would have missed it, so this asserts the JS
 * behavior directly with a stubbed LiveKit Room.
 *
 * Asserted table:
 *   1. destroyed() does NOT call room.disconnect() when a connected
 *      window.__livekit_room exists (reconnect-survival).
 *   2. mounted() with an existing connected window.__livekit_room adopts it
 *      (no new room.connect), re-binds events, rebuilds tiles.
 *   3. _join adopts instead of disconnect-reconnect when already connected.
 *   4. Reconnected with el.dataset.cameraEnabled='true' and
 *      isCameraEnabled=false calls setCameraEnabled(true) (stage 3).
 *   5. Each transition sets el.dataset.roomState and dispatches
 *      livekit:state (stage 4).
 */

// A LiveKit Track.Source.ScreenShare-aware fake video publication.
function fakePublication(track) {
  return { track, kind: "video" }
}

// Minimal fake LiveKit local participant. Records setCameraEnabled /
// setMicrophoneEnabled calls and flips the *Enabled flags so reconcile is
// observable.
function fakeLocalParticipant({ camera = false, mic = false } = {}) {
  return {
    identity: "user:11111111-1111-1111-1111-111111111111",
    name: "Ada Lovelace",
    isLocal: true,
    isCameraEnabled: camera,
    isMicrophoneEnabled: mic,
    trackPublications: new Map(),
    setCameraCalls: [],
    setMicCalls: [],
    setCameraEnabled(v) {
      this.setCameraCalls.push(v)
      this.isCameraEnabled = v
      return Promise.resolve()
    },
    setMicrophoneEnabled(v) {
      this.setMicCalls.push(v)
      this.isMicrophoneEnabled = v
      return Promise.resolve()
    },
  }
}

// Minimal fake LiveKit Room: .on registers handlers, .off removes a ref,
// .emit fires them, .disconnect/.connect are spies. state defaults to
// "connected".
function fakeRoom({ state = "connected", camera = false, mic = false } = {}) {
  const handlers = new Map()
  return {
    name: "space-room",
    state,
    localParticipant: fakeLocalParticipant({ camera, mic }),
    remoteParticipants: new Map(),
    disconnectCalls: 0,
    connectCalls: 0,
    on(event, cb) {
      const list = handlers.get(event) || []
      list.push(cb)
      handlers.set(event, list)
      return this
    },
    off(event, cb) {
      const list = handlers.get(event) || []
      const i = list.indexOf(cb)
      if (i >= 0) list.splice(i, 1)
      return this
    },
    emit(event, ...args) {
      ;(handlers.get(event) || []).forEach((cb) => cb(...args))
    },
    listenerCount(event) {
      return (handlers.get(event) || []).length
    },
    disconnect() {
      this.disconnectCalls += 1
      return Promise.resolve()
    },
    connect() {
      this.connectCalls += 1
      return Promise.resolve()
    },
  }
}

// Fake `#meeting-client` hook element with a mutable dataset.
function fakeHookEl(dataset = {}) {
  return { dataset: { ...dataset } }
}

// Build a document that also records dispatched CustomEvents so the
// livekit:state assertions can inspect them. _grid()/_screenShareSlot()
// return null (no grids in the reconnect-survival fixture) so the tile
// path no-ops, matching the live DEAD-tile-path note in the hook.
function buildSignalDocument() {
  const events = []
  return {
    _events: events,
    createElement() {
      return fakeNode()
    },
    querySelector() {
      return null
    },
    querySelectorAll() {
      return []
    },
    getElementById() {
      return null
    },
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent(evt) {
      events.push(evt)
      return true
    },
  }
}

// Record console.warn calls for the duration of one _join (task 01a06925
// stage 2: the mismatch and missing-room_name paths must SAY what they did).
function captureWarns() {
  const calls = []
  const prev = globalThis.console.warn
  globalThis.console.warn = (...args) => {
    calls.push(args)
  }
  return {
    calls,
    restore() {
      globalThis.console.warn = prev
    },
  }
}

function buildReconnectHook(el) {
  const hook = Object.create(MeetingClient)
  hook._tiles = new Map()
  hook._localVideoEl = null
  hook._localVideoTrack = null
  // Per-instance listener bookkeeping (task 019ee06b stage 2 v2 — case-3
  // cleanup). `mounted()` would init these too; tests that bypass mounted
  // need them on the seed.
  hook._boundRoom = null
  hook._roomListeners = []
  hook.el = el
  // pushEvent is called by the Disconnected handler; stub it.
  hook.pushEvent = () => {}
  return hook
}

describe("MeetingClient — reconnect survival + signal (stages 1-4)", () => {
  let priorWindow

  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, error() {}, info() {} }
    if (!globalThis.console.info) globalThis.console.info = () => {}
    globalThis.document = buildSignalDocument()
    priorWindow = globalThis.window
    globalThis.window = {
      __livekit_room: null,
      __livekitRoom: null,
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return true
      },
      matchMedia() {
        return { matches: true, addEventListener() {}, removeEventListener() {} }
      },
    }
    // CustomEvent isn't in node's global scope by default.
    globalThis.CustomEvent =
      globalThis.CustomEvent ||
      class CustomEvent {
        constructor(type, init = {}) {
          this.type = type
          this.detail = init.detail
        }
      }
  })

  afterEach(() => {
    delete globalThis.document
    delete globalThis.CustomEvent
    globalThis.window = priorWindow
  })

  // 1. destroyed() must NOT disconnect a surviving connected room.
  it("destroyed() does NOT call room.disconnect() (reconnect-survival)", () => {
    const room = fakeRoom({ state: "connected" })
    globalThis.window.__livekit_room = room
    const hook = buildReconnectHook(fakeHookEl())
    hook._room = room
    hook._viewportQuery = { removeEventListener() {} }
    hook._onPageHide = () => {}

    hook.destroyed()

    expect(room.disconnectCalls).toBe(0)
  })

  // 2. mounted()/_adoptRoom adopts an existing connected room without
  //    reconnecting and re-binds events.
  it("_adoptRoom adopts a connected room without a new connect", () => {
    const room = fakeRoom({ state: "connected" })
    const el = fakeHookEl()
    const hook = buildReconnectHook(el)

    hook._adoptRoom(room)

    expect(hook._room).toBe(room)
    expect(room.connectCalls).toBe(0)
    expect(globalThis.window.__livekit_room).toBe(room)
    // Re-binding wired handlers — emitting a known event must not throw.
    expect(() => room.emit("disconnected")).not.toThrow()
  })

  // 2b. Per-instance listener cleanup (task 019ee06b stage 2 v2 — case-3
  //     reviewer fix). The window-pinned Room outlives a MeetingClient
  //     destroy/re-mount cycle (LV navigation /chat → /meetings → back), so
  //     each remount of this hook MUST detach the listeners the previous
  //     instance installed. Without it, listenerCount('reconnected') grew
  //     1 → 2 → 3 across navigation and duplicate `livekit:state` events
  //     fired per real Reconnected. Replaces the v1 `__watchdogBound`
  //     band-aid which was asymmetric (set but never checked) and produced
  //     both the case-1 and case-3 e2e failures.
  it("destroyed() detaches the RoomEvent listeners installed in _bindRoomEvents", () => {
    const room = fakeRoom({ state: "connected" })
    const el = fakeHookEl()
    const hook = buildReconnectHook(el)
    hook._viewportQuery = { removeEventListener() {} }
    hook._onPageHide = () => {}

    hook._adoptRoom(room)
    expect(room.listenerCount("reconnected")).toBe(1)
    expect(room.listenerCount("reconnecting")).toBe(1)
    expect(room.listenerCount("disconnected")).toBe(1)
    expect(room.listenerCount("participantConnected")).toBe(1)
    expect(hook._boundRoom).toBe(room)

    hook.destroyed()

    // Every listener we installed has been removed from the surviving Room.
    expect(room.listenerCount("reconnected")).toBe(0)
    expect(room.listenerCount("reconnecting")).toBe(0)
    expect(room.listenerCount("disconnected")).toBe(0)
    expect(room.listenerCount("participantConnected")).toBe(0)
    expect(hook._boundRoom).toBeNull()
    expect(hook._roomListeners).toEqual([])
    // The Room itself was NOT disconnected (reconnect-survival contract).
    expect(room.disconnectCalls).toBe(0)
  })

  it("destroyed() + re-mount adopt installs exactly ONE listener set on the surviving Room", () => {
    // Mirrors the case-3 scenario: navigate /chat → /tasks → /chat. The Room
    // survives via window.__livekit_room; each MeetingClient destroy/mount
    // cycle must keep the listener count stable at 1, not accumulate.
    const room = fakeRoom({ state: "connected" })
    const el1 = fakeHookEl()
    const hook1 = buildReconnectHook(el1)
    hook1._viewportQuery = { removeEventListener() {} }
    hook1._onPageHide = () => {}
    hook1._adoptRoom(room)
    expect(room.listenerCount("reconnected")).toBe(1)
    hook1.destroyed()
    expect(room.listenerCount("reconnected")).toBe(0)

    const el2 = fakeHookEl()
    const hook2 = buildReconnectHook(el2)
    hook2._adoptRoom(room)
    expect(room.listenerCount("reconnected")).toBe(1)
    expect(room.listenerCount("reconnecting")).toBe(1)
    expect(room.listenerCount("disconnected")).toBe(1)
  })

  it("_bindRoomEvents on the SAME Room twice does not double-bind (per-instance idempotency)", () => {
    const room = fakeRoom({ state: "connected" })
    const el = fakeHookEl()
    const hook = buildReconnectHook(el)

    hook._adoptRoom(room)
    expect(room.listenerCount("reconnected")).toBe(1)

    // A redundant explicit call (e.g. defensive re-bind path) must NOT add
    // a second handler.
    hook._bindRoomEvents(room)
    expect(room.listenerCount("reconnected")).toBe(1)
    expect(room.listenerCount("participantConnected")).toBe(1)
  })

  // 3. _join adopts instead of disconnect-reconnect when already connected
  //    — provided it is the SAME room (task 01a06925 stage 2, J2). The
  //    pinned Room carries a name and the push carries the room the token
  //    grants; equal names keep 019e4b3e's no-thrash adopt.
  it("_join adopts the existing connected room instead of reconnecting when the names match", async () => {
    const room = fakeRoom({ state: "connected" })
    room.name = "space-B"
    globalThis.window.__livekit_room = room
    const hook = buildReconnectHook(fakeHookEl())
    livekitFake.created.length = 0

    await hook._join({ token: "tok", url: "wss://livekit.test", room_name: "space-B" })

    // No disconnect-then-reconnect thrash; the live room is adopted.
    expect(room.disconnectCalls).toBe(0)
    expect(room.connectCalls).toBe(0)
    expect(livekitFake.created).toHaveLength(0)
    expect(hook._room).toBe(room)
  })

  // 3-J1 (task 01a06925 stage 2). The defect: a tab that joined space-A
  //      (quickmeet, or an earlier meeting) live-navigates to a meeting
  //      backed by space-B. mounted() adopted the still-connected space-A
  //      Room; the server then pushes join-meeting for space-B. The hook
  //      must NOT keep space-A: warn naming both, disconnect the stale
  //      room, drop the pinned refs, and connect the granted room with the
  //      new token. Releasing our listeners first is load-bearing — the
  //      Disconnected handler pushes "meeting_left", which would remove the
  //      human from the meeting they are joining.
  it("_join disconnects a connected room whose name differs from room_name and connects the granted one", async () => {
    const stale = fakeRoom({ state: "connected" })
    stale.name = "space-A"
    globalThis.window.__livekit_room = stale
    globalThis.window.__livekitRoom = stale
    const hook = buildReconnectHook(fakeHookEl())
    const pushed = []
    hook.pushEvent = (event) => pushed.push(event)
    // What mounted() does on the new page: adopt the surviving room.
    hook._adoptRoom(stale)
    expect(stale.listenerCount("disconnected")).toBe(1)

    livekitFake.created.length = 0
    livekitFake.connectedName = "space-B"
    const warns = captureWarns()
    try {
      await hook._join({ token: "tok-B", url: "wss://livekit.test", room_name: "space-B" })
    } finally {
      warns.restore()
    }

    // The stale room was disconnected exactly once, and our listeners were
    // off it before that happened.
    expect(stale.disconnectCalls).toBe(1)
    expect(stale.listenerCount("disconnected")).toBe(0)
    stale.emit("disconnected")
    expect(pushed).not.toContain("meeting_left")

    // A fresh Room was connected with the NEW token and is now the pinned one.
    expect(livekitFake.created).toHaveLength(1)
    const fresh = livekitFake.created[0]
    expect(fresh.connectArgs).toEqual(["wss://livekit.test", "tok-B"])
    expect(hook._room).toBe(fresh)
    expect(globalThis.window.__livekit_room).toBe(fresh)
    expect(globalThis.window.__livekitRoom).toBe(fresh)
    expect(globalThis.window.__livekit_room.name).not.toBe("space-A")
    expect(globalThis.window.__livekit_room.name).toBe("space-B")
    expect(fresh.listenerCount("disconnected")).toBe(1)

    // One warn, naming BOTH rooms — the client noticed, it did not land
    // in the right room by luck.
    const mismatchWarns = warns.calls.filter((args) => {
      const text = JSON.stringify(args)
      return text.includes("space-A") && text.includes("space-B")
    })
    expect(mismatchWarns).toHaveLength(1)
  })

  // 3-J3. A push with no room_name (the server always sends one; this is
  //      an older or foreign payload) degrades to the pre-stage-2 adopt,
  //      and says so once.
  it("_join without room_name adopts the connected room and warns once", async () => {
    const room = fakeRoom({ state: "connected" })
    room.name = "space-A"
    globalThis.window.__livekit_room = room
    const hook = buildReconnectHook(fakeHookEl())
    livekitFake.created.length = 0

    const warns = captureWarns()
    try {
      await hook._join({ token: "tok", url: "wss://livekit.test" })
    } finally {
      warns.restore()
    }

    expect(room.disconnectCalls).toBe(0)
    expect(room.connectCalls).toBe(0)
    expect(livekitFake.created).toHaveLength(0)
    expect(hook._room).toBe(room)
    const missingWarns = warns.calls.filter((args) =>
      String(args[0]).includes("no room_name"),
    )
    expect(missingWarns).toHaveLength(1)
  })

  // 3-J4. A pinned room that is already DISCONNECTED (whatever its name) is
  //      not adopted and not disconnected again: plain fresh connect.
  it("_join with a disconnected pinned room of another name connects fresh without calling disconnect", async () => {
    const dead = fakeRoom({ state: "disconnected" })
    dead.name = "space-A"
    globalThis.window.__livekit_room = dead
    const hook = buildReconnectHook(fakeHookEl())
    livekitFake.created.length = 0
    livekitFake.connectedName = "space-B"

    await hook._join({ token: "tok-B", url: "wss://livekit.test", room_name: "space-B" })

    expect(dead.disconnectCalls).toBe(0)
    expect(livekitFake.created).toHaveLength(1)
    expect(livekitFake.created[0].connectArgs).toEqual(["wss://livekit.test", "tok-B"])
    expect(globalThis.window.__livekit_room).toBe(livekitFake.created[0])
    expect(hook._room).toBe(livekitFake.created[0])
  })

  // 3b. adopt-on-remount (v4 stage 4): when mounted() adopts a surviving
  //     connected room after an LV reconnect, it MUST re-emit
  //     _emitState('connected') (sets dataset.roomState so the rail/
  //     observability recover) AND re-run _reconcileLocalMedia (re-engage
  //     the camera from committed intent). This closes the v3 case-3 gap
  //     where the room survived but dataset.roomState was never re-set.
  it("_adoptRoom re-emits 'connected' and re-engages the camera from intent", () => {
    const room = fakeRoom({ state: "connected", camera: false, mic: false })
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "true" })
    const hook = buildReconnectHook(el)

    hook._adoptRoom(room)

    // dataset.roomState restored to 'connected'.
    expect(el.dataset.roomState).toBe("connected")
    expect(
      globalThis.document._events.some(
        (e) => e.type === "livekit:state" && e.detail.state === "connected",
      ),
    ).toBe(true)
    // Camera re-engaged from committed intent (was dropped during the blip).
    expect(room.localParticipant.setCameraCalls).toEqual([true])
    expect(room.localParticipant.setMicCalls).toEqual([true])
  })

  // 3c. v4 case-3 fix: on a PURE LV repatch the hook re-mounts against the
  //     SAME surviving room object, and morphdom has already WIPED the
  //     JS-owned `data-room-state` from the server-rendered element. Adopting
  //     the same room must still re-stamp `dataset.roomState='connected'`
  //     (the early-return path must not skip the re-emit), or the reviewer's
  //     breadcrumb stays absent across the reconnect.
  it("_adoptRoom re-stamps roomState even when adopting the SAME room (morphdom wiped it)", () => {
    const room = fakeRoom({ state: "connected" })
    const el = fakeHookEl()
    const hook = buildReconnectHook(el)
    hook._room = room

    // Simulate morphdom stripping the JS-owned attribute on the LV patch.
    delete el.dataset.roomState

    hook._adoptRoom(room)

    expect(el.dataset.roomState).toBe("connected")
  })

  // 3d. v4 case-3 fix: the LiveView reconnected() hook callback fires after a
  //     1006 socket reconnect — by which time morphdom has re-patched the
  //     element and stripped `data-room-state`. The callback must re-stamp it
  //     against the surviving room so the attribute is present after the
  //     reconnect SETTLES (the reviewer probed it absent across 28s).
  it("reconnected() re-stamps roomState='connected' after the LV patch wipes it", () => {
    const room = fakeRoom({ state: "connected", camera: false })
    globalThis.window.__livekit_room = room
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "false" })
    const hook = buildReconnectHook(el)
    hook._room = room

    // morphdom stripped the JS-owned attribute on the reconnect patch.
    delete el.dataset.roomState

    hook.reconnected()

    expect(el.dataset.roomState).toBe("connected")
    // And re-reconciles committed camera intent (mirrors the adopt path).
    expect(room.localParticipant.setCameraCalls).toEqual([true])
  })

  // 4. Reconnected with committed camera intent re-engages the camera.
  it("Reconnected re-engages the camera when intent is on but track dropped", () => {
    const room = fakeRoom({ state: "connected", camera: false })
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "false" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room)

    expect(room.localParticipant.setCameraCalls).toEqual([true])
    // Mic intent is off → not re-engaged.
    expect(room.localParticipant.setMicCalls).toEqual([])
  })

  it("Reconnected does NOT re-engage the camera when intent is off", () => {
    const room = fakeRoom({ state: "connected", camera: false })
    const el = fakeHookEl({ cameraEnabled: "false", micEnabled: "false" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room)

    expect(room.localParticipant.setCameraCalls).toEqual([])
  })

  it("Reconnected does NOT re-engage the camera when it is already on", () => {
    const room = fakeRoom({ state: "connected", camera: true })
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "false" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room)

    // Already enabled → no redundant setCameraEnabled(true).
    expect(room.localParticipant.setCameraCalls).toEqual([])
  })

  // 4b. Pin on a DECISION (task 01a08d5a stage 2): the reconciler is
  // enable-only. Intent off + SDK on is left alone — no
  // setMicrophoneEnabled(false) / setCameraEnabled(false). These tests PASS
  // on main today; they are not discriminators for a bug fix. Their job is
  // to make a future bidirectional reconciler fail loudly and re-read the
  // comment above `_reconcileLocalMedia` (Saru's silent-mute-mid-sentence
  // constraint, message 01a08e9e-b23a-7001-8772-f91033d49d65). Verified to
  // fire: with a mute branch added locally both fail with
  // `expected [ false ] to deeply equal []`.
  it("reconciler is enable-only: intent-off + mic-on does NOT mute the mic", () => {
    const room = fakeRoom({ state: "connected", mic: true })
    const el = fakeHookEl({ cameraEnabled: "false", micEnabled: "false" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room)

    expect(room.localParticipant.setMicCalls).toEqual([])
    expect(room.localParticipant.isMicrophoneEnabled).toBe(true)
  })

  it("reconciler is enable-only: intent-off + camera-on does NOT disable the camera", () => {
    const room = fakeRoom({ state: "connected", camera: true })
    const el = fakeHookEl({ cameraEnabled: "false", micEnabled: "false" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room)

    expect(room.localParticipant.setCameraCalls).toEqual([])
    expect(room.localParticipant.isCameraEnabled).toBe(true)
  })

  // 4c. Same pin on the `intent` OVERRIDE path (FE-17 stage 4, c1b076bc:
  // `_join` passes the resolved payload pair instead of the dataset). An
  // explicit `{ mic: false, camera: false }` with both SDK flags on must
  // make no `set*Enabled(false)` call either — the override changes WHERE
  // intent is read from, not the enable-only shape.
  it("reconciler is enable-only on the intent override path too: intent-off + both-on makes no call", () => {
    const room = fakeRoom({ state: "connected", mic: true, camera: true })
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "true" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room, { mic: false, camera: false })

    expect(room.localParticipant.setMicCalls).toEqual([])
    expect(room.localParticipant.setCameraCalls).toEqual([])
    expect(room.localParticipant.isMicrophoneEnabled).toBe(true)
    expect(room.localParticipant.isCameraEnabled).toBe(true)
  })

  // 5. Each transition sets dataset.roomState + dispatches livekit:state.
  it("_emitState sets dataset.roomState and dispatches livekit:state", () => {
    const room = fakeRoom({ state: "connected", camera: true, mic: false })
    const el = fakeHookEl()
    const hook = buildReconnectHook(el)

    hook._emitState("reconnected", room)

    expect(el.dataset.roomState).toBe("reconnected")
    const evt = globalThis.document._events.find((e) => e.type === "livekit:state")
    expect(evt).toBeTruthy()
    expect(evt.detail.state).toBe("reconnected")
    expect(evt.detail.roomName).toBe("space-room")
    expect(evt.detail.localPublishing).toEqual({ camera: true, mic: false })
  })

  it("the Reconnected room event emits state 'reconnected' and reconciles media", () => {
    const room = fakeRoom({ state: "connected", camera: false })
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "false" })
    const hook = buildReconnectHook(el)

    // Wire the handlers, then fire the LiveKit Reconnected event.
    hook._adoptRoom(room)
    globalThis.document._events.length = 0
    room.localParticipant.setCameraCalls.length = 0
    // Simulate the SFU dropping the camera publication during the network
    // interruption so the post-reconnect reconcile has work to do.
    room.localParticipant.isCameraEnabled = false

    room.emit("reconnected")

    expect(el.dataset.roomState).toBe("reconnected")
    expect(
      globalThis.document._events.some(
        (e) => e.type === "livekit:state" && e.detail.state === "reconnected",
      ),
    ).toBe(true)
    expect(room.localParticipant.setCameraCalls).toEqual([true])
  })
})

/**
 * Tests for the /chat quick-meet camera publish + dock convergence
 * (task 019e4b3e v4 stage 2). Two compounding defects on the broken
 * surface:
 *   (a) `_join` only enabled the mic — the camera never published on a
 *       fresh join. Fix: `_join` runs `_reconcileLocalMedia` so the
 *       committed `data-camera-enabled` intent drives setCameraEnabled.
 *   (b) the local <video> had no parking slot / dock in the quick-meet
 *       panel. Fix: partials.ex adds `[data-role="local-self-view"]` +
 *       `[data-local-video-dock][data-dock-mode="gallery"]`, and the hook
 *       resolves them (pane-scoped on /chat, unscoped on MeetingLive).
 */
describe("MeetingClient — quick-meet camera publish + dock (v4 stage 2)", () => {
  let priorWindow

  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, error() {}, info() {} }
    if (!globalThis.console.info) globalThis.console.info = () => {}
    priorWindow = globalThis.window
    globalThis.window = {
      __livekit_room: null,
      __livekitRoom: null,
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return true
      },
      matchMedia() {
        return { matches: true, addEventListener() {}, removeEventListener() {} }
      },
    }
    globalThis.CustomEvent =
      globalThis.CustomEvent ||
      class CustomEvent {
        constructor(type, init = {}) {
          this.type = type
          this.detail = init.detail
        }
      }
  })

  afterEach(() => {
    delete globalThis.document
    delete globalThis.CustomEvent
    globalThis.window = priorWindow
  })

  // 1. _join drives _reconcileLocalMedia so the camera engages from the
  //    committed dataset intent (not just reconnect). This exercises the
  //    /chat-realistic adopt branch: a connected room left on window by a
  //    prior hook instance. _join → _adoptRoom → _reconcileLocalMedia.
  //    (The fresh-connect path is ALSO mockable since 01a06925: `Room` is
  //    swapped by the vi.mock at the top of this file; see the 01a08d5a
  //    block for fresh-connect coverage.)
  it("_join engages the camera from dataset intent via the adopt branch", async () => {
    const room = fakeRoom({ state: "connected", camera: false, mic: false })
    globalThis.document = buildSignalDocument()
    globalThis.window.__livekit_room = room
    const el = fakeHookEl({ cameraEnabled: "true", micEnabled: "true" })
    const hook = buildReconnectHook(el)

    await hook._join({ token: "tok", url: "wss://livekit.test" })

    // No reconnect thrash AND the camera engaged from committed intent.
    expect(room.connectCalls).toBe(0)
    expect(room.localParticipant.setCameraCalls).toEqual([true])
  })

  // 1b. _reconcileLocalMedia does NOT enable the camera when intent is off
  //     (the helper _join routes through honors a camera-off join).
  it("does NOT engage the camera when dataset intent is 'false'", () => {
    const room = fakeRoom({ state: "connected", camera: false })
    globalThis.document = buildSignalDocument()
    const el = fakeHookEl({ cameraEnabled: "false", micEnabled: "true" })
    const hook = buildReconnectHook(el)

    hook._reconcileLocalMedia(room)
    expect(room.localParticipant.setCameraCalls).toEqual([])
  })

  // 2. _attachLocalVideo resolves [data-role="local-self-view"] and parks
  //    the <video> when the quick-meet parking slot exists (pane-scoped).
  it("_attachLocalVideo parks the <video> in the quick-meet desktop parking slot", () => {
    const parkingDesktop = fakeNode({ role: "local-self-view", pane: "desktop" })
    const galleryDesktop = fakeNode({
      localVideoDock: "",
      dockMode: "gallery",
      pane: "desktop",
    })

    globalThis.document = {
      createElement() {
        return fakeNode()
      },
      querySelector(sel) {
        if (sel === '[data-role="local-self-view"][data-pane="desktop"]')
          return parkingDesktop
        if (
          sel === '[data-local-video-dock][data-dock-mode="gallery"][data-pane="desktop"]'
        )
          return galleryDesktop
        return null
      },
    }

    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)

    // The <video> was minted, attached once, and docked into the gallery
    // dock resolved via the pane-scoped quick-meet selectors.
    expect(hook._localVideoEl).not.toBeNull()
    expect(track.attachCalls).toEqual([hook._localVideoEl])
    expect(hook._localVideoEl.parentElement).toBe(galleryDesktop)
  })

  // 3. _dockLocalVideo resolves the quick-meet gallery dock on /chat with
  //    NO MeetingLive stage modes present (pane-scoped fallback).
  it("_dockLocalVideo resolves the quick-meet gallery dock without stage modes", () => {
    const parkingDesktop = fakeNode({ role: "local-self-view", pane: "desktop" })
    const galleryDesktop = fakeNode({
      localVideoDock: "",
      dockMode: "gallery",
      pane: "desktop",
    })

    globalThis.document = {
      createElement() {
        return fakeNode()
      },
      querySelector(sel) {
        if (sel === '[data-role="local-self-view"][data-pane="desktop"]')
          return parkingDesktop
        if (
          sel === '[data-local-video-dock][data-dock-mode="gallery"][data-pane="desktop"]'
        )
          return galleryDesktop
        // No [data-pane="center-stage"] on /chat → _currentStageMode
        // defaults to "gallery".
        return null
      },
    }

    const hook = buildHook()
    const track = fakeTrack()
    hook._attachLocalVideo(track)
    // _currentStageMode() returns "gallery" (no center-stage), so it docks
    // into the quick-meet gallery dock.
    expect(hook._localVideoEl.parentElement).toBe(galleryDesktop)
  })
})


// ── _join honours committed mic intent (task 01a08d5a stage 1) ─────────────
// `_join` used to `await setMicrophoneEnabled(true)` unconditionally on the
// fresh-connect path, so a socket-drop re-join with a committed
// `data-mic-enabled="false"` published a hot mic. Two tasks fixed that line
// the same night: this task's stage 1 made no SDK call when intent was off;
// FE-17 stage 4 (task 01a07410, squash c1b076bc) landed first and enters
// the room with `setMicrophoneEnabled(desired.mic)`, `desired` resolved by
// `_desiredInitialMedia` (join payload, then the dataset, then `true`).
// On rebase this task adopted FE-17's shape, so the assertions below are
// retargeted: intent off → `[false]`, not `[]`. T1 was the discriminator
// against pre-FE-17 main (which yielded `[true]` on this input and is now
// gone); today its job is to pin that the dataset fallback honours a
// committed mute when the payload omits the pair (the restore-on-reconnect
// join carries the pair from the assigns stage 3 seeds, so in production
// the payload path is the one that fires). T2 is the positive control.
// These go through FRESH CONNECT (the adopt branch returns before the
// publish site): `vi.mock("livekit-client")` swaps `Room` for a recording
// fake.
describe("MeetingClient — _join honours committed mic intent (01a08d5a)", () => {
  let priorWindow

  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, error() {}, info() {} }
    if (!globalThis.console.info) globalThis.console.info = () => {}
    globalThis.document = buildSignalDocument()
    priorWindow = globalThis.window
    globalThis.window = {
      __livekit_room: null,
      __livekitRoom: null,
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return true
      },
      matchMedia() {
        return { matches: true, addEventListener() {}, removeEventListener() {} }
      },
    }
    globalThis.CustomEvent =
      globalThis.CustomEvent ||
      class CustomEvent {
        constructor(type, init = {}) {
          this.type = type
          this.detail = init.detail
        }
      }
    livekitFake.created.length = 0
    livekitFake.connectedName = "space-room"
  })

  afterEach(() => {
    livekitFake.connectError = null
    delete globalThis.document
    delete globalThis.CustomEvent
    globalThis.window = priorWindow
  })

  const payload = { token: "tok", url: "wss://livekit.test", room_name: "space-room" }

  // Task 01a28136 stage 2: `join_for_user/3` wrote the user's participant row
  // before the connect, and a rejected `room.connect` emits no Disconnected,
  // so without this push the row stays un-left and the server counts a person
  // in a call they never reached.
  it("pushes meeting_left once when the first connect fails", async () => {
    const hook = buildReconnectHook(fakeHookEl({ cameraEnabled: "false", micEnabled: "false" }))
    hook.pushedEvents = []
    hook.pushEvent = (event, body) => hook.pushedEvents.push([event, body])
    livekitFake.connectError = new Error("could not establish signal connection")
    const priorError = console.error
    console.error = () => {}

    try {
      await hook._join(payload)
    } finally {
      console.error = priorError
    }

    expect(livekitFake.created).toHaveLength(1)
    expect(livekitFake.created[0].connectCalls).toBe(1)
    expect(hook.pushedEvents.filter(([event]) => event === "meeting_left")).toEqual([
      ["meeting_left", {}],
    ])
    expect(hook._room).toBe(null)
    expect(hook._joinCreds).toBe(null)
  })

  it("does not push meeting_left when the first connect succeeds", async () => {
    const hook = buildReconnectHook(fakeHookEl({ cameraEnabled: "false", micEnabled: "false" }))
    hook.pushedEvents = []
    hook.pushEvent = (event, body) => hook.pushedEvents.push([event, body])

    await hook._join(payload)

    expect(livekitFake.created[0].connectCalls).toBe(1)
    expect(hook.pushedEvents.filter(([event]) => event === "meeting_left")).toEqual([])
    expect(hook._room).toBe(livekitFake.created[0])
  })

  // T1. Intent off (dataset "false", payload omits the pair) → fresh _join
  // enters the room muted: exactly one `setMicrophoneEnabled(false)`. Still
  // discriminates against the pre-FE-17 `[true]`; `[]` (this task's
  // original stage 1 shape) is no longer the shipped behaviour.
  it("T1: fresh _join with data-mic-enabled='false' enters the room with the mic off", async () => {
    const hook = buildReconnectHook(fakeHookEl({ cameraEnabled: "false", micEnabled: "false" }))

    await hook._join(payload)

    expect(livekitFake.created).toHaveLength(1)
    const lp = livekitFake.created[0].localParticipant
    expect(lp.setMicCalls).toEqual([false])
    expect(lp.isMicrophoneEnabled).toBe(false)
  })

  // T2 (positive control). Intent on → exactly one publish: the awaited
  // call in _join. The trailing _reconcileLocalMedia sees
  // isMicrophoneEnabled === true and must not publish a second time.
  it("T2: fresh _join with data-mic-enabled='true' calls setMicrophoneEnabled exactly once", async () => {
    const hook = buildReconnectHook(fakeHookEl({ cameraEnabled: "false", micEnabled: "true" }))

    await hook._join(payload)

    expect(livekitFake.created).toHaveLength(1)
    const lp = livekitFake.created[0].localParticipant
    expect(lp.setMicCalls).toEqual([true])
    expect(lp.isMicrophoneEnabled).toBe(true)
  })

  // T3. Camera intent still drives the camera on fresh join (v4 stage 2
  // regression guard) independently of mic intent: camera on, mic off.
  it("T3: fresh _join with camera on / mic off publishes the camera and mutes the mic", async () => {
    const hook = buildReconnectHook(fakeHookEl({ cameraEnabled: "true", micEnabled: "false" }))

    await hook._join(payload)

    expect(livekitFake.created).toHaveLength(1)
    const lp = livekitFake.created[0].localParticipant
    expect(lp.setCameraCalls).toEqual([true])
    expect(lp.setMicCalls).toEqual([false])
    expect(lp.isMicrophoneEnabled).toBe(false)
  })

  // T4. The reconciler reads the same intent: mic intent on + SDK mic off
  // → re-engage. (The camera side is covered by the stage 1-4 block.)
  it("T4: _reconcileLocalMedia re-engages the mic when intent is on but the track dropped", () => {
    const room = fakeRoom({ state: "connected", mic: false })
    const hook = buildReconnectHook(fakeHookEl({ cameraEnabled: "false", micEnabled: "true" }))

    hook._reconcileLocalMedia(room)

    expect(room.localParticipant.setMicCalls).toEqual([true])
    expect(room.localParticipant.setCameraCalls).toEqual([])
  })
})

// ── Quick-meet screen-share routing (/chat surface) ─────────────────────────
// On /chat the page-level MeetingClient hook owns screen-share attach (there
// is no MeetingScreenShare hook — that's the /meetings center-stage path). A
// LOCAL screen-share publish must route through LocalTrackPublished →
// _attachTrack → _attachScreenShareTrack into [data-quickmeet-screen-share-
// slot], NOT the camera dock. The slot carries phx-update="ignore" + a stable
// id in the markup, so once the <video> lands it survives LV patches.
describe("MeetingClient — quick-meet screen-share routing", () => {
  let priorWindow

  function fakeScreenTrack(source = "screen_share") {
    return {
      kind: "video",
      source,
      _el: null,
      attachCalls: 0,
      detachCalls: 0,
      attach() {
        this.attachCalls += 1
        this._el = fakeNode()
        return this._el
      },
      detach() {
        this.detachCalls += 1
        const el = this._el
        this._el = null
        return el ? [el] : []
      },
    }
  }

  function buildScreenShareDoc() {
    const slot = fakeNode({ pane: "desktop" })
    slot.classList = {
      _set: new Set(["hidden"]),
      add(c) {
        this._set.add(c)
      },
      remove(c) {
        this._set.delete(c)
      },
      contains(c) {
        return this._set.has(c)
      },
    }
    slot.querySelectorAll = () => []
    // sharer label sibling lookup via slot.parentElement?.querySelector
    slot.parentElement = {
      querySelector() {
        return null
      },
    }
    return {
      _slot: slot,
      createElement() {
        return fakeNode()
      },
      querySelector(sel) {
        if (sel === "[data-quickmeet-screen-share-slot][data-pane='desktop']")
          return slot
        return null
      },
      querySelectorAll() {
        return [slot]
      },
    }
  }

  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, info() {} }
    priorWindow = globalThis.window
    globalThis.window = {
      matchMedia() {
        return { matches: true, addEventListener() {}, removeEventListener() {} }
      },
    }
  })

  afterEach(() => {
    delete globalThis.document
    globalThis.window = priorWindow
  })

  it("a LOCAL screen-share publish lands in the screen-share slot, not the camera dock", () => {
    globalThis.document = buildScreenShareDoc()
    const hook = buildHook()
    const track = fakeScreenTrack("screen_share")
    const localParticipant = {
      identity: "user:local",
      name: "Ada",
      isLocal: true,
    }

    // Mirror the LocalTrackPublished branch for a screen-share source: it is
    // video AND a screen-share, so it routes to _attachTrack (NOT
    // _attachLocalVideo, which is camera-only).
    hook._attachTrack(track, localParticipant)

    expect(track.attachCalls).toBe(1)
    expect(globalThis.document._slot.children.length).toBe(1)
    expect(globalThis.document._slot.classList.contains("hidden")).toBe(false)
    expect(globalThis.document._slot.dataset.screenShareActive).toBe("true")
    expect(globalThis.document._slot.dataset.screenShareSharer).toBe("user:local")
    // No camera self-view element was minted for the screen-share.
    expect(hook._localVideoEl).toBeNull()
    expect(hook._screenShareTrack).toBe(track)
  })

  it("single-sharer policy: a second screen-share does not replace the first", () => {
    globalThis.document = buildScreenShareDoc()
    const hook = buildHook()
    const first = fakeScreenTrack("screen_share")
    const second = fakeScreenTrack("screen_share")

    hook._attachTrack(first, { identity: "user:a" })
    hook._attachTrack(second, { identity: "user:b" })

    // First wins; the second is ignored until the first ends.
    expect(first.attachCalls).toBe(1)
    expect(second.attachCalls).toBe(0)
    expect(hook._screenShareTrack).toBe(first)
    expect(globalThis.document._slot.children.length).toBe(1)
  })

  it("detaching the active screen-share clears the slot and re-hides it", () => {
    globalThis.document = buildScreenShareDoc()
    const hook = buildHook()
    const track = fakeScreenTrack("screen_share")
    hook._attachTrack(track, { identity: "user:local" })
    expect(globalThis.document._slot.children.length).toBe(1)

    hook._detachScreenShareTrack(track)

    expect(track.detachCalls).toBe(1)
    expect(hook._screenShareTrack).toBeNull()
    expect(globalThis.document._slot.classList.contains("hidden")).toBe(true)
    expect(globalThis.document._slot.dataset.screenShareActive).toBe("false")
  })

  it("restamps the active viewer and fullscreen control after a LiveView patch", () => {
    globalThis.document = buildScreenShareDoc()
    const hook = buildHook()
    const track = fakeScreenTrack("screen_share")
    const participant = { identity: "user:remote", name: "Remote Sharer" }
    hook._attachTrack(track, participant)

    // Morphdom patches the server-owned wrapper/button back to their inactive
    // defaults while phx-update=ignore correctly preserves the video child.
    const slot = globalThis.document._slot
    const button = { hidden: true }
    const label = { textContent: "" }
    slot.classList.add("hidden")
    slot.dataset.screenShareActive = "false"
    slot.parentElement.dataset = {}
    slot.parentElement.querySelector = (selector) => {
      if (selector === "[data-screen-share-fullscreen]") return button
      if (selector === "[data-quickmeet-screen-share-sharer]") return label
      return null
    }
    hook._screenShareController = { button }

    hook._rehomeScreenShare()

    expect(slot.children).toContain(hook._screenShareEl)
    expect(slot.classList.contains("hidden")).toBe(false)
    expect(slot.dataset.screenShareActive).toBe("true")
    // The viewer is phx-update="ignore" and carries no data-* state of its
    // own (task 01a13ca2 stage 5); the slot is the active-state authority.
    expect(slot.parentElement.dataset.screenShareActive).toBeUndefined()
    expect(slot.dataset.screenShareSharer).toBe("user:remote")
    expect(label.textContent).toBe("Remote Sharer")
    expect(button.hidden).toBe(false)
  })
})


/**
 * Camera-off must show the avatar backdrop on the LOCAL tile
 * ("when I mute my video, it just shows a black video track, and it
 * doesn't show the user thumbnail backdrop").
 *
 * Mechanism: in livekit-client v2 `setCameraEnabled(false)` MUTES the
 * publication (LocalParticipant.setTrackEnabled only unpublishes for
 * screen-share) and merely flips `mediaStreamTrack.enabled = false`. The
 * publication stays, so `LocalTrackUnpublished` -- the hook's only
 * `_suspendLocalVideo` trigger -- never fires. The persistent local
 * <video> stays attached and docked over the local gallery cell, and a
 * disabled MediaStreamTrack paints BLACK, hiding the server-rendered
 * `[data-avatar-fallback]` underneath.
 *
 * The fix mirrors `MeetingVideoTile._reconcile` (remote tiles) rather than
 * inventing a second policy: trackMuted/trackUnmuted listeners plus a
 * `_localCameraOff` predicate consulted before every re-dock.
 */

// A local camera publication that can be muted/unmuted like LiveKit's.
function fakeCameraPub(track, { muted = false, source = "camera" } = {}) {
  return {
    kind: "video",
    source,
    isMuted: muted,
    track,
  }
}

function buildBoundHook(room, doc) {
  globalThis.document = doc
  const hook = buildHook()
  hook.el = fakeNode()
  hook._tiles = new Map()
  hook._boundRoom = null
  hook._roomListeners = []
  // `_bindRoomEvents` also wires the REMOTE media-state path (task
  // 01a0740c stage 1), which pushes to the LiveView. Phoenix always gives
  // a mounted hook a `pushEvent`; this fixture predates the push, so it
  // records instead of throwing. The pushes are asserted in
  // `meeting_client_media_states.test.js` — here they are noise, and what
  // matters is that they never disturb the LOCAL self-view assertions
  // below.
  hook.pushedMediaStates = []
  hook.pushEvent = (event, payload) => hook.pushedMediaStates.push([event, payload])
  hook._room = room
  hook._bindRoomEvents(room)
  return hook
}

describe("MeetingClient -- local camera mute shows the avatar backdrop", () => {
  beforeEach(() => {
    globalThis.requestAnimationFrame = (cb) => cb()
  })

  afterEach(() => {
    delete globalThis.document
    delete globalThis.requestAnimationFrame
  })

  function setup({ stageMode = "gallery" } = {}) {
    const doc = buildDocument({ stageMode })
    const room = fakeRoom({ camera: true })
    const track = fakeTrack()
    track.mediaStreamTrack = { readyState: "live" }
    const pub = fakeCameraPub(track)
    room.localParticipant.trackPublications.set("camera", pub)
    const hook = buildBoundHook(room, doc)
    hook._attachLocalVideo(track)
    return { doc, room, track, pub, hook, el: hook._localVideoEl }
  }

  it("POSITIVE: camera on -> the video element is docked over the local cell and painting", () => {
    const { doc, track, el } = setup()
    expect(el.parentElement).toBe(doc._gallery)
    expect(el.style.display).toBe("")
    expect(track.detachCalls).toEqual([])
  })

  it("THE BUG: trackMuted parks + detaches the local video so the avatar shows", () => {
    const { doc, room, track, pub, hook, el } = setup()

    pub.isMuted = true
    room.emit("trackMuted", pub, room.localParticipant)

    // No video left in the dock -> the server-rendered avatar fallback in the
    // tile underneath is what the user sees. No black rectangle over it.
    expect(doc._gallery.children).not.toContain(el)
    expect(el.parentElement).toBe(doc._parking)
    expect(el.style.display).toBe("none")
    expect(track.detachCalls).toEqual([el])
    expect(hook._localVideoTrack).toBeNull()
    // Same element kept for the re-engage.
    expect(hook._localVideoEl).toBe(el)
  })

  it("trackUnmuted re-attaches the SAME element and re-docks it", () => {
    const { doc, room, track, pub, hook, el } = setup()

    pub.isMuted = true
    room.emit("trackMuted", pub, room.localParticipant)
    pub.isMuted = false
    room.emit("trackUnmuted", pub, room.localParticipant)

    expect(hook._localVideoEl).toBe(el)
    expect(el.parentElement).toBe(doc._gallery)
    expect(el.style.display).toBe("")
    expect(track.attachCalls).toEqual([el, el])
  })

  it("ROUND-TRIP: off -> on -> off -> on with NO re-render in between", () => {
    const { doc, room, pub, hook, el } = setup()

    for (let i = 0; i < 2; i++) {
      pub.isMuted = true
      room.emit("trackMuted", pub, room.localParticipant)
      expect(el.parentElement).toBe(doc._parking)
      expect(el.style.display).toBe("none")

      pub.isMuted = false
      room.emit("trackUnmuted", pub, room.localParticipant)
      expect(el.parentElement).toBe(doc._gallery)
      expect(el.style.display).toBe("")
    }
    // Exactly one element the whole way through.
    expect(hook._localVideoEl).toBe(el)
  })

  it("updated() does NOT re-dock a muted camera (the black-rectangle re-entry)", () => {
    const { doc, room, pub, hook, el } = setup()
    pub.isMuted = true
    room.emit("trackMuted", pub, room.localParticipant)

    // An unrelated LiveView patch lands.
    hook.updated()

    expect(el.parentElement).toBe(doc._parking)
    expect(doc._gallery.children).not.toContain(el)
  })

  it("updated() still re-docks when the camera is live (no regression)", () => {
    const { doc, hook, el } = setup()
    el.remove()
    hook.updated()
    expect(el.parentElement).toBe(doc._gallery)
  })

  it("ignores a REMOTE mute", () => {
    const { doc, room, el } = setup()
    const remote = { identity: "user:remote", trackPublications: new Map() }
    const remotePub = fakeCameraPub(fakeTrack(), { muted: true })

    room.emit("trackMuted", remotePub, remote)

    expect(el.parentElement).toBe(doc._gallery)
    expect(el.style.display).toBe("")
  })

  it("ignores a screen-share mute and leaves the camera docked", () => {
    const { doc, room, el } = setup()
    const ssPub = fakeCameraPub(fakeTrack("screen_share"), {
      muted: true,
      source: "screen_share",
    })

    room.emit("trackMuted", ssPub, room.localParticipant)

    expect(el.parentElement).toBe(doc._gallery)
    expect(el.style.display).toBe("")
  })

  it("ignores an audio (mic) mute", () => {
    const { doc, room, el } = setup()
    const micPub = { kind: "audio", isMuted: true, track: { kind: "audio" } }

    room.emit("trackMuted", micPub, room.localParticipant)

    expect(el.parentElement).toBe(doc._gallery)
    expect(el.style.display).toBe("")
  })

  it("_adoptRoom does not attach a published-but-MUTED camera", () => {
    const doc = buildDocument({ stageMode: "gallery" })
    doc.dispatchEvent = () => true
    doc.querySelectorAll = () => []
    doc.getElementById = () => null
    globalThis.document = doc
    const priorWindow = globalThis.window
    globalThis.window = {
      __livekit_room: null,
      __livekitRoom: null,
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return true
      },
      matchMedia: () => ({ matches: true, addEventListener() {}, removeEventListener() {} }),
    }
    globalThis.CustomEvent =
      globalThis.CustomEvent ||
      class {
        constructor(type, init) {
          this.type = type
          Object.assign(this, init)
        }
      }
    const room = fakeRoom({ camera: false })
    const track = fakeTrack()
    room.localParticipant.trackPublications.set(
      "camera",
      fakeCameraPub(track, { muted: true }),
    )
    const hook = buildHook()
    hook.el = fakeNode()
    hook._tiles = new Map()
    hook._boundRoom = null
    hook._roomListeners = []

    hook._adoptRoom(room)

    expect(track.attachCalls).toEqual([])
    expect(hook._localVideoEl).toBeNull()

    globalThis.window = priorWindow
  })

  it("_localCameraOff reads 'not off' when the room cannot be asked", () => {
    globalThis.document = buildDocument()
    const hook = buildHook()
    expect(hook._localCameraOff(null)).toBe(false)
    expect(hook._localCameraOff({})).toBe(false)
    expect(hook._localCameraOff({ localParticipant: {} })).toBe(false)
  })

  it("_localCameraOff treats an ended MediaStreamTrack as off", () => {
    globalThis.document = buildDocument()
    const hook = buildHook()
    const room = fakeRoom()
    const track = fakeTrack()
    track.mediaStreamTrack = { readyState: "ended" }
    room.localParticipant.trackPublications.set("camera", fakeCameraPub(track))
    expect(hook._localCameraOff(room)).toBe(true)
  })
})

// ── Live-navigation audio survival (task 019ffe99) ───────────────────────
//
// The bug only manifests ACROSS a LiveView swap: `/meetings` -> `/org_memory`
// sits inside `live_session :authenticated`, so it is a live redirect with no
// page reload. LiveView removes `#meeting-media`, taking every remote <audio>
// child with it, while the LiveKit Room happily survives on
// window.__livekit_room. A test that never navigates cannot catch that —
// which is exactly how it shipped. So this block builds the media, asserts it
// is really there (positive control), THEN removes `#meeting-media` and calls
// destroyed(), and only then asserts survival.
//
// Harness note: `Phoenix.LiveViewTest` cannot observe any of this. These
// <audio> elements are minted client-side by `track.attach()` and never
// appear in server-rendered HTML, so a server-side live_redirect test would
// assert something adjacent and prove nothing. The end-to-end coverage is the
// e2e_behavior cases driven through CDP against a live two-party meeting.

function camelize(name) {
  return name.replace(/-([a-z])/g, (_m, c) => c.toUpperCase())
}

function descendants(node) {
  return node.children.flatMap((c) => [c, ...descendants(c)])
}

// fakeNode + the bits `_mediaContainer()` / the audio branch actually touch:
// id, setAttribute, a `[data-audio-track="..."]` querySelector, and a REAL
// `isConnected` computed by walking to the root (so removing an ancestor
// genuinely disconnects the subtree, the way a LiveView swap does).
function navNode(attrs = {}) {
  const node = fakeNode(attrs)
  node.tagName = "DIV"
  node.id = ""
  node.setAttribute = function (name, value) {
    if (name === "id") this.id = value
    else if (name.startsWith("data-")) this.dataset[camelize(name.slice(5))] = value
    else this[name] = value
  }
  node.querySelector = function (sel) {
    const m = /^\[data-audio-track="(.+)"\]$/.exec(sel)
    if (!m) return null
    return descendants(this).find((n) => n.dataset.audioTrack === m[1]) || null
  }
  Object.defineProperty(node, "isConnected", {
    get() {
      let n = this
      while (n.parentElement) n = n.parentElement
      return n._isBody === true
    },
  })
  return node
}

function buildNavDocument({ meetingMedia = true } = {}) {
  const body = navNode()
  body._isBody = true
  const doc = {
    body,
    createElement(tag) {
      const n = navNode()
      n.tagName = String(tag).toUpperCase()
      return n
    },
    getElementById(id) {
      return descendants(body).find((n) => n.id === id) || null
    },
    querySelector() {
      return null
    },
  }
  if (meetingMedia) doc._media = addMeetingMedia(body)
  return doc
}

// The server-rendered sink (meeting_live.html.heex:142 / partials.ex:1377).
function addMeetingMedia(body) {
  const media = navNode()
  media.id = "meeting-media"
  body.appendChild(media)
  return media
}

function fakeAudioTrack(sid) {
  const mediaStreamTrack = { id: `mst-${sid}`, kind: "audio" }
  return {
    kind: "audio",
    sid,
    mediaStreamTrack,
    attachCalls: [],
    detachCalls: [],
    attach() {
      const el = globalThis.document.createElement("audio")
      // As livekit-client does: the element plays this track's stream.
      el.srcObject = { getTracks: () => [mediaStreamTrack] }
      this.attachCalls.push(el)
      return el
    },
    detach(el) {
      this.detachCalls.push(el === undefined ? null : el)
      return el ? [el] : []
    },
  }
}

function mountNavHook() {
  const hook = Object.create(MeetingClient)
  hook.el = navNode()
  hook.handleEvent = () => {}
  hook.mounted()
  return hook
}

function sinkAudioFor(sid) {
  const sink = globalThis.document.getElementById("meeting-audio-sink")
  if (!sink) return []
  return descendants(sink).filter((n) => n.dataset.audioTrack === sid)
}

describe("MeetingClient — remote audio survives a LiveView navigation", () => {
  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, error() {} }
    globalThis.window = {
      matchMedia: () => ({
        matches: true,
        addEventListener() {},
        removeEventListener() {},
      }),
      addEventListener() {},
      removeEventListener() {},
    }
    globalThis.document = buildNavDocument()
  })

  afterEach(() => {
    delete globalThis.document
    delete globalThis.window
  })

  it("keeps the remote <audio> connected when #meeting-media is swapped away, and does not duplicate it on the way back", () => {
    const hook = mountNavHook()
    const track = fakeAudioTrack("TR_remote_1")
    const remote = { identity: "bob", isLocal: false }

    hook._attachTrack(track, remote)

    // (1) POSITIVE CONTROL — there really is audio in the document before we
    // navigate. An assertion that passes because no audio ever existed would
    // prove nothing.
    expect(track.attachCalls).toHaveLength(1)
    const el = track.attachCalls[0]
    expect(el.isConnected).toBe(true)
    expect(el.parentElement).not.toBeNull()

    // (2) THE SWAP — LiveView going /meetings -> /org_memory (which declares
    // no #meeting-media) removes the node and destroys the hook.
    globalThis.document._media.remove()
    hook.destroyed()

    // (3) SURVIVAL — same element, still connected, parked in the body-level
    // sink, and the track was never detached.
    expect(el.isConnected).toBe(true)
    expect(el.parentElement).toBe(
      globalThis.document.getElementById("meeting-audio-sink"),
    )
    expect(track.detachCalls).toEqual([])

    // (4) NAVIGATE BACK — re-render #meeting-media, re-mount the hook, re-run
    // the attach path for the SAME track. Reparent, never re-attach.
    globalThis.document._media = addMeetingMedia(globalThis.document.body)
    const hook2 = mountNavHook()
    hook2._attachTrack(track, remote)

    expect(track.attachCalls).toHaveLength(1)
    expect(track.detachCalls).toEqual([])
    expect(sinkAudioFor("TR_remote_1")).toEqual([el])
    expect(el.parentElement).toBe(
      globalThis.document.getElementById("meeting-audio-sink"),
    )
  })

  it("still attaches zero audio elements for the LOCAL participant (echo-loop guard)", () => {
    const hook = mountNavHook()
    const local = fakeAudioTrack("TR_local")

    hook._attachTrack(local, { identity: "me", isLocal: true })

    expect(local.attachCalls).toEqual([])
    expect(sinkAudioFor("TR_local")).toEqual([])
  })
})

// ── Transcriber tile skip (task 01a0d4fe stage 3) ────────────────────────
//
// The meeting transcriber worker joins the LiveKit room as a participant.
// MeetingClient must not paint a quick-meet tile for it. The marker list is
// pushed by the server on `#meeting-client[data-transcriber-markers]`; the
// JS carries no copy of it (the source-text guard at the end pins that).
describe("MeetingClient — transcriber gets no quick-meet tile (01a0d4fe)", () => {
  let priorWindow
  const DEFAULT_MARKERS = JSON.stringify(["meeting-transcriber", "transcriber:"])

  function buildGridDocument() {
    const grid = fakeNode()
    return {
      _grid: grid,
      createElement() {
        return fakeNode()
      },
      getElementById(id) {
        return id === "meeting-participants" ? grid : null
      },
      querySelector() {
        return null
      },
      querySelectorAll() {
        return []
      },
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return true
      },
    }
  }

  function remote(identity, name) {
    return { identity, name, isLocal: false, trackPublications: new Map() }
  }

  function setup(markersAttr) {
    const doc = buildGridDocument()
    globalThis.document = doc
    const dataset = markersAttr === undefined ? {} : { transcriberMarkers: markersAttr }
    const hook = buildReconnectHook(fakeHookEl(dataset))
    const room = fakeRoom({ state: "connected" })
    hook._bindRoomEvents(room)
    return { hook, room, grid: doc._grid }
  }

  function tileIds(grid) {
    return grid.children.map((c) => c.dataset.participant)
  }

  beforeEach(() => {
    globalThis.console = globalThis.console || { warn() {}, error() {}, info() {} }
    priorWindow = globalThis.window
    globalThis.window = {
      __livekit_room: null,
      __livekitRoom: null,
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() {
        return true
      },
      matchMedia() {
        return { matches: true, addEventListener() {}, removeEventListener() {} }
      },
    }
  })

  afterEach(() => {
    delete globalThis.document
    globalThis.window = priorWindow
  })

  it("a transcriber ParticipantConnected adds NO child to the grid", () => {
    const { room, grid } = setup(DEFAULT_MARKERS)
    room.emit("participantConnected", remote("transcriber:space-x", "Transcription"))
    expect(grid.children.length).toBe(0)
  })

  it("POSITIVE CONTROL: a camera-less human DOES get a .meeting-tile", () => {
    const { room, grid } = setup(DEFAULT_MARKERS)
    room.emit("participantConnected", remote("user:abc", "Robin"))
    expect(grid.children.length).toBe(1)
    expect(grid.children[0].className).toBe("meeting-tile")
    expect(tileIds(grid)).toEqual(["user:abc"])
  })

  it("matches the display name too (meeting-transcriber)", () => {
    const { room, grid } = setup(DEFAULT_MARKERS)
    room.emit("participantConnected", remote("worker-7", "Meeting-Transcriber"))
    expect(grid.children.length).toBe(0)
  })

  it("CONFIG DRIVES IT: with custom markers, transcriber:space-x gets a tile and custom-scribe:1 does not", () => {
    const { room, grid } = setup(JSON.stringify(["custom-scribe:"]))
    room.emit("participantConnected", remote("transcriber:space-x", "Transcription"))
    room.emit("participantConnected", remote("custom-scribe:1", "Scribe"))
    expect(tileIds(grid)).toEqual(["transcriber:space-x"])
  })

  it("re-reads the attribute on every call (no caching)", () => {
    const { hook, room, grid } = setup(JSON.stringify(["custom-scribe:"]))
    hook.el.dataset.transcriberMarkers = DEFAULT_MARKERS
    room.emit("participantConnected", remote("transcriber:space-x", "Transcription"))
    expect(grid.children.length).toBe(0)
  })

  it("a malformed attribute still creates tiles and does not throw", () => {
    for (const bad of ["not json", '{"a":1}', "[1,null,{}]", '[""]']) {
      const { hook, room, grid } = setup(bad)
      expect(() => hook._transcriberMarkers()).not.toThrow()
      expect(() =>
        room.emit("participantConnected", remote("transcriber:space-x", "Transcription")),
      ).not.toThrow()
      expect(tileIds(grid)).toEqual(["transcriber:space-x"])
    }
  })

  it("a missing attribute yields [] and tiles everyone", () => {
    const { hook, room, grid } = setup(undefined)
    expect(hook._transcriberMarkers()).toEqual([])
    room.emit("participantConnected", remote("transcriber:space-x", "Transcription"))
    expect(grid.children.length).toBe(1)
  })

  it("_attachTrack for a transcriber participant creates no tile", () => {
    const { hook, grid } = setup(DEFAULT_MARKERS)
    const track = fakeTrack("camera")
    hook._attachTrack(track, remote("transcriber:space-x", "Transcription"))
    expect(grid.children.length).toBe(0)
    expect(track.attachCalls.length).toBe(0)
  })

  it("_attachTrack for a human still creates the tile (control)", () => {
    const { hook, grid } = setup(DEFAULT_MARKERS)
    const track = fakeTrack("camera")
    track.attach = function () {
      this.attachCalls.push(null)
      return fakeNode()
    }
    const tile = fakeNode()
    tile.querySelector = () => null
    tile.insertBefore = (child) => tile.appendChild(child)
    globalThis.document.createElement = () => {
      const n = fakeNode()
      n.querySelector = () => null
      n.insertBefore = (child) => n.appendChild(child)
      return n
    }
    hook._attachTrack(track, remote("user:abc", "Robin"))
    expect(tileIds(grid)).toEqual(["user:abc"])
  })

  it("SOURCE GUARD: meeting_client.js carries no hard-coded transcriber marker", async () => {
    const { readFileSync } = await import("node:fs")
    const { fileURLToPath } = await import("node:url")
    const path = fileURLToPath(new URL("../../js/hooks/meeting_client.js", import.meta.url))
    const src = readFileSync(path, "utf8")
    expect(src).not.toContain("transcriber:")
    expect(src).not.toContain("meeting-transcriber")
  })
})

/**
 * One person, one tile (task 01a13ca2 stage 2).
 *
 * The iOS app keeps call audio on its native connection (`user:<uuid>`) and
 * opens a SECOND, video-only LiveKit connection for the camera as
 * `video:user:<uuid>`. Every web client must show that as ONE person: one
 * tile keyed `user:<uuid>` with the companion's camera inside it, one
 * speaking ring, and no `video:` identity anywhere.
 *
 * These drive `_bindRoomEvents` with real `RoomEvent`s against a fake Room
 * and the fake DOM in test/lib/fake_dom.js, so what is asserted is the
 * bound handler path, not a helper called directly.
 */
describe("MeetingClient — a person's companion connection shares their tile", () => {
  let uninstall

  beforeEach(() => {
    uninstall = installFakeDocument()
  })

  afterEach(() => {
    uninstall()
  })

  function companionRoom() {
    const handlers = new Map()
    return {
      name: "space-room",
      state: "connected",
      localParticipant: { identity: "user:me", isLocal: true, trackPublications: new Map() },
      remoteParticipants: new Map(),
      on(event, cb) {
        const list = handlers.get(event) || []
        list.push(cb)
        handlers.set(event, list)
        return this
      },
      off(event, cb) {
        const list = handlers.get(event) || []
        const i = list.indexOf(cb)
        if (i >= 0) list.splice(i, 1)
        return this
      },
      emit(event, ...args) {
        for (const cb of handlers.get(event) || []) cb(...args)
      },
    }
  }

  function videoTrack(sid, source = Track.Source.Camera) {
    return {
      kind: Track.Kind.Video,
      source,
      sid,
      els: [],
      attach() {
        const el = createElement("video")
        this.els.push(el)
        return el
      },
      detach(el) {
        const out = el ? [el] : this.els.slice()
        this.els = el ? this.els.filter((e) => e !== el) : []
        return out
      },
    }
  }

  function audioTrack(sid) {
    return {
      kind: Track.Kind.Audio,
      sid,
      attach() {
        return createElement("audio")
      },
      detach() {
        return []
      },
    }
  }

  function person(identity, name, pubs = []) {
    return {
      identity,
      name,
      isLocal: false,
      trackPublications: new Map(pubs.map((p, i) => [`${identity}-${i}`, p])),
    }
  }

  function connect(room, p) {
    room.remoteParticipants.set(p.identity, p)
    room.emit(RoomEvent.ParticipantConnected, p)
  }

  function disconnect(room, p) {
    room.remoteParticipants.delete(p.identity)
    room.emit(RoomEvent.ParticipantDisconnected, p)
  }

  function harness(names = {}) {
    const grid = createElement("div")
    const sink = createElement("div")
    const room = companionRoom()
    const hook = Object.create(MeetingClient)
    hook.el = { dataset: { participantNames: JSON.stringify(names) } }
    hook._tiles = new Map()
    hook._audioEls = new Map()
    hook._grid = () => grid
    hook._mediaContainer = () => sink
    hook._reconcileLocalVideo = () => {}
    hook._boundRoom = null
    hook._roomListeners = []
    hook._lastMediaStatesKey = null
    hook.pushed = []
    hook.pushEvent = (event, payload) => {
      hook.pushed.push([event, payload])
      return Promise.resolve()
    }
    hook._bindRoomEvents(room)
    return { hook, grid, room }
  }

  const tiles = (grid) => grid.children.filter((c) => c.className.includes("meeting-tile"))
  const videosIn = (tile) => tile.querySelectorAll("video")
  const ringed = (grid) =>
    tiles(grid)
      .filter((t) => t.classList.contains("meeting-tile-speaking"))
      .map((t) => t.dataset.participant)

  it("audio-only user:A plus camera-only video:user:A gives ONE tile, user:A, with the camera inside", () => {
    const { grid, room } = harness()
    const cam = videoTrack("cam-A")
    const a = person("user:A", "Ada", [{ kind: Track.Kind.Audio, isMuted: false }])
    const companion = person("video:user:A", "Ada", [{ kind: Track.Kind.Video, isMuted: false, track: cam }])

    connect(room, a)
    // DIRECTION CONTROL: the person's own tile exists and has no video yet.
    expect(tiles(grid)).toHaveLength(1)
    expect(videosIn(tiles(grid)[0])).toHaveLength(0)

    connect(room, companion)
    room.emit(RoomEvent.TrackSubscribed, cam, companion.trackPublications.get("video:user:A-0"), companion)

    expect(tiles(grid)).toHaveLength(1)
    const tile = tiles(grid)[0]
    expect(tile.dataset.participant).toBe("user:A")
    expect(videosIn(tile)).toEqual(cam.els)
    expect(videosIn(tile)).toHaveLength(1)
    expect(tile.querySelector(".meeting-tile-video").style.display).toBe("block")
    expect(tile.querySelector("[data-placeholder]").style.display).toBe("none")
    expect(serialize(grid)).not.toContain("video:")
  })

  // Task 01a13ca2 stage 3 (f). In the iOS app the page's Room IS the
  // companion: local `video:user:me`, while the native call's audio
  // connection `user:me` is a REMOTE participant of it. That is the local
  // self, shown by the self-view dock, never a second tile.
  it("(f) the self tile is single while video:user:me (local) and user:me (remote) both exist", () => {
    const { grid, room, hook } = harness()
    room.localParticipant = { identity: "video:user:me", isLocal: true, trackPublications: new Map() }
    hook._room = room
    const me = person("user:me", "Me", [{ kind: Track.Kind.Audio, isMuted: false }])
    const b = person("user:B", "Bea", [{ kind: Track.Kind.Audio, isMuted: false }])

    hook._ensureTile(room.localParticipant)
    connect(room, me)
    // DIRECTION CONTROL: another person in the same room does get a tile.
    connect(room, b)

    expect(tiles(grid).map((t) => t.dataset.participant)).toEqual(["user:B"])
    expect(serialize(grid)).not.toContain("video:")

    // And a speaking ring for `user:me` rings no stray tile.
    room.emit(RoomEvent.ActiveSpeakersChanged, [me])
    expect(ringed(grid)).toEqual([])
  })

  it("(f) control: in a browser Room (local user:me), a remote user:B is the only tile and nothing is skipped", () => {
    const { grid, room, hook } = harness()
    hook._room = room
    connect(room, person("user:B", "Bea", [{ kind: Track.Kind.Audio, isMuted: false }]))
    connect(room, person("video:user:B", "Bea", [{ kind: Track.Kind.Video, isMuted: false }]))
    expect(tiles(grid).map((t) => t.dataset.participant)).toEqual(["user:B"])
  })

  it("the companion connecting BEFORE the person also gives one tile, under the person", () => {
    const { grid, room } = harness({ "user:A": "Ada" })
    const cam = videoTrack("cam-A")
    // No LiveKit name on the companion: the label must still be the
    // person's, through the server map keyed by the PERSON identity.
    const companion = person("video:user:A", "", [{ kind: Track.Kind.Video, isMuted: false, track: cam }])
    const a = person("user:A", "Ada", [{ kind: Track.Kind.Audio, isMuted: false }])

    connect(room, companion)
    room.emit(RoomEvent.TrackSubscribed, cam, companion.trackPublications.get("video:user:A-0"), companion)
    connect(room, a)

    expect(tiles(grid)).toHaveLength(1)
    const tile = tiles(grid)[0]
    expect(tile.dataset.participant).toBe("user:A")
    expect(videosIn(tile)).toEqual(cam.els)
    expect(tile.querySelector(".meeting-tile-name").textContent).toBe("Ada")
    expect(serialize(grid)).not.toContain("video:")
  })

  it("a companion disconnect keeps the tile and drops only its video; the person leaving then removes it", () => {
    const { grid, room } = harness()
    const cam = videoTrack("cam-A")
    const a = person("user:A", "Ada", [{ kind: Track.Kind.Audio, isMuted: false }])
    const companion = person("video:user:A", "Ada", [{ kind: Track.Kind.Video, isMuted: false, track: cam }])
    connect(room, a)
    connect(room, companion)
    room.emit(RoomEvent.TrackSubscribed, cam, companion.trackPublications.get("video:user:A-0"), companion)
    expect(videosIn(tiles(grid)[0])).toHaveLength(1)

    disconnect(room, companion)

    expect(tiles(grid)).toHaveLength(1)
    const tile = tiles(grid)[0]
    expect(tile.dataset.participant).toBe("user:A")
    expect(videosIn(tile)).toHaveLength(0)
    expect(tile.querySelector(".meeting-tile-video").style.display).toBe("none")
    expect(tile.querySelector("[data-placeholder]").style.display).toBe("")

    disconnect(room, a)
    expect(tiles(grid)).toHaveLength(0)
  })

  it("the person leaving first keeps the tile (with the companion's camera) until the companion goes", () => {
    const { grid, room } = harness()
    const cam = videoTrack("cam-A")
    const a = person("user:A", "Ada", [{ kind: Track.Kind.Audio, isMuted: false }])
    const companion = person("video:user:A", "Ada", [{ kind: Track.Kind.Video, isMuted: false, track: cam }])
    connect(room, a)
    connect(room, companion)
    room.emit(RoomEvent.TrackSubscribed, cam, companion.trackPublications.get("video:user:A-0"), companion)

    disconnect(room, a)
    expect(tiles(grid)).toHaveLength(1)
    expect(videosIn(tiles(grid)[0])).toHaveLength(1)

    disconnect(room, companion)
    expect(tiles(grid)).toHaveLength(0)
  })

  it("speakers user:A + video:user:A ring exactly ONE tile; a companion-only speaker rings the person", () => {
    const { grid, room } = harness()
    connect(room, person("user:A", "Ada"))
    connect(room, person("video:user:A", "Ada"))
    connect(room, person("user:B", "Bea"))

    room.emit(RoomEvent.ActiveSpeakersChanged, [{ identity: "user:A" }, { identity: "video:user:A" }])
    expect(ringed(grid)).toEqual(["user:A"])

    // The person tile must answer to its companion identity too: with the
    // fold removed, this set has no `user:A` and the ring goes dark.
    room.emit(RoomEvent.ActiveSpeakersChanged, [{ identity: "video:user:A" }])
    expect(ringed(grid)).toEqual(["user:A"])

    room.emit(RoomEvent.ActiveSpeakersChanged, [{ identity: "user:B" }])
    expect(ringed(grid)).toEqual(["user:B"])
  })

  it("a screen share from a companion is attributed to the person, never video:", () => {
    const { hook } = harness()
    const slot = createElement("div")
    const viewer = createElement("div")
    const label = createElement("span")
    label.dataset.quickmeetScreenShareSharer = ""
    viewer.appendChild(slot)
    viewer.appendChild(label)
    hook._screenShareSlot = () => slot
    hook._mountScreenShareController = () => {}

    hook._attachTrack(
      videoTrack("share-A", Track.Source.ScreenShare),
      { identity: "video:user:A", name: "", isLocal: false },
      null,
    )

    expect(slot.dataset.screenShareSharer).toBe("user:A")
    expect(label.textContent).toBe("user:A")
    expect(serialize(viewer)).not.toContain("video:")
  })

  // Task 01a13ca2 stage 5: the quick-meet label names the sharer. A share
  // by a nameless companion reads as the name its person joined with.
  function shareHarness() {
    const h = harness()
    const slot = createElement("div")
    const viewer = createElement("div")
    const label = createElement("span")
    label.dataset.quickmeetScreenShareSharer = ""
    viewer.appendChild(slot)
    viewer.appendChild(label)
    h.hook._room = h.room
    h.hook._screenShareSlot = () => slot
    h.hook._mountScreenShareController = () => {}
    return { ...h, slot, viewer, label }
  }

  it("a share by a nameless video:user:A is labelled with A's person name on the attach path", () => {
    const { hook, room, slot, viewer, label } = shareHarness()
    connect(room, person("user:A", "Ada", [{ kind: Track.Kind.Audio, isMuted: false }]))
    const companion = person("video:user:A", "", [])
    connect(room, companion)

    hook._attachTrack(videoTrack("share-A", Track.Source.ScreenShare), companion, null)

    expect(label.textContent).toBe("Ada")
    expect(slot.dataset.screenShareSharer).toBe("user:A")
    expect(serialize(viewer)).not.toContain("video:")
  })

  it("a named sharer is labelled by name, and the label empties when the share ends", () => {
    const { hook, room, label, slot } = shareHarness()
    const wes = person("user:W", "Wes", [])
    connect(room, wes)
    const share = videoTrack("share-W", Track.Source.ScreenShare)

    hook._attachTrack(share, wes, null)
    expect(label.textContent).toBe("Wes")
    expect(slot.dataset.screenShareActive).toBe("true")

    globalThis.document = { querySelectorAll: () => [slot] }
    hook._detachScreenShareTrack(share)
    delete globalThis.document
    expect(label.textContent).toBe("")
    expect(slot.dataset.screenShareActive).toBe("false")
  })

  // ── Regression: no companion present ────────────────────────────────
  //
  // With no `video:` identity in the room every output must be BYTE-
  // IDENTICAL to the code before this stage. GOLDEN below was produced by
  // running this exact scenario against the pre-stage meeting_client.js
  // (commit 753e871ce, before task 01a13ca2 stage 2), not written by hand.
  function noCompanionScenario() {
    const { hook, grid, room } = harness({ "agent:x": "Saru" })
    const camA = videoTrack("cam-A")
    const camB = videoTrack("cam-B")
    const a = person("user:A", "Ada", [
      { kind: Track.Kind.Audio, isMuted: false },
      { kind: Track.Kind.Video, isMuted: false, track: camA },
    ])
    const b = person("user:B", "Bea", [
      { kind: Track.Kind.Audio, isMuted: true },
      { kind: Track.Kind.Video, isMuted: true, track: camB },
    ])
    const agent = person("agent:x", "", [{ kind: Track.Kind.Audio, isMuted: false }])
    const out = []

    connect(room, a)
    connect(room, b)
    connect(room, agent)
    room.emit(RoomEvent.TrackSubscribed, camA, a.trackPublications.get("user:A-1"), a)
    room.emit(RoomEvent.TrackSubscribed, camB, b.trackPublications.get("user:B-1"), b)
    room.emit(RoomEvent.TrackSubscribed, audioTrack("mic-A"), a.trackPublications.get("user:A-0"), a)
    room.emit(RoomEvent.ActiveSpeakersChanged, [{ identity: "user:A" }, { identity: "agent:x" }])
    out.push(serialize(grid))
    room.emit(RoomEvent.TrackUnsubscribed, camB, b.trackPublications.get("user:B-1"), b)
    room.emit(RoomEvent.TrackMuted, { kind: Track.Kind.Audio, isMuted: true }, a)
    room.emit(RoomEvent.ActiveSpeakersChanged, [{ identity: "user:B" }])
    disconnect(room, agent)
    out.push(serialize(grid))
    out.push(JSON.stringify(hook.pushed))
    return out.join("\n")
  }

  const GOLDEN = [
    "<DIV data=\"\" class=\"\" style=\"\" text=\"\"><DIV data=\"participant=user:A\" class=\"meeting-tile meeting-tile-speaking\" style=\"\" text=\"\"><DIV data=\"\" class=\"meeting-tile-video\" style=\"display:block\" text=\"\"><VIDEO data=\"\" class=\"\" style=\"\" text=\"\"></></><DIV data=\"placeholder=\" class=\"meeting-tile-avatar\" style=\"display:none\" text=\"\"><DIV data=\"\" class=\"meeting-tile-avatar-circle\" style=\"\" text=\"A\"></></><DIV data=\"\" class=\"meeting-tile-name\" style=\"\" text=\"Ada\"></></><DIV data=\"participant=user:B\" class=\"meeting-tile\" style=\"\" text=\"\"><DIV data=\"\" class=\"meeting-tile-video\" style=\"display:block\" text=\"\"><VIDEO data=\"\" class=\"\" style=\"\" text=\"\"></></><DIV data=\"placeholder=\" class=\"meeting-tile-avatar\" style=\"display:none\" text=\"\"><DIV data=\"\" class=\"meeting-tile-avatar-circle\" style=\"\" text=\"B\"></></><DIV data=\"\" class=\"meeting-tile-name\" style=\"\" text=\"Bea\"></></><DIV data=\"participant=agent:x\" class=\"meeting-tile meeting-tile-speaking\" style=\"\" text=\"\"><DIV data=\"placeholder=\" class=\"meeting-tile-avatar\" style=\"\" text=\"\"><DIV data=\"\" class=\"meeting-tile-avatar-circle\" style=\"\" text=\"S\"></></><DIV data=\"\" class=\"meeting-tile-name\" style=\"\" text=\"Saru\"></></></>",
    "<DIV data=\"\" class=\"\" style=\"\" text=\"\"><DIV data=\"participant=user:A\" class=\"meeting-tile\" style=\"\" text=\"\"><DIV data=\"\" class=\"meeting-tile-video\" style=\"display:block\" text=\"\"><VIDEO data=\"\" class=\"\" style=\"\" text=\"\"></></><DIV data=\"placeholder=\" class=\"meeting-tile-avatar\" style=\"display:none\" text=\"\"><DIV data=\"\" class=\"meeting-tile-avatar-circle\" style=\"\" text=\"A\"></></><DIV data=\"\" class=\"meeting-tile-name\" style=\"\" text=\"Ada\"></></><DIV data=\"participant=user:B\" class=\"meeting-tile meeting-tile-speaking\" style=\"\" text=\"\"><DIV data=\"\" class=\"meeting-tile-video\" style=\"display:none\" text=\"\"></><DIV data=\"placeholder=\" class=\"meeting-tile-avatar\" style=\"display:\" text=\"\"><DIV data=\"\" class=\"meeting-tile-avatar-circle\" style=\"\" text=\"B\"></></><DIV data=\"\" class=\"meeting-tile-name\" style=\"\" text=\"Bea\"></></></>",
    "[[\"media_states\",{\"muted\":[],\"camera_off\":[]}],[\"media_states\",{\"muted\":[\"user:B\"],\"camera_off\":[\"user:B\"]}],[\"media_states\",{\"muted\":[\"user:B\"],\"camera_off\":[\"agent:x\",\"user:B\"]}]]",
  ].join("\n")

  it("REGRESSION: with no companion, tiles, rings and media_states are byte-identical to before", () => {
    expect(noCompanionScenario()).toBe(GOLDEN)
  })
})
