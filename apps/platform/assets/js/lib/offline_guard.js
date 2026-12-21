// Hold back changes while the socket is down (task 01a296f2 stage 3,
// "Reconnect without the loop").
//
// WHY. While disconnected, LiveView drops every server push without a word:
// View.pushWithReply rejects "no connection" and pushHookEvent only logs. A
// send, approve, assign or save made during a reconnect vanished with no
// feedback. The thread reply composer (data-clear-on-submit) also cleared its
// own text on submit, so the words were lost although nothing was sent.
//
// WHAT IT DOES. Window CAPTURE-phase `submit` and `click` listeners, installed
// before the LiveSocket, so they run before LiveView's handlers and before
// any listener on the form itself (compose_input.js clears and drops the
// draft in the form's own submit listener). While the main view is not
// connected they block an action that would push to the server:
//   * a submit of a form with phx-submit;
//   * a click whose closest phx-click (the clicked element or a parent, as
//     LiveView resolves it) is a plain event name, or a JS command list with
//     a `push` op anywhere in it (JS.toggle |> JS.push still pushes), or an
//     `exec` of an attribute that does.
// Blocking is preventDefault + stopImmediatePropagation: LiveView never sees
// the action, so no phx-click-loading class or phx-disable-with is applied
// and nothing is left stuck. Then one quiet toast: "You're offline. Try again
// in a moment."
//
// NOT blocked either: a control marked `data-offline-ok`, whose client ops
// do the job and whose push is harmless if dropped (a modal's close: JS.hide
// plus a push that only clears the server's "open" flag, which the rejoin's
// remount resets anyway). Blocking it left the modal impossible to close.
//
// NOT blocked: pure client JS commands (JS.toggle, JS.show, JS.hide, class
// and attribute ops, JS.dispatch, JS.navigate/JS.patch), phx-change typing,
// links (offline_nav.js holds those), and pages with no main LiveView.
//
// `guardOffline()` is the same check for hooks: call it at the start of a
// hook pushEvent that changes something, and return when it says true.

import { toast } from "./status_toast"

export const OFFLINE_TEXT = "You're offline. Try again in a moment."
export const OFFLINE_TOAST_ID = "offline-toast"
export const OFFLINE_TOAST_MS = 3000

let state = null

export function showOfflineToast(doc, win) {
  return toast(OFFLINE_TEXT, {
    id: OFFLINE_TOAST_ID,
    role: "offline-toast",
    ms: OFFLINE_TOAST_MS,
    variant: "surface",
    icon: "hero-signal-slash",
    doc,
    win,
  })
}

function mainConnected(liveSocket, doc) {
  if (!liveSocket || typeof liveSocket.isConnected !== "function" || !liveSocket.isConnected()) return false
  return doc.querySelector("[data-phx-main].phx-connected") !== null
}

// True while there is a main LiveView and it is not connected.
export function offline(liveSocket, doc) {
  if (doc.querySelector("[data-phx-main]") === null) return false
  return !mainConnected(liveSocket, doc)
}

// Does this phx-click value push to the server? `el` resolves `exec`.
export function clickPushes(value, el = null, depth = 0) {
  if (value == null) return false
  const v = String(value).trim()
  if (v === "") return false
  if (!v.startsWith("[")) return true
  let ops
  try {
    ops = JSON.parse(v)
  } catch (_e) {
    // Not a command list LiveView could run as JS, so LiveView treats it as
    // an event name: it pushes.
    return true
  }
  if (!Array.isArray(ops)) return true
  return ops.some((op) => {
    if (!Array.isArray(op)) return false
    const [kind, args] = op
    if (kind === "push") return true
    if (kind === "exec" && depth < 4 && el) {
      const attr = args && args.attr
      const to = args && args.to
      const source = to && el.ownerDocument ? el.ownerDocument.querySelector(to) : el
      const nested = attr && source && source.getAttribute ? source.getAttribute(attr) : null
      return clickPushes(nested, source, depth + 1)
    }
    return false
  })
}

function closestPhxClick(target) {
  if (!target || typeof target.closest !== "function") return null
  return target.closest("[phx-click]")
}

export function installOfflineGuard({
  liveSocket = () => null,
  win = window,
  doc = document,
  showToast = () => showOfflineToast(doc, win),
} = {}) {
  const socket = () => (typeof liveSocket === "function" ? liveSocket() : liveSocket)
  const isOffline = () => offline(socket(), doc)

  function block(e) {
    e.preventDefault()
    e.stopImmediatePropagation()
    showToast()
  }

  const onSubmit = (e) => {
    const form = e.target
    if (!form || typeof form.hasAttribute !== "function" || !form.hasAttribute("phx-submit")) return
    if (!isOffline()) return
    block(e)
  }

  const onClick = (e) => {
    if (e.defaultPrevented) return
    const el = closestPhxClick(e.target)
    if (!el) return
    if (typeof el.hasAttribute === "function" && el.hasAttribute("data-offline-ok")) return
    if (!clickPushes(el.getAttribute("phx-click"), el)) return
    if (!isOffline()) return
    block(e)
  }

  win.addEventListener("submit", onSubmit, true)
  win.addEventListener("click", onClick, true)

  state = { isOffline, showToast }

  return {
    isOffline,
    dispose() {
      win.removeEventListener("submit", onSubmit, true)
      win.removeEventListener("click", onClick, true)
      if (state && state.isOffline === isOffline) state = null
    },
  }
}

// For hooks: true (and the toast shown) when a change must not be pushed now.
export function guardOffline() {
  if (!state || !state.isOffline()) return false
  state.showToast()
  return true
}
