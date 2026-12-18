// The meeting's audio honesty helpers (task 01a28136 stage 2), built
// SEPARATELY from js/app.js (esbuild profile `meeting_audio`) and fetched by
// `loadMeetingAudio()` in js/lib/media_devices.js when a meeting client
// mounts. app.js sits at its size ceiling (test/no_excalidraw_in_app_bundle_test.mjs),
// so everything here stays out of it: the virtual-microphone skip at join,
// the "Turn on sound" strap, and the gesture that starts blocked call audio.
//
// It imports nothing from app.js's modules: a second copy of media_devices.js
// would carry its own (empty) device cache. Callers pass what it needs.

const DEVICE_FALLBACK_EVENT = "meeting:device-fallback"
const DEFAULT_PREFIX_RE = /^Default\s*-\s*/i

export const SOUND_PAUSED_TEXT = "The call's sound is paused, so you can't hear anyone."
export const TURN_ON_SOUND = "Turn on sound"

// The strap's ✕-in-disc mark: the status hue sits on this aria-hidden icon
// only; the line itself is base-content.
const DOWN_ICON_CLASS = "hero-x-circle size-4 shrink-0 text-error"

// The virtual input the last `joinMic` stepped over: `{fromLabel, toLabel}`.
let virtualSkip = null

// The microphone a join starts on. The person's OWN pick (a stored preference
// still present, by id or label) is used as is, virtual or not: people choose
// noise filters and loopbacks on purpose. Only a virtual input the join would
// fall to WITHOUT that choice (the browser's `default`, or the first input
// after a missing preference) is skipped, for the first real input. With no
// real input the virtual one is used. Returns the deviceId, or null for "let
// the browser choose" (nothing stored and nothing skipped).
export function joinMic(devices, pref) {
  virtualSkip = null
  const list = (devices || []).filter((d) => d && (!d.kind || d.kind === "audioinput"))
  const byId = pref && list.find((d) => d.deviceId === pref.deviceId)
  const byLabel = pref && pref.label && list.find((d) => d.label === pref.label)
  const picked = byId || byLabel
  if (picked) return picked.deviceId
  const device = list.find((d) => d.deviceId === "default") || list[0] || null
  if (device && device.virtual) {
    const real = list.find((d) => !d.virtual && d.deviceId !== "default")
    if (real) {
      virtualSkip = {
        fromLabel: (device.label || "").replace(DEFAULT_PREFIX_RE, ""),
        toLabel: real.label,
      }
      return real.deviceId
    }
  }
  if (!pref) return null
  return device ? device.deviceId : pref.deviceId
}

// Say once, on the joined room's surface, that a virtual input was skipped.
export function announceSkip(surface = "meeting", win = window) {
  const skip = virtualSkip
  virtualSkip = null
  if (!skip || !win || typeof win.dispatchEvent !== "function") return false
  win.dispatchEvent(
    new CustomEvent(DEVICE_FALLBACK_EVENT, {
      detail: {
        kind: "audioinput",
        ...skip,
        reason: "virtual",
        text: virtualText(skip.fromLabel, skip.toLabel),
        ...(surface ? { surface } : {}),
      },
    }),
  )
  return true
}

export function virtualText(fromLabel, toLabel) {
  return `Using ${toLabel}. ${fromLabel || "That device"} is a virtual input, so it was skipped.`
}

function el(doc, tag, attrs, children = []) {
  const node = doc.createElement(tag)
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v)
  for (const c of children) node.appendChild(typeof c === "string" ? doc.createTextNode(c) : c)
  return node
}

const STRAP = '[data-role="meeting-start-audio"]'
const SLOT = '[data-role="meeting-device-notice-slot"]'

// The device panels showing `surface`'s notices: a top bar panel marked
// `when-alone` gives way to any other panel's slot, as its own straps do.
function slotsFor(doc, surface) {
  const slots = Array.from(doc.querySelectorAll(SLOT))
  const rootOf = (slot) => slot.closest('[data-role="meeting-devices"]')
  const ours = slots.filter((slot) => {
    const root = rootOf(slot)
    return root && (root.getAttribute("data-devices-surface") || "meeting") === (surface || "meeting")
  })
  const shared = ours.filter((slot) => rootOf(slot).getAttribute("data-devices-notice") !== "when-alone")
  return shared.length ? shared : ours.slice(0, 1)
}

function removeStraps(doc) {
  for (const strap of Array.from(doc.querySelectorAll(STRAP))) {
    if (strap.parentNode) strap.parentNode.removeChild(strap)
  }
}

// The call's sound could not autoplay (`room.canPlaybackAudio` false): a
// "Turn on sound" strap above each of the surface's device slots, and until
// the sound plays the next click or key press (not Esc) anywhere on the page
// starts it, since startAudio needs a gesture. The strap is its own node,
// in flow directly above the slot, so a device strap replacing the slot's
// children never removes it; it leads, as the design direction orders.
// `hook._audioOff` disarms; MeetingClient calls it on release.
export function playback(room, hook, surface = "meeting", doc = document) {
  const startAudio = () => Promise.resolve(room.startAudio())
  if (room.canPlaybackAudio !== false) {
    if (hook._audioOff) hook._audioOff()
    return
  }
  if (hook._audioOff || !doc || typeof room.startAudio !== "function") return
  const start = (e) => {
    if (!(e && e.type === "keydown" && e.key === "Escape")) startAudio().catch(() => {})
  }
  doc.addEventListener("pointerdown", start, true)
  doc.addEventListener("keydown", start, true)
  hook._audioOff = () => {
    hook._audioOff = null
    doc.removeEventListener("pointerdown", start, true)
    doc.removeEventListener("keydown", start, true)
    removeStraps(doc)
  }
  for (const slot of slotsFor(doc, surface)) {
    if (!slot.parentNode) continue
    const action = el(
      doc,
      "button",
      {
        type: "button",
        "data-role": "meeting-start-audio-action",
        class: "btn btn-ghost btn-sm min-h-11 shrink-0 px-2 font-semibold text-base-content underline",
      },
      [TURN_ON_SOUND],
    )
    const strap = el(
      doc,
      "div",
      {
        "data-role": "meeting-start-audio",
        "data-tier": "down",
        role: "alert",
        class:
          "mx-2 my-1 flex flex-wrap items-center gap-x-2 gap-y-1 rounded-field border border-error border-l-4 bg-base-100 py-1.5 pr-1 pl-3 text-sm font-semibold text-base-content",
      },
      [
        el(doc, "span", { class: DOWN_ICON_CLASS, "aria-hidden": "true" }),
        el(doc, "span", { "data-notice-text": "", class: "min-w-0 flex-1 break-words" }, [SOUND_PAUSED_TEXT]),
        action,
      ],
    )
    action.addEventListener("click", () => {
      startAudio()
        .then(() => {
          if (room.canPlaybackAudio !== false && hook._audioOff) hook._audioOff()
        })
        .catch((err) => console.warn("[meeting_audio] startAudio failed", err && err.message))
    })
    slot.parentNode.insertBefore(strap, slot)
  }
}

export const MeetingAudio = Object.freeze({ mic: joinMic, skip: announceSkip, play: playback, joinMic, announceSkip, virtualText, playback })

export function install() {
  window.__burrow_meeting_audio = MeetingAudio
  return MeetingAudio
}

if (typeof window !== "undefined") install()
