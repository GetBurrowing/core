// Hold navigation taps while the LiveView socket is down (task 01a296f2
// stage 1, "Reconnect without the loop").
//
// WHY. LiveView 1.1's window click handler returns early when the socket is
// not connected and does NOT call preventDefault, so the browser follows the
// live link's href: a full document load that throws away the page and the
// reconnect already in progress, then starts a fresh mount and socket.
// `historyRedirect` and `pushHistoryPatch` do the same (Browser.redirect)
// when called while disconnected, and in_app_links.js routes its links
// through `historyRedirect`. On a phone that is resuming or on a bad network
// every tap restarts the reconnect: the loop.
//
// WHAT IT DOES. A window CAPTURE-phase click listener (installed before the
// LiveSocket, so it runs before LiveView's own bubble-phase handler and before
// nav_pending.js) looks at plain clicks on
//   * live links, `a[data-phx-link]` ("patch" or "redirect"), and
//   * the in-app links in_app_links.js handles, `a[data-in-app-link="path"]`
//     (same origin, not a raw asset).
// While the main view is not connected (`liveSocket.isConnected()` false, or
// no `[data-phx-main].phx-connected`), it calls preventDefault and
// stopImmediatePropagation and HOLDS one navigation. The last tap wins. When
// the main view has rejoined (a `phx:page-loading-stop` that finds it
// connected), the held navigation is replayed exactly once through
// `liveSocket.pushHistoryPatch` (patch) or `liveSocket.historyRedirect`.
//
// It leaves alone: modified clicks (meta, ctrl, shift, alt, a non-primary
// button), target=_blank or a named target, downloads, external links, clicks
// another handler already prevented, and pages with no main LiveView (a dead
// view has no socket to wait for, so its links are ordinary links).
//
// `onHold(anchor)`, `onReplay(anchor)` and `onDrop(anchor)` let app.js keep
// nav_pending.js in step: the held tap stays marked pending, its 8 s timeout
// starts at the replay, and a tap superseded by a later one is let go.

const LIVE_LINK_SELECTOR = "a[data-phx-link]"
const IN_APP_SELECTOR = 'a[data-in-app-link="path"]'

// Kept in step with in_app_links.js RAW_ASSET_PATH: those open the in-app
// image layer, never a navigation, so they are not held.
const RAW_ASSET_PATH =
  /^\/chat\/attachments\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$|^\/files\/blob\/[^/]+/i

export function modifiedClick(e) {
  if (!e) return true
  if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return true
  return typeof e.button === "number" && e.button !== 0
}

function opensElsewhere(anchor) {
  if (anchor.hasAttribute("download")) return true
  const target = anchor.getAttribute("target")
  return !!target && target.toLowerCase() !== "_self"
}

export function mainConnected(liveSocket, doc) {
  if (!liveSocket || typeof liveSocket.isConnected !== "function" || !liveSocket.isConnected()) return false
  return doc.querySelector("[data-phx-main].phx-connected") !== null
}

// Reads the click into a navigation, or null when it is not one this module
// may hold.
export function navigationFor(e, win) {
  const t = e && e.target
  if (!t || typeof t.closest !== "function") return null
  const anchor = t.closest(`${LIVE_LINK_SELECTOR}, ${IN_APP_SELECTOR}`)
  if (!anchor || opensElsewhere(anchor)) return null
  const href = anchor.getAttribute("href")
  if (!href || href.startsWith("#")) return null
  let url
  try {
    url = new URL(href, win.location.href)
  } catch (_e) {
    return null
  }
  if (url.origin !== win.location.origin || !/^https?:$/.test(url.protocol)) return null

  const liveType = anchor.getAttribute("data-phx-link")
  if (liveType === "patch" || liveType === "redirect") {
    return {
      anchor,
      kind: liveType,
      href: url.href,
      linkState: anchor.getAttribute("data-phx-link-state") || "push",
    }
  }
  if (anchor.getAttribute("data-in-app-link") === "path") {
    if (RAW_ASSET_PATH.test(url.pathname)) return null
    return {anchor, kind: "redirect", href: url.pathname + url.search + url.hash, linkState: "push"}
  }
  return null
}

export function installOfflineNav({
  liveSocket = () => null,
  win = window,
  doc = document,
  setTimer = (fn, ms) => win.setTimeout(fn, ms),
  onHold = () => {},
  onReplay = () => {},
  onDrop = () => {},
} = {}) {
  let held = null
  let replayTimer = null

  const socket = () => (typeof liveSocket === "function" ? liveSocket() : liveSocket)

  // A page with no main LiveView never connects: its links stay ordinary.
  const hasMain = () => doc.querySelector("[data-phx-main]") !== null
  const disconnected = () => hasMain() && !mainConnected(socket(), doc)

  function hold(nav, event) {
    if (held && held.anchor !== nav.anchor) onDrop(held.anchor)
    held = {...nav, event}
    onHold(nav.anchor)
  }

  function replay() {
    replayTimer = null
    if (!held) return
    const ls = socket()
    if (!mainConnected(ls, doc)) return
    const nav = held
    held = null
    // The rejoin may have re-rendered the shell; LiveView only uses the
    // element for its loading class, so a detached one is not passed.
    const targetEl = nav.anchor.isConnected === false ? null : nav.anchor
    onReplay(nav.anchor)
    if (nav.kind === "patch" && typeof ls.pushHistoryPatch === "function") {
      ls.pushHistoryPatch(nav.event, nav.href, nav.linkState, targetEl)
    } else {
      ls.historyRedirect(nav.event, nav.href, nav.linkState, null, targetEl)
    }
  }

  const onClick = (e) => {
    if (e.defaultPrevented || modifiedClick(e)) return
    const nav = navigationFor(e, win)
    if (!nav || !disconnected()) return
    e.preventDefault()
    e.stopImmediatePropagation()
    hold(nav, e)
  }

  const onStop = () => {
    if (!held || replayTimer != null) return
    if (!mainConnected(socket(), doc)) return
    // After every other page-loading-stop listener (the reconnect controller
    // settles first), and after LiveView finishes the rejoin's DOM work.
    replayTimer = setTimer(replay, 0)
  }

  win.addEventListener("click", onClick, true)
  win.addEventListener("phx:page-loading-stop", onStop)

  return {
    held: () => held,
    disconnected,
    // For in_app_links.js: hold a link it was about to send through
    // historyRedirect while disconnected. True when the link was held.
    holdIfDisconnected(event, anchor, path) {
      if (!disconnected()) return false
      hold({anchor, kind: "redirect", href: path, linkState: "push"}, event)
      return true
    },
    dispose() {
      win.removeEventListener("click", onClick, true)
      win.removeEventListener("phx:page-loading-stop", onStop)
      held = null
    },
  }
}
