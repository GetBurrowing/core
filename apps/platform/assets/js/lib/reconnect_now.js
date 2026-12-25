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
// WHAT IT DOES. On `online`, `resume` and, as a backstop, `visibilitychange`
// to visible: if the socket is not connected,
// not in a fresh open (below), and its last close was not clean (a
// deliberate disconnect stays down), it resets the backoff, drops the old
// conn and connects again at once. A burst (online + visibilitychange +
// resume in one wake) makes ONE attempt: at most one per `minGapMs`
// (1000 ms).
//
// LONGPOLL (fix after review, measured at 1dff3a1f). app.js sets
// longPollFallbackMs, so after the first failed websocket retry of a real
// outage Phoenix's connectWithFallback switches the transport to LongPoll for
// the rest of the page's life. A failed LongPoll attempt runs closeAndRetry,
// which leaves readyState "connecting" between retries, so connectionState()
// read "connecting" at every online/resume and this module never fired: the
// socket opened about 5150 ms after online, on the backoff tick. Now:
//   * "connecting" is skipped only for a genuinely fresh open, one that
//     started (Phoenix's transportConnect, stamped here) under
//     FRESH_OPEN_MS ago on the websocket transport. A LongPoll conn in
//     "connecting" is a retry loop and is eligible.
//   * The old conn is abandoned with its handlers removed before closing it,
//     so its close never reaches Phoenix's onConnClose: that would count one
//     more failed close, error the channels again and schedule a backoff
//     retry racing this connect.
//     Since Phoenix 1.8.19 `conn` is read-only: it returns the transport of
//     the socket's `connection`, and connect() does nothing while that
//     connection is there and not `ended`. So the connection is marked
//     ended and dropped (task 01a2abf4).
//   * If the page fell back to LongPoll after the websocket had already
//     worked here (primaryPassedHealthCheck) and the fallback is not
//     memorized for this session (phx:fallback:LongPoll, which Phoenix sets
//     only when the websocket never worked), the transport goes back to
//     WebSocket before connecting. connect() then runs connectWithFallback
//     again, so a network that blocks websockets still falls back.
//
// It skips while `isHeld()` says reload_guard is holding a reload for a busy
// upload, because reload_guard's own nudge owns the socket then.
//
// The attempt goes through the socket's normal connect, so reconnect_escalation.js
// sees it and its result through the same onOpen/onClose/page-loading events
// as any backoff retry.

export const MIN_GAP_MS = 1000
export const FRESH_OPEN_MS = 1000

export function installReconnectNow({
  socket = () => null,
  win = window,
  doc = document,
  now = () => Date.now(),
  isHeld = () => false,
  minGapMs = MIN_GAP_MS,
  freshOpenMs = FRESH_OPEN_MS,
  WebSocketClass = typeof WebSocket === "undefined" ? null : WebSocket,
} = {}) {
  let lastAttempt = -Infinity
  let openStartedAt = -Infinity
  let stamped = null

  // Stamp every transport open Phoenix starts (its own backoff retries
  // included), so "connecting" can be told apart from a stuck retry loop.
  function stamp(s) {
    if (!s || stamped === s || typeof s.transportConnect !== "function") return
    stamped = s
    const original = s.transportConnect
    s.transportConnect = function stampedTransportConnect(...args) {
      openStartedAt = now()
      return original.apply(this, args)
    }
  }

  const getSocket = () => {
    const s = typeof socket === "function" ? socket() : socket
    stamp(s)
    return s
  }

  const onLongPoll = (s) => !!(WebSocketClass && s.transport && s.transport !== WebSocketClass)

  function fallbackMemorized(s) {
    try {
      return typeof s.getSession === "function" && !!s.getSession("phx:fallback:LongPoll")
    } catch (_e) {
      return false
    }
  }

  // Drop the current conn without letting its close reach Phoenix.
  function abandon(s) {
    const c = s.conn
    if (c) {
      c.onopen = c.onerror = c.onmessage = c.onclose = () => {}
      try {
        c.close()
      } catch (_e) {}
    }
    if (s.connection) s.connection.ended = true
    s.connection = null
  }

  function attempt(reason) {
    const s = getSocket()
    if (!s) return false
    if (typeof s.isConnected === "function" && s.isConnected()) return false
    const longPoll = onLongPoll(s)
    const connecting = typeof s.connectionState === "function" && s.connectionState() === "connecting"
    if (connecting && !longPoll && now() - openStartedAt < freshOpenMs) return false
    if (s.closeWasClean) return false
    if (isHeld()) return false
    const t = now()
    if (t - lastAttempt < minGapMs) return false
    lastAttempt = t
    if (s.reconnectTimer && typeof s.reconnectTimer.reset === "function") s.reconnectTimer.reset()
    abandon(s)
    if (longPoll && s.primaryPassedHealthCheck && !fallbackMemorized(s) && typeof s.replaceTransport === "function") {
      s.replaceTransport(WebSocketClass)
    }
    s.connect()
    return reason || true
  }

  const onOnline = () => attempt("online")
  const onResume = () => attempt("resume")
  // No `pageshow` listener: on a bfcache restore (a persisted pageshow)
  // LiveView 1.1 reloads the page itself (live_socket.js bindTopLevelEvents)
  // before this code could do anything useful.
  const onVisibility = () => {
    if (doc.visibilityState === "visible") attempt("visible")
  }

  getSocket() // stamp Phoenix's own opens from the start
  win.addEventListener("online", onOnline)
  doc.addEventListener("resume", onResume)
  doc.addEventListener("visibilitychange", onVisibility)

  return {
    attempt,
    dispose() {
      win.removeEventListener("online", onOnline)
      doc.removeEventListener("resume", onResume)
      doc.removeEventListener("visibilitychange", onVisibility)
    },
  }
}
