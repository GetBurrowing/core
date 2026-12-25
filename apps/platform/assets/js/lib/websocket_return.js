// The way back from LongPoll to the websocket (task 01a2ab9f, extension of
// stage 2).
//
// WHY. app.js sets longPollFallbackMs, so Phoenix moves a page to LongPoll as
// soon as one websocket try fails or is slow. Measured: a page that was on
// LongPoll and connected stayed there at the next wake, 0 of 25, because
// ./reconnect_now.js only acts on a socket that is NOT connected and a
// LongPoll connection counts as connected. A server restart puts every open
// page there (the first retry is refused while the server is down). And if
// the websocket never worked on the page, Phoenix remembers the fallback for
// the whole browser session (`phx:fallback:LongPoll`), so not even a reload
// brings the websocket back.
//
// WHAT IT DOES. `wake(reason)` is called by reconnect_now's look of a wake
// that leaves the page on LongPoll (its `onLongPollWake` option), so the wake
// rules are reconnect_now's: one look per burst of `visibilitychange`,
// `resume` and `online`, nothing while hidden, Phoenix's own handler first.
//   * THE TEST. A separate, small websocket to the same endpoint: open, one
//     heartbeat, its reply, close. The running connection is not touched and
//     Phoenix is told nothing, so a network that really blocks websockets
//     stays on LongPoll undisturbed, whatever the test's result.
//   * The whole test has `testMs` (2000 ms), less than app.js's
//     longPollFallbackMs: a websocket slower than that would only be sent
//     back to LongPoll by Phoenix after the switch.
//   * ONLY WHEN IT SUCCEEDS: the remembered fallback is cleared (it has been
//     disproved), and `switchBack(reason)` is called once, which is
//     reconnect_now's `returnToWebSocket`: the poll is dropped, the channels
//     rejoin on a websocket. The page sees one rejoin.
//   * IF IT FAILS (refused, closed, no reply in time): nothing else happens.
//     The next test is at a wake at least `firstPauseMs` (one minute) later,
//     then two, four, eight minutes, and from then on `maxPauseMs` (15
//     minutes).
//   * A SWITCH THAT DID NOT HOLD (the page is on LongPoll again within
//     `firstPauseMs` of it) counts as a failed test from the moment of the
//     switch, so it cannot repeat at every wake. One that held longer starts
//     the pauses from the beginning.
//
// NOT while the page is hidden; not while `navigator.onLine` is false; not
// while a test is running; not while `isHeld()` (reload_guard is holding a
// reload), `isBusy()` (any upload) or `isSending(socket)` (a push still waits
// for its reply: a message on its way would be lost with the poll). These
// are read before the test and again before the switch; a switch refused for
// one of them is not a failure, the next wake simply tests again.
//
// ONE TRY WHILE VISIBLE. A page can still end on LongPoll with nobody waking
// it (measured: 1 of 10 server restarts, when the poll got through a moment
// before the websocket could). `opened()` is called when a LongPoll
// connection opens (reconnect_now's `onLongPollOpen`). It arms ONE test,
// `visibleAfterMs` later: 3 to 8 seconds, random, so that the pages of one
// restart do not all come at once.
//   * A rejoin can close open panels, and that must not happen in the middle
//     of work. So if the person has typed, clicked or tapped since the poll
//     opened, the test waits until `idleMs` (60 seconds) have passed without
//     any input. Input while the test runs: no switch, and the same wait.
//   * A pause after a failed test holds for it too: the try is made when
//     the pause ends. (Measured: the dying server of a restart answered one
//     more poll, the try of THAT opening failed against the dead server, and
//     its pause swallowed the try of the opening that counted.)
//   * Everything else is as for a wake: the same gates, the same pauses
//     after a failure, one switch. If the page is hidden when the time
//     comes, or goes to the background before, the try is dropped: the next
//     wake tests.
//
// THE BACKGROUND. Timers stand still while the page is hidden, so a test
// under way when the page goes to the background is cancelled, without
// counting as a failure. The next wake tests again.
//
// THE TEST'S ADDRESS is the socket's endpoint with one parameter, `vsn`, the
// protocol version: it selects the serializer on the server, so the
// heartbeat frame and its reply have the format `encode` and `decode` here
// use. Nothing else is sent. The socket's `params` function is NOT called:
// the test joins no channel and needs no session, so it needs no CSRF token,
// and whatever a page adds to the real connection's parameters (a
// connection counter's `pc_` marks, for one) must not make this small
// connection look like a real one in the server's logs. It does not send an
// `authToken` protocol either; app.js sets none.
//
// `onResult(what, info)` reports every step ("testing", "works", "switched",
// "refused", "not_switched", "failed", "cancelled", "skipped") for a
// readout or a log. It never changes what happens.

export const WS_RETURN_TEST_MS = 2000
export const WS_RETURN_FIRST_PAUSE_MS = 60_000
export const WS_RETURN_MAX_PAUSE_MS = 15 * 60_000
// The one try while visible: this long after LongPoll opened, at random.
export const WS_RETURN_VISIBLE_AFTER_MS = [3000, 8000]
// After input, this long without any before that try.
export const WS_RETURN_IDLE_MS = 60_000
const INPUT_EVENTS = ["keydown", "pointerdown", "touchstart"]

// A push that still waits for its reply. Phoenix keeps a `chan_reply_<ref>`
// binding on the channel exactly that long (Push#startTimeout adds it, the
// reply or the timeout removes it); pinned in
// test/lib/reconnect_now_phoenix_contract.test.js.
export function pushInFlight(s) {
  return (s.channels || []).some((channel) =>
    (channel.bindings || []).some((b) => typeof b.event === "string" && b.event.startsWith("chan_reply_")),
  )
}

// The address of the test: the socket's endpoint and `vsn`, nothing from
// `params` (see THE TEST'S ADDRESS).
export function testAddress(s, base = typeof location === "undefined" ? undefined : location.href) {
  const url = new URL(s.endPoint, base)
  url.protocol = url.protocol.replace(/^http/, "ws")
  url.searchParams.set("vsn", s.vsn)
  return url.toString()
}

export function createWebSocketReturn({
  socket = () => null,
  switchBack = () => false,
  forgetFallback = () => {},
  doc = document,
  nav = typeof navigator === "undefined" ? null : navigator,
  now = () => Date.now(),
  defer = (fn, ms) => setTimeout(fn, ms),
  cancelDeferred = (id) => clearTimeout(id),
  WebSocketClass = typeof WebSocket === "undefined" ? null : WebSocket,
  isHeld = () => false,
  isBusy = () => false,
  isSending = pushInFlight,
  testMs = WS_RETURN_TEST_MS,
  firstPauseMs = WS_RETURN_FIRST_PAUSE_MS,
  maxPauseMs = WS_RETURN_MAX_PAUSE_MS,
  visibleAfterMs = WS_RETURN_VISIBLE_AFTER_MS,
  idleMs = WS_RETURN_IDLE_MS,
  random = () => Math.random(),
  onResult = () => {},
} = {}) {
  // The test under way: {s, ws, ref, reason, startedAt, timer}.
  let flight = null
  let failures = 0
  let notBefore = -Infinity
  let switchedAt = null
  let refs = 0
  // The try while visible that is waiting: {openedAt, timer}.
  let armed = null
  let lastInputAt = -Infinity

  const hidden = () => doc.visibilityState === "hidden"
  const offline = () => !!nav && nav.onLine === false
  const pause = (n) => Math.min(firstPauseMs * 2 ** (n - 1), maxPauseMs)

  function report(what, info = {}) {
    try {
      onResult(what, info)
    } catch (_e) {}
  }

  // Why no test may start, or no switch may follow, right now.
  function blocked(s) {
    if (hidden()) return "hidden"
    if (offline()) return "offline"
    if (isHeld()) return "held"
    if (isBusy()) return "upload"
    if (isSending(s)) return "sending"
    return null
  }

  function failed(why, from) {
    failures += 1
    notBefore = from + pause(failures)
    report("failed", {why, failures, pause_ms: pause(failures)})
  }

  // The verdict on the last switch, read at the next wake on LongPoll.
  function settle() {
    if (switchedAt === null) return
    const at = switchedAt
    switchedAt = null
    if (now() - at >= firstPauseMs) failures = 0
    else failed("fell_back", at)
  }

  // End the test socket without a word to anybody.
  function end(f) {
    flight = null
    cancelDeferred(f.timer)
    const {ws} = f
    ws.onopen = ws.onmessage = ws.onerror = ws.onclose = () => {}
    try {
      ws.close()
    } catch (_e) {}
  }

  function finish(f, ok, why) {
    if (flight !== f) return
    end(f)
    if (!ok) return failed(why, now())
    report("works", {reason: f.reason, ms: now() - f.startedAt})
    try {
      forgetFallback()
    } catch (_e) {}
    const {s} = f
    const why2 = blocked(s)
    if (why2) return report("not_switched", {reason: f.reason, why: why2})
    if (f.openedAt !== undefined && lastInputAt >= f.startedAt) {
      // The person started on something while the test ran.
      arm(f.openedAt, lastInputAt + idleMs - now())
      return report("not_switched", {reason: f.reason, why: "input"})
    }
    if (!switchBack(f.reason)) return report("refused", {reason: f.reason})
    switchedAt = now()
    report("switched", {reason: f.reason})
  }

  function start(s, reason, openedAt) {
    const f = {s, reason, openedAt, ref: `ws-return-${++refs}`, startedAt: now()}
    try {
      f.ws = new WebSocketClass(testAddress(s))
    } catch (_e) {
      return failed("error", now())
    }
    flight = f
    f.timer = defer(() => finish(f, false, "timeout"), testMs)
    f.ws.onopen = () => {
      s.encode({topic: "phoenix", event: "heartbeat", payload: {}, ref: f.ref, join_ref: null}, (data) => f.ws.send(data))
    }
    f.ws.onmessage = (event) => {
      s.decode(event.data, (msg) => {
        if (msg && msg.ref === f.ref && msg.topic === "phoenix") finish(f, true)
      })
    }
    f.ws.onerror = () => finish(f, false, "error")
    f.ws.onclose = () => finish(f, false, "closed")
    report("testing", {reason})
  }

  function disarm() {
    if (armed) cancelDeferred(armed.timer)
    armed = null
  }

  function arm(openedAt, ms) {
    disarm()
    armed = {openedAt}
    armed.timer = defer(() => visibleTry(openedAt), ms)
  }

  // The time of the one try while visible has come.
  function visibleTry(openedAt) {
    armed = null
    if (lastInputAt >= openedAt && now() - lastInputAt < idleMs) return arm(openedAt, lastInputAt + idleMs - now())
    // A pause is running: the try waits for its end.
    if (now() < notBefore) return arm(openedAt, notBefore - now())
    wake("visible_page", openedAt)
  }

  // A LongPoll connection has opened.
  function opened() {
    if (!visibleAfterMs || hidden()) return
    const [min, max] = visibleAfterMs
    arm(now(), min + random() * (max - min))
  }

  function wake(reason, openedAt) {
    const s = typeof socket === "function" ? socket() : socket
    if (!s || !WebSocketClass) return false
    let why = null
    if (s.transport === WebSocketClass) why = "websocket"
    else if (flight) why = "in_flight"
    else {
      settle()
      why = blocked(s) || (now() < notBefore ? "waiting" : null)
    }
    if (why) {
      report("skipped", {reason, why})
      return false
    }
    start(s, reason, openedAt)
    return true
  }

  // Back to the background: timers stand still there.
  const onVisibility = () => {
    if (!hidden()) return
    disarm()
    if (!flight) return
    const {reason} = flight
    end(flight)
    report("cancelled", {reason, why: "hidden"})
  }
  doc.addEventListener("visibilitychange", onVisibility)
  const onInput = () => {
    lastInputAt = now()
  }
  for (const type of INPUT_EVENTS) doc.addEventListener(type, onInput, {capture: true, passive: true})

  return {
    wake: (reason) => wake(reason),
    opened,
    inFlight: () => flight !== null,
    dispose() {
      if (flight) end(flight)
      disarm()
      for (const type of INPUT_EVENTS) doc.removeEventListener(type, onInput, {capture: true})
      doc.removeEventListener("visibilitychange", onVisibility)
    },
  }
}
