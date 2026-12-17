import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"
import { RoomEvent } from "livekit-client"
import MeetingClient from "../../js/hooks/meeting_client.js"
import { ClientState, __resetForTests as resetClientState } from "../../js/client_state.js"
import {
  NAMESPACE,
  DEVICE_FALLBACK_EVENT,
  ACTIVE_DEVICE_EVENT,
  AUDIO_PLAYBACK_EVENT,
  activeRoom,
  getPreference,
  selectDevice,
  __resetForTests,
} from "../../js/lib/media_devices.js"
import { asDeviceInfos } from "../lib/fake_media_devices.js"

/**
 * MeetingClient on the shared media-device layer (task 01a1f4c5 stage 1).
 *
 * The load-bearing case is the MUTED unplug: livekit's own recovery
 * (`handleTrackEnded`) restarts only an unmuted track, and only onto
 * 'default', so a person who was muted when their microphone went away stays
 * bound to a dead device and nobody tells them. MediaDevicesChanged must move
 * them anyway and emit `meeting:device-fallback`.
 *
 * Room stub mirrors meeting_client_lobby_join.test.js, plus the device API
 * (`getActiveDevice`, `switchActiveDevice`) and an emitter so the test can
 * fire RoomEvents the way livekit does.
 */

const livekitFake = vi.hoisted(() => ({ created: [], switchFails: false }))

vi.mock("livekit-client", async (importOriginal) => {
  const actual = await importOriginal()
  class Room {
    constructor(opts) {
      this.opts = opts
      this.name = "space-devices"
      this.state = "disconnected"
      this._handlers = new Map()
      this.remoteParticipants = new Map()
      this.active = new Map([
        ["audioinput", "air-1"],
        ["videoinput", "cam-1"],
      ])
      this.switched = []
      const micPub = { source: "microphone", kind: "audio", isMuted: false, track: { isMuted: false } }
      this.micPub = micPub
      this.localParticipant = {
        identity: "user:me",
        name: "Me",
        isLocal: true,
        isCameraEnabled: false,
        isMicrophoneEnabled: false,
        trackPublications: new Map([["TR_mic", micPub]]),
        audioTrackPublications: new Map([["TR_mic", micPub]]),
        setCameraEnabled(v) {
          this.isCameraEnabled = v
          return Promise.resolve()
        },
        setMicrophoneEnabled(v) {
          this.isMicrophoneEnabled = v
          micPub.isMuted = !v
          micPub.track.isMuted = !v
          return Promise.resolve()
        },
      }
      livekitFake.created.push(this)
    }
    getActiveDevice(kind) {
      return this.active.get(kind)
    }
    switchActiveDevice(kind, deviceId, exact) {
      this.switched.push([kind, deviceId, exact])
      if (livekitFake.switchFails) return Promise.reject(new Error("NotReadableError"))
      this.active.set(kind, deviceId)
      return Promise.resolve(true)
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
    emit(event, ...args) {
      for (const cb of [...(this._handlers.get(event) || [])]) cb(...args)
    }
    connect() {
      this.state = "connected"
      return Promise.resolve()
    }
    disconnect() {
      this.state = "disconnected"
      return Promise.resolve()
    }
  }
  return { ...actual, Room }
})

function fakeNode() {
  return {
    dataset: {},
    style: {},
    className: "",
    children: [],
    classList: { add() {}, remove() {}, contains: () => false },
    appendChild(child) {
      this.children.push(child)
      return child
    },
    remove() {},
    querySelector: () => null,
    querySelectorAll: () => [],
    setAttribute() {},
  }
}

function buildHook() {
  const hook = Object.create(MeetingClient)
  hook._tiles = new Map()
  hook._localVideoEl = null
  hook._localVideoTrack = null
  hook._boundRoom = null
  hook._roomListeners = []
  hook.el = { dataset: { micEnabled: "true", cameraEnabled: "false" } }
  hook.pushed = []
  hook.pushEvent = (event, payload) => hook.pushed.push([event, payload])
  return hook
}

function fakeStorage() {
  const store = new Map()
  return {
    get length() {
      return store.size
    },
    key: (i) => Array.from(store.keys())[i] ?? null,
    getItem: (k) => (store.has(k) ? store.get(k) : null),
    setItem: (k, v) => store.set(k, String(v)),
    removeItem: (k) => store.delete(k),
  }
}

const MICS = [
  { kind: "audioinput", deviceId: "default", label: "Default - MacBook Pro Microphone" },
  { kind: "audioinput", deviceId: "mbp-1", label: "MacBook Pro Microphone" },
  { kind: "audioinput", deviceId: "air-1", label: "AirPods Pro" },
]
const CAMS = [{ kind: "videoinput", deviceId: "cam-1", label: "FaceTime HD Camera" }]
const OUTS = [{ kind: "audiooutput", deviceId: "out-1", label: "AirPods Pro" }]

const PAYLOAD = { token: "tok", url: "wss://livekit.test", room_name: "space-devices" }
const settle = () => new Promise((r) => setTimeout(r, 0))

let devices
let events

beforeEach(() => {
  livekitFake.created.length = 0
  livekitFake.switchFails = false
  devices = [...MICS, ...CAMS, ...OUTS]
  resetClientState()
  __resetForTests()

  events = []
  const win = new EventTarget()
  Object.assign(win, {
    __livekit_room: null,
    __livekitRoom: null,
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
  })
  for (const name of [DEVICE_FALLBACK_EVENT, ACTIVE_DEVICE_EVENT, AUDIO_PLAYBACK_EVENT]) {
    win.addEventListener(name, (e) => events.push([name, e.detail]))
  }
  vi.stubGlobal("window", win)
  vi.stubGlobal("document", {
    createElement: () => fakeNode(),
    querySelector: () => null,
    querySelectorAll: () => [],
    getElementById: () => null,
    addEventListener() {},
    removeEventListener() {},
    dispatchEvent: () => true,
    body: fakeNode(),
  })
  vi.stubGlobal("requestAnimationFrame", (cb) => cb())
  vi.stubGlobal("localStorage", fakeStorage())
  vi.stubGlobal("navigator", {
    userAgent: "Mozilla/5.0 (Macintosh) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    mediaDevices: {
      enumerateDevices: () => Promise.resolve(asDeviceInfos(devices)),
      addEventListener() {},
      removeEventListener() {},
    },
  })
})

afterEach(() => {
  vi.unstubAllGlobals()
})

describe("_newRoom starts on the remembered devices", () => {
  it("passes the stored deviceIds, NON-exact, as capture and output defaults", () => {
    // An audio element with setSinkId: output selection is supported.
    vi.stubGlobal("document", { createElement: () => ({ setSinkId() {} }) })
    ClientState.set(NAMESPACE, "audioinput", { deviceId: "air-1", label: "AirPods Pro" })
    ClientState.set(NAMESPACE, "videoinput", { deviceId: "cam-1", label: "FaceTime HD Camera" })
    ClientState.set(NAMESPACE, "audiooutput", { deviceId: "out-1", label: "AirPods Pro" })

    const room = buildHook()._newRoom()

    expect(room.opts.audioCaptureDefaults).toEqual({ deviceId: "air-1" })
    expect(room.opts.videoCaptureDefaults).toEqual({ deviceId: "cam-1" })
    expect(room.opts.audioOutput).toEqual({ deviceId: "out-1" })
    expect(room.opts.disconnectOnPageLeave).toBe(false)
  })

  it("leaves audioOutput out where the browser cannot choose an output", () => {
    vi.stubGlobal("document", { createElement: () => ({}) })
    ClientState.set(NAMESPACE, "audiooutput", { deviceId: "out-1", label: "AirPods Pro" })
    expect(buildHook()._newRoom().opts.audioOutput).toBeUndefined()
  })

  it("with nothing stored the Room is exactly what it was", () => {
    const room = buildHook()._newRoom()
    expect(room.opts).toEqual({
      adaptiveStream: true,
      dynacast: true,
      publishDefaults: { simulcast: true },
      disconnectOnPageLeave: false,
    })
  })

  it("_join matches a rotated deviceId by label before building the Room", async () => {
    ClientState.set(NAMESPACE, "audioinput", { deviceId: "air-OLD", label: "AirPods Pro" })
    await buildHook()._join(PAYLOAD)
    expect(livekitFake.created[0].opts.audioCaptureDefaults).toEqual({ deviceId: "air-1" })
  })
})

describe("the room registry", () => {
  it("_join registers the room and _leave unregisters it", async () => {
    const hook = buildHook()
    await hook._join(PAYLOAD)
    const room = livekitFake.created[0]
    expect(activeRoom()).toBe(room)
    await hook._leave()
    expect(activeRoom()).toBeNull()
  })

  it("_adoptRoom re-registers a surviving room on remount", async () => {
    const first = buildHook()
    await first._join(PAYLOAD)
    const room = livekitFake.created[0]
    first._cleanupRoom() // what a teardown would leave
    room.state = "connected"
    expect(activeRoom()).toBeNull()

    buildHook()._adoptRoom(room)
    expect(activeRoom()).toBe(room)
  })

  it("the native hand-off registers no room", async () => {
    window.Capacitor = {
      Plugins: {
        SuiteMeetings: {
          join: () => Promise.resolve({ status: "starting" }),
          addListener: () => Promise.resolve({ remove() {} }),
        },
      },
    }
    await buildHook()._join({ ...PAYLOAD, meeting_id: "m1" })
    expect(livekitFake.created.length).toBe(0)
    expect(activeRoom()).toBeNull()
  })
})

describe("MediaDevicesChanged: the active microphone disappears", () => {
  async function joinedOnAirPods({ micEnabled }) {
    const hook = buildHook()
    await hook._join({ ...PAYLOAD, mic_enabled: micEnabled, camera_enabled: false })
    const room = livekitFake.created[0]
    // Learn the labels while the AirPods are still plugged in.
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()
    events.length = 0
    room.switched.length = 0
    return room
  }

  it("unmuted: switches to the fallback and emits meeting:device-fallback", async () => {
    const room = await joinedOnAirPods({ micEnabled: true })
    expect(room.micPub.isMuted).toBe(false)

    devices = devices.filter((d) => d.deviceId !== "air-1")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(room.switched).toContainEqual(["audioinput", "default", undefined])
    expect(events.find(([n]) => n === DEVICE_FALLBACK_EVENT)?.[1]).toEqual({
      kind: "audioinput",
      fromLabel: "AirPods Pro",
      toLabel: "Default - MacBook Pro Microphone",
      surface: "meeting",
    })
  })

  // The case livekit misses.
  it("MUTED at unplug: still switches and still emits meeting:device-fallback", async () => {
    const room = await joinedOnAirPods({ micEnabled: false })
    expect(room.micPub.isMuted).toBe(true)

    devices = devices.filter((d) => d.deviceId !== "air-1")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(room.switched).toContainEqual(["audioinput", "default", undefined])
    expect(room.getActiveDevice("audioinput")).toBe("default")
    expect(events.find(([n]) => n === DEVICE_FALLBACK_EVENT)?.[1]).toEqual({
      kind: "audioinput",
      fromLabel: "AirPods Pro",
      toLabel: "Default - MacBook Pro Microphone",
      surface: "meeting",
    })
  })

  it("a device list change that keeps the active mic switches nothing", async () => {
    const room = await joinedOnAirPods({ micEnabled: true })
    devices = [...devices, { kind: "audioinput", deviceId: "usb-1", label: "USB Mic" }]
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()
    expect(room.switched).toEqual([])
    expect(events.some(([n]) => n === DEVICE_FALLBACK_EVENT)).toBe(false)
  })
})

// Stage 5 review, on a real LiveKit room: livekit usually recovers FIRST.
// Unmuted, `handleTrackEnded` restarts the track (ActiveDeviceChanged) before
// MediaDevicesChanged; muted, `selectDefaultDevices` runs inside livekit's
// own devicechange handler before it emits MediaDevicesChanged. Either way
// `getActiveDevice` already names a present device (or "default", which
// never disappears) when our handler runs, so reading it after recovery
// announced nothing. The strap must name the device the person was ACTUALLY
// on. Real groupIds: Chrome's "default" entry shares its device's groupId.
describe("the strap when livekit recovers first (stage 5)", () => {
  const PLUGGED = [
    { kind: "audioinput", deviceId: "default", label: "Default - AirPods Pro", groupId: "gA" },
    { kind: "audioinput", deviceId: "air-1", label: "AirPods Pro", groupId: "gA" },
    { kind: "audioinput", deviceId: "mbp-1", label: "MacBook Pro Microphone", groupId: "gM" },
  ]
  const UNPLUGGED = [
    { kind: "audioinput", deviceId: "default", label: "Default - MacBook Pro Microphone", groupId: "gM" },
    { kind: "audioinput", deviceId: "mbp-1", label: "MacBook Pro Microphone", groupId: "gM" },
  ]
  const STRAP = {
    kind: "audioinput",
    fromLabel: "AirPods Pro",
    toLabel: "MacBook Pro Microphone",
    surface: "meeting",
  }
  const straps = () => events.filter(([n]) => n === DEVICE_FALLBACK_EVENT).map(([, d]) => d)

  async function joinedOn(deviceId, { micEnabled }) {
    devices = [...PLUGGED, ...CAMS, ...OUTS]
    const hook = buildHook()
    await hook._join({ ...PAYLOAD, mic_enabled: micEnabled, camera_enabled: false })
    const room = livekitFake.created[0]
    room.active.set("audioinput", deviceId)
    // What livekit emits when the mic track publishes.
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", deviceId)
    await settle()
    events.length = 0
    room.switched.length = 0
    return room
  }

  function unplugAirPods() {
    devices = [...UNPLUGGED, ...CAMS, ...OUTS]
  }

  it("unmuted: handleTrackEnded restarted the track on 'default' BEFORE MediaDevicesChanged", async () => {
    const room = await joinedOn("air-1", { micEnabled: true })
    unplugAirPods()
    room.active.set("audioinput", "default")
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "default")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
    // livekit already moved it: nothing for us to switch.
    expect(room.switched).toEqual([])
  })

  it("muted: selectDefaultDevices moved it to the first mic BEFORE MediaDevicesChanged", async () => {
    const room = await joinedOn("air-1", { micEnabled: false })
    unplugAirPods()
    await room.switchActiveDevice("audioinput", "default")
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "default")
    room.switched.length = 0
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
    expect(room.switched).toEqual([])
  })

  it("on 'default' (Chrome): the entry stays listed but now means another mic", async () => {
    const room = await joinedOn("default", { micEnabled: false })
    unplugAirPods()
    // livekit's Chrome branch: same deviceId, new label, active is default.
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "default")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
    expect(room.switched).toEqual([])
  })

  it("devicechange first: the strap appears exactly once, however many handlers and echoes follow", async () => {
    const room = await joinedOn("air-1", { micEnabled: false })
    unplugAirPods()
    // The bar and the client both listen: two runs of the handler.
    room.emit(RoomEvent.MediaDevicesChanged)
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()
    // livekit's late echo of the move, and another devicechange.
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "default")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
    expect(room.switched).toEqual([["audioinput", "default", undefined]])
  })

  it("a device that was NOT in use going away: no strap", async () => {
    const room = await joinedOn("air-1", { micEnabled: true })
    devices = [PLUGGED[0], PLUGGED[1], ...CAMS, ...OUTS]
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([])
    expect(room.switched).toEqual([])
  })

  it("a person's own pick is never announced as a disconnect", async () => {
    const room = await joinedOn("air-1", { micEnabled: true })
    expect((await selectDevice("audioinput", "mbp-1")).ok).toBe(true)
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "mbp-1")
    unplugAirPods()
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([])
  })

  it("unplugged again after a re-plug: announced again", async () => {
    const room = await joinedOn("air-1", { micEnabled: true })
    unplugAirPods()
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()
    devices = [...PLUGGED, ...CAMS, ...OUTS]
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()
    expect((await selectDevice("audioinput", "air-1")).ok).toBe(true)
    unplugAirPods()
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP, STRAP])
  })
})

describe("ActiveDeviceChanged", () => {
  it("becomes meeting:active-device", async () => {
    await buildHook()._join(PAYLOAD)
    const room = livekitFake.created[0]
    await selectDevice("audioinput", "mbp-1", { room: null }) // learn labels
    events.length = 0
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "air-1")
    expect(events).toEqual([
      [ACTIVE_DEVICE_EVENT, { kind: "audioinput", deviceId: "air-1", label: "AirPods Pro" }],
    ])
  })
})

describe("selectDevice through the registered meeting room", () => {
  it("a failed switch does not persist the choice", async () => {
    await buildHook()._join(PAYLOAD)
    livekitFake.switchFails = true
    const result = await selectDevice("audioinput", "mbp-1")
    expect(result.ok).toBe(false)
    expect(result.deviceId).toBe("air-1")
    expect(livekitFake.created[0].switched).toEqual([["audioinput", "mbp-1", true]])
    expect(getPreference("audioinput")).toBeNull()
  })

  it("a working switch persists it", async () => {
    await buildHook()._join(PAYLOAD)
    expect((await selectDevice("audioinput", "mbp-1")).ok).toBe(true)
    expect(getPreference("audioinput")).toEqual({
      deviceId: "mbp-1",
      label: "MacBook Pro Microphone",
    })
  })
})

// Stage 5 round 2, on a real LiveKit room: a /meetings or quickmeet join
// publishes the mic on the capture default and livekit emits NO
// ActiveDeviceChanged for it, so nothing had recorded the device the person
// was on. livekit then recovers first and announces only the NEW device.
// The room's connect and LocalTrackPublished must seed it.
describe("the strap when nobody picked a device and the join announced nothing (round 2)", () => {
  const PLUGGED = [
    { kind: "audioinput", deviceId: "default", label: "Default - MacBook Pro Microphone", groupId: "gM" },
    { kind: "audioinput", deviceId: "air-1", label: "AirPods Pro", groupId: "gA" },
    { kind: "audioinput", deviceId: "mbp-1", label: "MacBook Pro Microphone", groupId: "gM" },
  ]
  const UNPLUGGED = [PLUGGED[0], PLUGGED[2]]
  const STRAP = {
    kind: "audioinput",
    fromLabel: "AirPods Pro",
    toLabel: "MacBook Pro Microphone",
    surface: "meeting",
  }
  const straps = () => events.filter(([n]) => n === DEVICE_FALLBACK_EVENT).map(([, d]) => d)

  // Joined on air-1 (livekit's activeDeviceMap holds the capture default),
  // the mic published, and NO ActiveDeviceChanged.
  async function joinedSilently({ micEnabled, asked = "air-1", captured = null }) {
    devices = [...PLUGGED, ...CAMS, ...OUTS]
    const hook = buildHook()
    await hook._join({ ...PAYLOAD, mic_enabled: micEnabled, camera_enabled: false })
    const room = livekitFake.created[0]
    room.active.set("audioinput", asked)
    if (captured) room.micPub.track.mediaStreamTrack = { getSettings: () => ({ deviceId: captured }) }
    room.emit(RoomEvent.LocalTrackPublished, room.micPub, room.localParticipant)
    await settle()
    events.length = 0
    room.switched.length = 0
    return room
  }

  function unplugAirPods() {
    devices = [...UNPLUGGED, ...CAMS, ...OUTS]
  }

  it("unmuted: handleTrackEnded restarts the track BEFORE MediaDevicesChanged: one strap", async () => {
    const room = await joinedSilently({ micEnabled: true })
    unplugAirPods()
    room.active.set("audioinput", "mbp-1")
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "mbp-1")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
    expect(room.switched).toEqual([])
  })

  it("muted: selectDefaultDevices moves it BEFORE MediaDevicesChanged: one strap", async () => {
    const room = await joinedSilently({ micEnabled: false })
    unplugAirPods()
    await room.switchActiveDevice("audioinput", "default")
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "default")
    room.switched.length = 0
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
    expect(room.switched).toEqual([])
  })

  for (const micEnabled of [true, false]) {
    it(`devicechange first (${micEnabled ? "unmuted" : "muted"}): one strap, then livekit's late move adds none`, async () => {
      const room = await joinedSilently({ micEnabled })
      unplugAirPods()
      room.emit(RoomEvent.MediaDevicesChanged)
      await settle()
      room.active.set("audioinput", "mbp-1")
      room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "mbp-1")
      room.emit(RoomEvent.MediaDevicesChanged)
      await settle()

      expect(straps()).toEqual([STRAP])
      expect(room.switched).toEqual([["audioinput", "default", undefined]])
    })
  }

  it("the published track's own deviceId wins over what the room was asked for", async () => {
    // Asked for the MacBook mic (non-exact), the browser opened the AirPods.
    const room = await joinedSilently({ micEnabled: true, asked: "mbp-1", captured: "air-1" })
    unplugAirPods()
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "mbp-1")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
  })

  it("a track captured on 'default' is seeded as the device behind it, by groupId", async () => {
    devices = [...PLUGGED, ...CAMS, ...OUTS]
    devices[0] = { ...PLUGGED[0], label: "Default - AirPods Pro", groupId: "gA" }
    const hook = buildHook()
    await hook._join({ ...PAYLOAD, mic_enabled: true, camera_enabled: false })
    const room = livekitFake.created[0]
    room.active.set("audioinput", "default")
    room.micPub.track.mediaStreamTrack = { getSettings: () => ({ deviceId: "default" }) }
    room.emit(RoomEvent.LocalTrackPublished, room.micPub, room.localParticipant)
    await settle()
    events.length = 0
    unplugAirPods()
    room.emit(RoomEvent.ActiveDeviceChanged, "audioinput", "mbp-1")
    room.emit(RoomEvent.MediaDevicesChanged)
    await settle()

    expect(straps()).toEqual([STRAP])
  })
})

// Task 01a28136 stage 2. A virtual input the join would fall to WITHOUT the
// person choosing it (the OS default set to a loopback, say) publishes
// silence, so the join takes the first real input and says so. A virtual
// input the person picked (a noise filter, a loopback on purpose) is theirs.
describe("virtual microphones at join", () => {
  const VIRTUAL_DEFAULT = [
    { kind: "audioinput", deviceId: "default", label: "Default - BlackHole 2ch (Virtual)" },
    { kind: "audioinput", deviceId: "bh-1", label: "BlackHole 2ch (Virtual)" },
    { kind: "audioinput", deviceId: "mbp-1", label: "MacBook Pro Microphone" },
  ]

  const skips = () =>
    events.filter(([name, d]) => name === DEVICE_FALLBACK_EVENT && d.reason === "virtual")

  it("join skips a virtual default mic", async () => {
    devices = [...VIRTUAL_DEFAULT, ...CAMS]
    await buildHook()._join({ ...PAYLOAD, mic_enabled: true, camera_enabled: false })
    expect(livekitFake.created[0].opts.audioCaptureDefaults).toEqual({ deviceId: "mbp-1" })
    expect(skips().map(([, d]) => d)).toEqual([
      {
        kind: "audioinput",
        fromLabel: "BlackHole 2ch (Virtual)",
        toLabel: "MacBook Pro Microphone",
        reason: "virtual",
        surface: "meeting",
      },
    ])
  })

  it("an explicitly chosen virtual mic is still used", async () => {
    devices = [...VIRTUAL_DEFAULT, ...CAMS]
    ClientState.set(NAMESPACE, "audioinput", { deviceId: "bh-1", label: "BlackHole 2ch (Virtual)" })
    await buildHook()._join({ ...PAYLOAD, mic_enabled: true, camera_enabled: false })
    expect(livekitFake.created[0].opts.audioCaptureDefaults).toEqual({ deviceId: "bh-1" })
    expect(skips()).toEqual([])
  })

  it("a real default mic is left to the browser, with no notice", async () => {
    await buildHook()._join({ ...PAYLOAD, mic_enabled: true, camera_enabled: false })
    expect(livekitFake.created[0].opts.audioCaptureDefaults).toBeUndefined()
    expect(skips()).toEqual([])
  })

  it("only virtual inputs: the virtual default is used, with no notice", async () => {
    devices = [...VIRTUAL_DEFAULT.slice(0, 2), ...CAMS]
    await buildHook()._join({ ...PAYLOAD, mic_enabled: true, camera_enabled: false })
    expect(livekitFake.created[0].opts.audioCaptureDefaults).toBeUndefined()
    expect(skips()).toEqual([])
  })
})

describe("the call's sound blocked by autoplay", () => {
  it("AudioPlaybackStatusChanged announces blocked playback and the next gesture calls startAudio", async () => {
    const listeners = new Map()
    vi.stubGlobal("document", {
      createElement: () => fakeNode(),
      querySelector: () => null,
      querySelectorAll: () => [],
      getElementById: () => null,
      addEventListener: (type, fn) => listeners.set(type, fn),
      removeEventListener: (type, fn) => {
        if (listeners.get(type) === fn) listeners.delete(type)
      },
      dispatchEvent: () => true,
      body: fakeNode(),
    })
    await buildHook()._join({ ...PAYLOAD, mic_enabled: false, camera_enabled: false })
    const room = livekitFake.created[0]
    room.startAudio = vi.fn(() => Promise.resolve())
    const playback = () => events.filter(([name]) => name === AUDIO_PLAYBACK_EVENT).map(([, d]) => d)

    room.canPlaybackAudio = false
    room.emit(RoomEvent.AudioPlaybackStatusChanged, false)
    expect(playback()).toEqual([{ blocked: true, surface: "meeting" }])

    listeners.get("keydown")({ type: "keydown", key: "Escape" })
    expect(room.startAudio).not.toHaveBeenCalled()
    listeners.get("pointerdown")({ type: "pointerdown" })
    expect(room.startAudio).toHaveBeenCalledTimes(1)

    room.canPlaybackAudio = true
    room.emit(RoomEvent.AudioPlaybackStatusChanged, true)
    expect(playback()[1]).toEqual({ blocked: false, surface: "meeting" })
    expect(listeners.has("pointerdown")).toBe(false)
  })
})
