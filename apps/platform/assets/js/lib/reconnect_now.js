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
//     connection is there. So `connection` is set to null (task 01a2abf4).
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
//
// ONE WAKE, ONE RECONNECT (task 01a2ab9f stage 2). Measured: both this module
// and Phoenix's own `visibilitychange` handler fired on a wake. This module
// listens on `document`, Phoenix on `window`, so this one ran first and
// opened a websocket; about 1 ms later Phoenix saw a socket that was not
// open, tore that half-open websocket down to reconnect itself, read the
// torn-down attempt as a failed websocket and switched the page to LongPoll
// for the rest of its life (3 of 3, against 0 of 3 with either handler
// alone). Now:
//   * No event acts by itself. Each one asks for a LOOK, which runs in a
//     timer task right after the event has been delivered to everybody, so
//     Phoenix's handler has gone first whatever the listener order. A burst
//     shares one look. The events are not stopped: other listeners get them.
//   * The look acts only if no new connection has been started since the
//     wake began (the transportConnect stamp). The one exception is the
//     return from LongPoll to the websocket above: Phoenix's wake reconnect
//     stays on LongPoll, so the look drops that poll and connects on the
//     websocket, as before.
//   * A Phoenix teardown that is still under way at the wake (it closes the
//     old conn and waits up to 1.5 s, in steps of 150 ms, for it to report
//     closed) is not waited for: the look drops the old conn and connects at
//     once. Measured with the real package: a teardown that ends with
//     `connect()` then does nothing, because Phoenix's connect returns while
//     a conn exists. The teardown of Phoenix's heartbeat timeout ends by
//     scheduling a backoff retry instead, and that retry tore the new
//     connection down (two connections, 12 of 12). So when a teardown ends
//     and a newer websocket is opening or open, the retry it has just
//     scheduled is cancelled. Not when the newer one has already failed:
//     then the retry is needed.
//   * THE RETRY LEFT FROM THE CLOSE. Phoenix answers an unclean close by
//     scheduling a retry, 10 ms later on the first try. With the 1.8.5
//     client a wake inside those 10 ms ended on LongPoll: the leftover timer
//     tore down the websocket Phoenix had just started (measured 5 of 5).
//     Since 1.8.19 the client cancels that timer itself (its visibility
//     handler resets it, and every transportConnect clears it), so nothing
//     is done about it here; reconnect_now_phoenix_wake.test.js and the
//     contract test fail if the client stops doing so.
//   * `resume` and `online` do nothing while the page is hidden; the
//     `visibilitychange` that follows does the work.
//   * `resume` or `online` can reach the page in an EARLIER task than the
//     `visibilitychange` of the same wake (the app shell sends `resume` by a
//     script call of its own) and find the page already reported visible.
//     Acting then is the measured fault again: Phoenix's handler comes later
//     and tears the new websocket down. So this module keeps a NOTE of the
//     last `visibilitychange` it received, hidden or visible. Page visible
//     but the note still hidden: the `visibilitychange` is on its way, do
//     nothing, it will do the work. Note visible: act at once, so `online`
//     with no wake costs nothing. At install the note is what the page
//     reports: a page that loads visible has received no event yet and
//     counts as visible. Safety net: if no `visibilitychange` has come
//     VISIBILITY_NET_MS after such an event, look anyway. `onNet` is told
//     each time the net was needed (the wake timing readout shows it).
//
// A SOCKET THAT SAYS OPEN AT THE WAKE (task 01a2ab9f stage 4). After a network
// path change the old conn is dead but still reports open (measured 3 of 3),
// and nothing reconnects until Phoenix's heartbeat gives up, 48 to 50 s
// later. This module does not judge that; ./wake_probe.js does, with one
// heartbeat and a deadline. The two meet at two points, so there is still
// one set of wake rules and one reconnect path:
//   * `onConnectedWake(reason)` is called by the look of a wake that finds
//     the socket connected (and not opened within the last `minGapMs`: a
//     connection that young has just proved itself). The probe starts there,
//     so it inherits every rule above: one look per burst, nothing while
//     hidden, Phoenix first.
//   * `dropDead(reason, conn)` drops a conn the probe found silent and
//     connects again, with the same gates and the same steps as `attempt`.
//     Three things come first, because this conn never reported a close:
//       1. Phoenix's heartbeat timers are stopped and the pending heartbeat
//          is forgotten. An old timeout timer firing while the new
//          connection is opening would tear the NEW one down.
//       2. The conn is detached (handlers off, closed, `conn` null), as for
//          any attempt.
//       3. The channels are told about the error, so they rejoin on the new
//          open. Without this they stay "joined" to a conn that is gone and
//          the page is attached to nothing. It is done AFTER the conn is
//          detached, not before as Phoenix's own heartbeat timeout does:
//          LiveView reads a channel error on a socket that still says
//          connected as a crashed view on the server (errorKind "server"),
//          which the reconnect indicator counts as a failed retry. With the
//          conn detached it is a plain client-side loss, counted once.
//     Nothing is closed through Phoenix's own handlers (a close with code
//     1000 through them reaches LiveView's reload path).
//
// A PAGE LEFT ON LONGPOLL AT THE WAKE (extension of stage 2). The return
// above needs a socket that is NOT connected and a fallback Phoenix has not
// remembered. A page connected on LongPoll never got its turn (measured: 0
// of 25 back on the websocket at the next wake), and a remembered fallback
// lasted the whole browser session. ./websocket_return.js tests, with a
// separate small websocket, whether websockets work by now. It meets this
// module at three points:
//   * `onLongPollWake(reason)` is called at the end of a wake's look when
//     the page is on LongPoll after it, connected or not.
//   * `onLongPollOpen()` is called when a LongPoll connection opens (the
//     one try while visible starts from there).
//   * `forgetFallback()` removes Phoenix's remembered fallback. Called only
//     after a test that passed.
//   * `returnToWebSocket(reason)` drops the poll and connects on the
//     websocket: the conn is detached as for any attempt, the channels are
//     told (so they rejoin on the new open), the transport is replaced.
//     Not while hidden, not after a deliberate disconnect, not while
//     `isHeld()`.
//
// DO NOT FALL OFF WHILE THE SERVER RESTARTS (extension of stage 2). A server
// restart closes the websocket (code 1012); Phoenix retries about 10 ms
// later, the server is still down, and that one refused websocket moved the
// page to LongPoll for good (measured: page visible, 5 of 5, and LongPoll
// cannot work either while the server is down). So: while the websocket has
// already worked on this page, the fallback is not remembered (the rule of
// the return above) and LongPoll has NOT OPENED since, every further retry
// starts with the websocket again. Phoenix's `connect` is wrapped: when it
// is about to start such a retry on LongPoll, the transport is put back to
// the websocket first, so the retry goes through Phoenix's own
// connect-with-fallback: websocket, and LongPoll right after if that fails.
//   * A network that really blocks websockets still ends on LongPoll: the
//     poll opens there at the first fallback, and from then on this rule is
//     off until a websocket has opened again.
//   * A POLL THAT BREAKS IS RETRIED. With the 1.8.5 client a poll made by
//     the fallback, right after a failed websocket, has its close handler
//     switched off by that websocket's own late close (onConnClose blanks
//     the handler of whatever conn the socket has by then). When such a poll
//     opens and later breaks, nothing retried: measured 2 of 10 restarts,
//     where the dying server still answered one poll, and the page stayed
//     disconnected until its next wake. The error still arrives, so on an
//     error while on LongPoll the retry timer is scheduled if the socket is
//     not connected a moment later. Where Phoenix has scheduled it too this
//     only sets the same timer again. The 1.8.19 client does not have the
//     fault; there this is a second belt.
//   * RIGHT AFTER A DROP, ONLY THE WEBSOCKET. A server that is going down
//     can still answer one more poll after it has closed the websockets
//     (measured: 4 of 18 restarts). LongPoll then opened against a server
//     about to disappear, and the page ended on LongPoll or was reloaded by
//     LiveView 30 s later. So for WEBSOCKET_ONLY_MS (15 s) after a
//     websocket that had worked here was closed without the page asking for
//     it, with any close code, every connect is made without the fallback:
//     `longPollFallbackMs` is null for it, so Phoenix goes straight to the
//     transport, with its own pauses between the tries, and the fallback
//     timer of the attempt before is stopped (cancelFallback), which could
//     otherwise still go off if a websocket broke before its first ping
//     came back. "Had worked": it was open and had passed its health check.
//     "Without the page asking": `closeWasClean` is false at the close; a
//     disconnect() by LiveView or by Phoenix's own pagehide handler sets it
//     first. Refused retries inside the 15 s do not start them again. After
//     them everything below holds as before. If a websocket is still being
//     made when they end (a network that swallows it without a word),
//     Phoenix's retry is scheduled, so the next try has the fallback: such
//     a network costs up to 15 s more than before.
//   * MORE PATIENCE ONCE A WEBSOCKET HAS WORKED. The fallback threshold of
//     app.js (longPollFallbackMs, 2.5 s) is the time for a page that does
//     not know yet whether websockets work at all. A server that has just
//     come back can take longer than that for its first ping (measured: 4
//     of 28 restarts), and Phoenix then closed the open websocket with 1000,
//     which LiveView answers by reloading the page. So at every connect the
//     threshold is PATIENT_FALLBACK_MS (10 s) if the websocket has passed
//     its health check on this page, and the configured value otherwise.
//     Phoenix reads the field anew at each connect. A websocket that is
//     refused still falls back at once; one that is silently swallowed now
//     takes 10 s to fall back on such a page.
//   * Phoenix's backoff is kept. Its replaceTransport resets the retry
//     timer's count, which would make each of these retries the "first" one
//     (10 ms); the count is put back around it for as long as such a retry
//     is under way.

export const MIN_GAP_MS = 1000
export const FRESH_OPEN_MS = 1000
// The safety net for a `visibilitychange` that never comes (see the note
// above). Adjustable (`visibilityNetMs`).
export const VISIBILITY_NET_MS = 1000
// The fallback threshold for a page whose websocket has already worked.
export const PATIENT_FALLBACK_MS = 10_000
// After a drop, this long only the websocket is tried.
export const WEBSOCKET_ONLY_MS = 15_000

export function installReconnectNow({
  socket = () => null,
  win = window,
  doc = document,
  now = () => Date.now(),
  isHeld = () => false,
  minGapMs = MIN_GAP_MS,
  freshOpenMs = FRESH_OPEN_MS,
  visibilityNetMs = VISIBILITY_NET_MS,
  webSocketOnlyMs = WEBSOCKET_ONLY_MS,
  WebSocketClass = typeof WebSocket === "undefined" ? null : WebSocket,
  defer = (fn, ms) => setTimeout(fn, ms),
  onNet = () => {},
  onConnectedWake = () => {},
  onDeadDrop = () => {},
  onLongPollWake = () => {},
  onLongPollOpen = () => {},
} = {}) {
  let lastAttempt = -Infinity
  let openStartedAt = -Infinity
  let stamped = null
  // The wake being handled: when its first event came, and why.
  let wake = null
  let lookQueued = false
  // The note: the last `visibilitychange` received said visible. Before the
  // first one it is what the page reports.
  let notedVisible = doc.visibilityState !== "hidden"
  let netQueued = false
  // LongPoll has opened since the last websocket did (see DO NOT FALL OFF).
  let longPollOpened = false
  // A retry this module started on the websocket is under way.
  let webSocketRetry = false
  // A websocket is open; and when one that was open was last dropped.
  let webSocketOpen = false
  let droppedAt = -Infinity
  let onlyEndQueued = false

  // Stamp every transport open Phoenix starts (its own backoff retries
  // included), so "connecting" can be told apart from a stuck retry loop and
  // a look can tell that a new connection has been started. Phoenix's
  // teardown is wrapped for the retry rule above.
  function stamp(s) {
    if (!s || stamped === s || typeof s.transportConnect !== "function") return
    stamped = s
    const original = s.transportConnect
    s.transportConnect = function stampedTransportConnect(...args) {
      openStartedAt = now()
      return original.apply(this, args)
    }
    stampRetries(s)
    if (typeof s.teardown !== "function") return
    const originalTeardown = s.teardown
    s.teardown = function guardedTeardown(callback, ...rest) {
      const old = this.conn
      if (!old) return originalTeardown.call(this, callback, ...rest)
      const ended = () => {
        const newer = this.conn
        const state = newer && newer !== old && !onLongPoll(this) ? this.connectionState() : null
        const alive = state === "connecting" || state === "open"
        if (callback) callback()
        // The old teardown's callback may have scheduled a backoff retry,
        // which would tear `newer` down.
        if (alive && this.conn === newer && this.reconnectTimer) this.reconnectTimer.reset()
      }
      return originalTeardown.call(this, ended, ...rest)
    }
  }

  // Phoenix's connect and replaceTransport, wrapped for DO NOT FALL OFF
  // WHILE THE SERVER RESTARTS. PHOENIX INTERNALS: the retry timer's field
  // `tries`, pinned in the contract test.
  function stampRetries(s) {
    if (typeof s.connect !== "function" || typeof s.replaceTransport !== "function" || typeof s.onOpen !== "function") return
    if (typeof s.onClose === "function") {
      s.onClose(() => {
        if (webSocketOpen && !s.closeWasClean) droppedAt = now()
        webSocketOpen = false
      })
    }
    // The end of the websocket-only time: a websocket still being made by
    // then is handed to Phoenix's retry. One that opens before that retry
    // is due cancels it by opening (Phoenix resets the timer at an open).
    const onlyEnd = () => {
      onlyEndQueued = false
      if (s.connectionState() !== "connecting") return
      if (s.reconnectTimer && typeof s.reconnectTimer.scheduleTimeout === "function") s.reconnectTimer.scheduleTimeout()
    }
    s.onOpen(() => {
      longPollOpened = onLongPoll(s)
      webSocketOpen = !longPollOpened
      webSocketRetry = false
      if (!longPollOpened) return
      try {
        onLongPollOpen()
      } catch (_e) {}
    })
    if (typeof s.onError === "function") {
      s.onError(() => {
        if (!onLongPoll(s)) return
        defer(() => {
          const timer = s.reconnectTimer
          if (!onLongPoll(s) || s.closeWasClean || s.isConnected() || !timer || typeof timer.scheduleTimeout !== "function") return
          timer.scheduleTimeout()
        }, 0)
      })
    }
    const originalReplace = s.replaceTransport
    s.replaceTransport = function replaceTransportKeepingBackoff(...args) {
      const timer = this.reconnectTimer
      const tries = webSocketRetry && timer ? timer.tries : null
      const result = originalReplace.apply(this, args)
      if (tries !== null) timer.tries = tries
      return result
    }
    const configuredFallbackMs = s.longPollFallbackMs
    const originalConnect = s.connect
    s.connect = function connectWebSocketFirst(...args) {
      if (this.primaryPassedHealthCheck && now() - droppedAt < webSocketOnlyMs) {
        if (typeof this.cancelFallback === "function") this.cancelFallback()
        this.longPollFallbackMs = null
        if (!onlyEndQueued) {
          onlyEndQueued = true
          defer(onlyEnd, droppedAt + webSocketOnlyMs - now())
        }
        return originalConnect.apply(this, args)
      }
      this.longPollFallbackMs = this.primaryPassedHealthCheck ? PATIENT_FALLBACK_MS : configuredFallbackMs
      if (!this.conn && !longPollOpened && shouldGoBackToWebSocket(this)) {
        webSocketRetry = true
        this.replaceTransport(WebSocketClass)
      }
      return originalConnect.apply(this, args)
    }
  }

  const hidden = () => doc.visibilityState === "hidden"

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
    s.connection = null
  }

  // The return from LongPoll to the websocket (see LONGPOLL above).
  const shouldGoBackToWebSocket = (s) =>
    onLongPoll(s) && s.primaryPassedHealthCheck && !fallbackMemorized(s) && typeof s.replaceTransport === "function"

  // `since`: when the wake being looked at began. A connection started at or
  // after it is Phoenix's own answer to the same wake.
  function attempt(reason, since = Infinity) {
    const s = getSocket()
    if (!s) return false
    if (typeof s.isConnected === "function" && s.isConnected()) return false
    const longPoll = onLongPoll(s)
    const backToWebSocket = shouldGoBackToWebSocket(s)
    const connecting = typeof s.connectionState === "function" && s.connectionState() === "connecting"
    if (connecting && !longPoll && now() - openStartedAt < freshOpenMs) return false
    if (openStartedAt >= since && !backToWebSocket) return false
    if (s.closeWasClean) return false
    if (isHeld()) return false
    const t = now()
    if (t - lastAttempt < minGapMs) return false
    lastAttempt = t
    if (s.reconnectTimer && typeof s.reconnectTimer.reset === "function") s.reconnectTimer.reset()
    abandon(s)
    if (backToWebSocket) s.replaceTransport(WebSocketClass)
    s.connect()
    return reason || true
  }

  // Drop a conn that still says open but is dead, and connect again (see A
  // SOCKET THAT SAYS OPEN AT THE WAKE). `expected`: the conn that was found
  // silent; if the socket has another one by now, nothing is done.
  function dropDead(reason, expected) {
    const s = getSocket()
    if (!s || !s.conn) return false
    if (expected && s.conn !== expected) return false
    if (s.closeWasClean) return false
    if (isHeld()) return false
    // PHOENIX INTERNALS, used at this one place and pinned in
    // test/lib/reconnect_now_phoenix_contract.test.js:
    //   * Socket#clearHeartbeats: stops the next-heartbeat timer and the
    //     pending heartbeat's timeout timer.
    //   * the field pendingHeartbeatRef: set to null, so a timeout that
    //     still fires does nothing.
    //   * Socket#triggerChanError: errors every joined channel, so each
    //     rejoins on the next open.
    // If one is missing nothing is dropped: Phoenix's own heartbeat timeout
    // still notices the dead conn, later.
    //
    // WHEN THE PHOENIX CLIENT IS UPDATED: all three still exist in newer
    // clients but work differently there (channels are tied to a connection
    // object), and the "missing, so do nothing" check above cannot notice a
    // change of meaning. So every test of the probe
    // (test/lib/wake_probe_phoenix.test.js, test/lib/wake_probe.test.js) and
    // the contract test must be run again against the newer client, and this
    // function read by hand, before that update is merged with this code.
    if (typeof s.clearHeartbeats !== "function" || typeof s.triggerChanError !== "function") return false
    if (!("pendingHeartbeatRef" in s)) return false
    const backToWebSocket = shouldGoBackToWebSocket(s)
    lastAttempt = now()
    if (s.reconnectTimer && typeof s.reconnectTimer.reset === "function") s.reconnectTimer.reset()
    s.clearHeartbeats()
    s.pendingHeartbeatRef = null
    abandon(s)
    try {
      onDeadDrop(reason)
    } catch (_e) {}
    s.triggerChanError()
    if (backToWebSocket) s.replaceTransport(WebSocketClass)
    s.connect()
    return reason || true
  }

  // PHOENIX INTERNALS: the field `sessionStore` and the key Phoenix's
  // connectWithFallback writes, both pinned in the contract test.
  function forgetFallback() {
    const s = getSocket()
    try {
      if (s && s.sessionStore && typeof s.sessionStore.removeItem === "function") s.sessionStore.removeItem("phx:fallback:LongPoll")
    } catch (_e) {}
  }

  // Leave LongPoll for the websocket (see A PAGE LEFT ON LONGPOLL AT THE
  // WAKE). Phoenix's replaceTransport cancels the retry and fallback timers.
  function returnToWebSocket(reason) {
    const s = getSocket()
    if (!s || !onLongPoll(s)) return false
    if (hidden()) return false
    if (s.closeWasClean) return false
    if (isHeld()) return false
    if (typeof s.replaceTransport !== "function" || typeof s.triggerChanError !== "function") return false
    abandon(s)
    s.triggerChanError()
    s.replaceTransport(WebSocketClass)
    s.connect()
    return reason || true
  }

  function longPollWake(s, reason) {
    if (!s || !onLongPoll(s)) return
    try {
      onLongPollWake(reason)
    } catch (_e) {}
  }

  // The look after a wake: Phoenix's own handler has run by now.
  function look() {
    lookQueued = false
    if (!wake) return false
    if (hidden()) {
      wake = null
      return false
    }
    const {reason, at} = wake
    wake = null
    const s = getSocket()
    if (s && typeof s.isConnected === "function" && s.isConnected()) {
      // Says open. A connection started within the last `minGapMs` has just
      // proved itself; any other may be dead (wake_probe.js finds out).
      if (now() - openStartedAt >= minGapMs) {
        try {
          onConnectedWake(reason)
        } catch (_e) {}
      }
      longPollWake(s, reason)
      return false
    }
    const attempted = attempt(reason, at)
    longPollWake(s, reason)
    return attempted
  }

  function woke(reason) {
    if (hidden()) return
    getSocket() // a socket made since install is stamped before Phoenix connects it
    if (!wake) wake = {reason, at: now()}
    if (!notedVisible) {
      // Visible, but the note says hidden: the `visibilitychange` is on its
      // way and will do the work. Only the safety net is set.
      if (netQueued) return
      netQueued = true
      defer(() => {
        netQueued = false
        // Needed only if the wake is still waiting for its visibilitychange.
        if (wake && !notedVisible && !hidden()) {
          try {
            onNet()
          } catch (_e) {}
        }
        look()
      }, visibilityNetMs)
      return
    }
    if (lookQueued) return
    lookQueued = true
    defer(look, 0)
  }

  const onOnline = () => woke("online")
  const onResume = () => woke("resume")
  // No `pageshow` listener: on a bfcache restore (a persisted pageshow)
  // LiveView 1.1 reloads the page itself (live_socket.js bindTopLevelEvents)
  // before this code could do anything useful.
  const onVisibility = () => {
    notedVisible = !hidden()
    woke("visible")
  }

  getSocket() // stamp Phoenix's own opens from the start
  win.addEventListener("online", onOnline)
  doc.addEventListener("resume", onResume)
  doc.addEventListener("visibilitychange", onVisibility)

  return {
    attempt,
    dropDead,
    forgetFallback,
    returnToWebSocket,
    dispose() {
      win.removeEventListener("online", onOnline)
      doc.removeEventListener("resume", onResume)
      doc.removeEventListener("visibilitychange", onVisibility)
    },
  }
}
