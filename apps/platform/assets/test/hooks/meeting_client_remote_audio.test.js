import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import { DisconnectReason, RoomEvent } from "livekit-client"
import MeetingClient, { REJOIN_DELAY_MS } from "../../js/hooks/meeting_client.js"

/**
 * A person who joins a call must hear the people already in it, without a
 * page refresh. Two attach paths in the hook could leave the joiner silent:
 *
 *   (1) late subscribe: a remote publication whose `track` is still unset
 *       when the post-connect (or post-adopt) sweep runs, and whose
 *       `TrackSubscribed` arrives afterwards;
 *   (2) stale sink element: an `<audio>` left in `#meeting-audio-sink` by an
 *       earlier attach under the same track sid, still holding an OLD
 *       MediaStreamTrack, that the audio branch of `_attachTrack` re-adopts
 *       instead of attaching the current track.
 *
 * Harness: the default vitest `node` env, a small fake document with a real
 * `isConnected` and the `[data-audio-track="..."]` lookup the audio branch
 * uses (mirrors the "remote audio survives a LiveView navigation" block of
 * meeting_client.test.js), and a recording livekit-client Room (mirrors
 * meeting_client_reconnect.test.js). Only `Room` is faked; RoomEvent and
 * Track stay real.
 */

const fake = vi.hoisted(() => ({ created: [], onConnect: null }))

vi.mock("livekit-client", async (importOriginal) => {
  const actual = await importOriginal()
  class Room {
    constructor() {
      this.name = "space-a"
      this.state = "disconnected"
      this._handlers = new Map()
      this.remoteParticipants = new Map()
      this.localParticipant = {
        identity: "user:joiner",
        isLocal: true,
        isCameraEnabled: false,
        isMicrophoneEnabled: false,
        trackPublications: new Map(),
        setCameraEnabled: () => Promise.resolve(),
        setMicrophoneEnabled: () => Promise.resolve(),
      }
      fake.created.push(this)
    }
    on(e, cb) {
      const l = this._handlers.get(e) || []
      l.push(cb)
      this._handlers.set(e, l)
      return this
    }
    off(e, cb) {
      const l = this._handlers.get(e) || []
      const i = l.indexOf(cb)
      if (i >= 0) l.splice(i, 1)
      return this
    }
    emit(e, ...args) {
      for (const cb of [...(this._handlers.get(e) || [])]) cb(...args)
    }
    connect() {
      this.state = "connected"
      // The join response: people already in the call are present before
      // `connect` resolves.
      if (fake.onConnect) fake.onConnect(this)
      return Promise.resolve()
    }
    disconnect() {
      this.state = "disconnected"
      return Promise.resolve()
    }
  }
  return { ...actual, Room }
})

// ── Fake DOM ──────────────────────────────────────────────────────────────

function descendants(node) {
  return node.children.flatMap((c) => [c, ...descendants(c)])
}

function node(tag = "div") {
  const n = {
    tagName: String(tag).toUpperCase(),
    id: "",
    dataset: {},
    style: {},
    children: [],
    parentElement: null,
    classList: { add() {}, remove() {}, contains: () => false },
    appendChild(child) {
      if (child.parentElement) child.remove()
      child.parentElement = this
      this.children.push(child)
      return child
    },
    remove() {
      if (!this.parentElement) return
      const siblings = this.parentElement.children
      const i = siblings.indexOf(this)
      if (i >= 0) siblings.splice(i, 1)
      this.parentElement = null
    },
    setAttribute(name, value) {
      if (name === "id") this.id = value
      else if (name === "data-audio-track") this.dataset.audioTrack = value
      else this[name] = value
    },
    querySelector(sel) {
      const m = /^\[data-audio-track="(.+)"\]$/.exec(sel)
      if (!m) return null
      return descendants(this).find((d) => d.dataset.audioTrack === m[1]) || null
    },
    querySelectorAll: () => [],
  }
  Object.defineProperty(n, "isConnected", {
    get() {
      let p = this
      while (p.parentElement) p = p.parentElement
      return p._isBody === true
    },
  })
  return n
}

function buildDocument() {
  const body = node("body")
  body._isBody = true
  return {
    body,
    createElement: (tag) => node(tag),
    getElementById: (id) => descendants(body).find((n) => n.id === id) || null,
    querySelector: () => null,
    querySelectorAll: () => [],
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent: () => true,
  }
}

// ── Fake media ────────────────────────────────────────────────────────────

let mstSeq = 0
function fakeMediaStreamTrack() {
  mstSeq += 1
  return { id: `mst-${mstSeq}`, kind: "audio", readyState: "live" }
}

// A remote audio track as livekit-client hands it over: `attach()` mints an
// <audio> whose srcObject carries this track's MediaStreamTrack.
function remoteAudioTrack(sid, mediaStreamTrack = fakeMediaStreamTrack()) {
  return {
    kind: "audio",
    source: "microphone",
    sid,
    mediaStreamTrack,
    attachCalls: 0,
    attached: [],
    attach() {
      this.attachCalls += 1
      const el = globalThis.document.createElement("audio")
      const mst = this.mediaStreamTrack
      el.srcObject = { getTracks: () => [mst], getAudioTracks: () => [mst] }
      el.paused = false
      this.attached.push(el)
      return el
    },
    // As livekit-client: detach() returns the elements it was attached to
    // and clears their stream.
    detach() {
      const els = this.attached.splice(0)
      for (const el of els) {
        el.srcObject = null
        el.paused = true
      }
      return els
    },
  }
}

function remoteParticipant(identity, pubs) {
  return {
    identity,
    isLocal: false,
    trackPublications: new Map(pubs.map((p) => [p.trackSid, p])),
  }
}

function sinkAudio(sid) {
  const sink = globalThis.document.getElementById("meeting-audio-sink")
  if (!sink) return []
  return descendants(sink).filter((n) => n.dataset.audioTrack === sid)
}

function playingTrackId(el) {
  return el.srcObject?.getTracks?.()[0]?.id
}

function buildHook() {
  const hook = Object.create(MeetingClient)
  hook._tiles = new Map()
  hook._audioEls = new Map()
  hook._localVideoEl = null
  hook._localVideoTrack = null
  hook._boundRoom = null
  hook._roomListeners = []
  hook._rejoinTimers = []
  hook._rejoinGen = 0
  hook._leaving = false
  hook.el = { dataset: {}, querySelector: () => null, querySelectorAll: () => [] }
  hook._connBanner = { dataset: { state: "idle" } }
  hook.handleEvent = () => {}
  // Answers the rejoin path's token request the way the server does.
  hook.pushEvent = (name, _payload, cb) => {
    if (name === "meeting_rejoin_token" && cb) cb({ token: "fresh", url: "wss://lk.test" })
    return Promise.resolve()
  }
  return hook
}

const PAYLOAD = { token: "tok", url: "wss://lk.test", room_name: "space-a" }

describe("MeetingClient — a joiner hears the people already in the call", () => {
  let prior
  beforeEach(() => {
    fake.created.length = 0
    fake.onConnect = null
    prior = { window: globalThis.window, document: globalThis.document, nav: globalThis.navigator }
    globalThis.window = {
      __livekit_room: null,
      __livekitRoom: null,
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent: () => true,
      matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    }
    globalThis.document = buildDocument()
    Object.defineProperty(globalThis, "navigator", { value: { onLine: true }, configurable: true })
    globalThis.requestAnimationFrame = (cb) => cb()
    globalThis.CustomEvent = class {
      constructor(type, init) {
        this.type = type
        this.detail = init && init.detail
      }
    }
  })

  afterEach(() => {
    vi.useRealTimers()
    globalThis.window = prior.window
    globalThis.document = prior.document
    Object.defineProperty(globalThis, "navigator", { value: prior.nav, configurable: true })
  })

  // ── (1) late subscribe ──────────────────────────────────────────────────

  it("(1a) fresh join: a subscription that lands after the post-connect sweep still attaches exactly one <audio>", async () => {
    const pub = { trackSid: "TR_a_mic", kind: "audio", source: "microphone", track: undefined }
    const alice = remoteParticipant("user:alice", [pub])
    fake.onConnect = (room) => room.remoteParticipants.set(alice.identity, alice)

    const hook = buildHook()
    await hook._join(PAYLOAD)
    const room = fake.created[0]

    // The sweep ran and found nothing to attach: the publication had no track.
    expect(sinkAudio("TR_a_mic")).toEqual([])

    const track = remoteAudioTrack("TR_a_mic")
    pub.track = track
    room.emit(RoomEvent.TrackSubscribed, track, pub, alice)

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(playingTrackId(els[0])).toBe(track.mediaStreamTrack.id)
    expect(els[0].isConnected).toBe(true)
  })

  it("(1b) adopt: after destroyed() released the listeners, a re-mounted hook still attaches a late subscription", async () => {
    const pub = { trackSid: "TR_a_mic", kind: "audio", source: "microphone", track: undefined }
    const alice = remoteParticipant("user:alice", [pub])
    fake.onConnect = (room) => room.remoteParticipants.set(alice.identity, alice)

    const first = buildHook()
    await first._join(PAYLOAD)
    const room = fake.created[0]
    first.destroyed()
    expect(room._handlers.get(RoomEvent.TrackSubscribed) || []).toHaveLength(0)

    const next = buildHook()
    next._adoptRoom(room)
    expect(sinkAudio("TR_a_mic")).toEqual([])

    const track = remoteAudioTrack("TR_a_mic")
    pub.track = track
    room.emit(RoomEvent.TrackSubscribed, track, pub, alice)

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(playingTrackId(els[0])).toBe(track.mediaStreamTrack.id)
  })

  it("(1c) adopt: a subscription that landed while no hook was bound is picked up by the adopt sweep", async () => {
    const pub = { trackSid: "TR_a_mic", kind: "audio", source: "microphone", track: undefined }
    const alice = remoteParticipant("user:alice", [pub])
    fake.onConnect = (room) => room.remoteParticipants.set(alice.identity, alice)

    const first = buildHook()
    await first._join(PAYLOAD)
    const room = fake.created[0]
    first.destroyed()

    // Subscribed between destroyed() and the next mounted(): nobody listens.
    const track = remoteAudioTrack("TR_a_mic")
    pub.track = track
    room.emit(RoomEvent.TrackSubscribed, track, pub, alice)
    expect(sinkAudio("TR_a_mic")).toEqual([])

    buildHook()._adoptRoom(room)

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(playingTrackId(els[0])).toBe(track.mediaStreamTrack.id)
  })

  // ── (2) stale sink element ──────────────────────────────────────────────

  it("(2) a sink <audio> left under the same sid with an OLD MediaStreamTrack is replaced by one playing the current track", () => {
    const hook = buildHook()
    const alice = { identity: "user:alice", isLocal: false }

    // An earlier attach (an earlier connection to this call) left its element.
    const old = remoteAudioTrack("TR_a_mic")
    hook._attachTrack(old, alice)
    old.mediaStreamTrack.readyState = "ended"
    // The hook that made it went away (destroyed() clears only the Map).
    const next = buildHook()

    const current = remoteAudioTrack("TR_a_mic")
    next._attachTrack(current, alice)

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(playingTrackId(els[0])).toBe(current.mediaStreamTrack.id)
    expect(current.attachCalls).toBe(1)
  })

  it("(2b) the same track re-attached after a remount is still reparented, never re-attached", () => {
    const hook = buildHook()
    const alice = { identity: "user:alice", isLocal: false }
    const track = remoteAudioTrack("TR_a_mic")

    hook._attachTrack(track, alice)
    const el = sinkAudio("TR_a_mic")[0]
    buildHook()._attachTrack(track, alice)

    expect(track.attachCalls).toBe(1)
    expect(sinkAudio("TR_a_mic")).toEqual([el])
  })

  // ── session changes (stage 2) ───────────────────────────────────────────

  async function joinedWithAlice() {
    const pub = { trackSid: "TR_a_mic", kind: "audio", source: "microphone", track: undefined }
    const alice = remoteParticipant("user:alice", [pub])
    fake.onConnect = (room) => room.remoteParticipants.set(alice.identity, alice)
    const hook = buildHook()
    await hook._join(PAYLOAD)
    const room = fake.created[0]
    const track = remoteAudioTrack("TR_a_mic")
    pub.track = track
    room.emit(RoomEvent.TrackSubscribed, track, pub, alice)
    expect(sinkAudio("TR_a_mic")).toHaveLength(1)
    return { hook, room, pub, alice, track }
  }

  it("(3) Reconnected: a full reconnect re-subscribes the same sid with a new MediaStreamTrack; the sink plays the new one", async () => {
    const { room, pub, alice } = await joinedWithAlice()

    room.emit(RoomEvent.Reconnected)
    const again = remoteAudioTrack("TR_a_mic")
    pub.track = again
    room.emit(RoomEvent.TrackSubscribed, again, pub, alice)

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(playingTrackId(els[0])).toBe(again.mediaStreamTrack.id)
  })

  it("(4) rejoin after a drop: the new Room's publisher keeps the sid; no old-room element is re-adopted", async () => {
    vi.useFakeTimers()
    const { hook, room, track: old } = await joinedWithAlice()
    const oldEl = sinkAudio("TR_a_mic")[0]

    // The new Room arrives with alice already subscribed under the same sid.
    const fresh = remoteAudioTrack("TR_a_mic")
    const pub2 = { trackSid: "TR_a_mic", kind: "audio", source: "microphone", track: fresh }
    const alice2 = remoteParticipant("user:alice", [pub2])
    fake.onConnect = (r) => r.remoteParticipants.set(alice2.identity, alice2)

    room.emit(RoomEvent.Disconnected, DisconnectReason.UNKNOWN_REASON)
    await vi.advanceTimersByTimeAsync(REJOIN_DELAY_MS)
    expect(fake.created).toHaveLength(2)
    expect(hook._room).toBe(fake.created[1])

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(els[0]).not.toBe(oldEl)
    expect(playingTrackId(els[0])).toBe(fresh.mediaStreamTrack.id)
    expect(playingTrackId(els[0])).not.toBe(old.mediaStreamTrack.id)
  })

  it("(5) live-nav re-mount: the element whose srcObject matches is re-adopted, never re-attached", async () => {
    const { hook, room, track } = await joinedWithAlice()
    const el = sinkAudio("TR_a_mic")[0]

    hook.destroyed()
    expect(window.__livekit_room).toBe(room)
    const next = buildHook()
    next.mounted()
    expect(next._room).toBe(room)

    expect(track.attachCalls).toBe(1)
    expect(sinkAudio("TR_a_mic")).toEqual([el])
    expect(playingTrackId(el)).toBe(track.mediaStreamTrack.id)
  })

  it("(6) TrackUnsubscribed then TrackSubscribed for the same sid: one element, current track", async () => {
    const { room, pub, alice, track } = await joinedWithAlice()

    room.emit(RoomEvent.TrackUnsubscribed, track, pub, alice)
    expect(sinkAudio("TR_a_mic")).toEqual([])

    const again = remoteAudioTrack("TR_a_mic")
    pub.track = again
    room.emit(RoomEvent.TrackSubscribed, again, pub, alice)

    const els = sinkAudio("TR_a_mic")
    expect(els).toHaveLength(1)
    expect(playingTrackId(els[0])).toBe(again.mediaStreamTrack.id)
  })
})
