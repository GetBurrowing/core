// Reconnect at once on foreground and network return (task 01a296f2 stage 2,
// "Reconnect without the loop").
//
// WHY. After a drop, Phoenix retries on a backoff that reaches 5000 ms after
// nine tries (deps/phoenix socket.js reconnectAfterMs). Phoenix itself
// reconnects at once only on `visibilitychange` to visible and on its own
// `pageshow` after a `pagehide`. Nothing reconnects on `online`, and the
// iOS/Capacitor `resume` event only updated the reconnect indicator. So a
// phone back on the network, or an app coming back to the foreground, could
// sit for up to 5 s before the next tick.
//
// WHAT IT DOES. On `online`, `resume`, `pageshow` (persisted) and, as a
// backstop, `visibilitychange` to visible: if the socket is not connected,
// not already connecting, and its last close was not clean (a deliberate
// disconnect stays down), it resets the backoff and does what Phoenix does on
// visibility (socket.js visibilitychange handler):
// `teardown(() => connect())`. A burst (online + visibilitychange + resume in
// one wake) makes ONE attempt: at most one per `minGapMs` (1000 ms).
//
// It skips while `isHeld()` says reload_guard is holding a reload for a busy
// upload, because reload_guard's own nudge owns the socket then.
//
// The attempt goes through the socket's normal connect, so reconnect_escalation.js
// sees it and its result through the same onOpen/onClose/page-loading events
// as any backoff retry.

export const MIN_GAP_MS = 1000

export function installReconnectNow({
  socket = () => null,
  win = window,
  doc = document,
  now = () => Date.now(),
  isHeld = () => false,
  minGapMs = MIN_GAP_MS,
} = {}) {
  let lastAttempt = -Infinity

  const getSocket = () => (typeof socket === "function" ? socket() : socket)

  function attempt(reason) {
    const s = getSocket()
    if (!s) return false
    if (typeof s.isConnected === "function" && s.isConnected()) return false
    if (typeof s.connectionState === "function" && s.connectionState() === "connecting") return false
    if (s.closeWasClean) return false
    if (isHeld()) return false
    const t = now()
    if (t - lastAttempt < minGapMs) return false
    lastAttempt = t
    if (s.reconnectTimer && typeof s.reconnectTimer.reset === "function") s.reconnectTimer.reset()
    s.teardown(() => s.connect())
    return reason || true
  }

  const onOnline = () => attempt("online")
  const onResume = () => attempt("resume")
  const onPageShow = (e) => {
    if (e && e.persisted) attempt("pageshow")
  }
  const onVisibility = () => {
    if (doc.visibilityState === "visible") attempt("visible")
  }

  win.addEventListener("online", onOnline)
  win.addEventListener("pageshow", onPageShow)
  doc.addEventListener("resume", onResume)
  doc.addEventListener("visibilitychange", onVisibility)

  return {
    attempt,
    dispose() {
      win.removeEventListener("online", onOnline)
      win.removeEventListener("pageshow", onPageShow)
      doc.removeEventListener("resume", onResume)
      doc.removeEventListener("visibilitychange", onVisibility)
    },
  }
}
