// Wake probe: one quick heartbeat when the socket claims to be open (task
// 01a2ab9f stage 4).
//
// WHY. After a network path change (wifi to mobile data, a new address) the
// old connection is dead but the socket still reports open: measured 3 of 3,
// and nothing reconnected until Phoenix's own heartbeat gave up, 48 to 50 s
// after the wake. ./reconnect_now.js only acts on a socket that is NOT
// connected, so it never saw this case.
//
// WHAT IT DOES. `probe(reason)` is called by reconnect_now's look of a wake
// that found the socket connected (its `onConnectedWake` option), so the wake
// rules are reconnect_now's and are not repeated here: one look per burst of
// `visibilitychange`, `resume` and `online`, nothing while hidden, Phoenix's
// own handler first. The probe sends ONE heartbeat with a ref of its own and
// waits `deadlineMs`:
//   * The REPLY TO THIS HEARTBEAT means alive: do nothing. No rejoin, no
//     mount, no notice; the only cost is one small message.
//   * Any OTHER message only extends the wait: the deadline starts again
//     from that message. It is not proof of life, because after a wake
//     messages can still be delivered that had arrived before the network
//     changed; read as "alive" they would leave a dead connection in place
//     for Phoenix's 48 to 50 s. But a slow connection that is busy
//     delivering a large page keeps sending, so it is not dropped while it
//     does: only a full deadline without any message at all drops.
//   * The wait has a cap (WAKE_PROBE_CAP_MS, option `capMs`, 10 s from the
//     heartbeat). Past it the probe GIVES UP WITHOUT DROPPING and does
//     nothing more: Phoenix's own heartbeat timeout remains the backstop,
//     as before this module existed.
//   * When the deadline comes, one more short turn is allowed
//     (WAKE_PROBE_GRACE_MS, 50 ms) with the listener still on: on a busy
//     page the timer and the reply can both be waiting, and the timer may
//     run first.
//   * Silence means the connection is dead. It is handed to `drop(reason,
//     conn)`, which is reconnect_now's `dropDead`: the same gates and the
//     same connect as any other attempt. There is no second reconnect path
//     here, and this file touches no Phoenix internals: it uses
//     Socket#isConnected, makeRef, push, onMessage, off and reads `conn`
//     only to tell "the same connection" from "another one by now".
//
// Phoenix's regular heartbeat is not touched while the socket is alive: the
// probe's ref is its own, so its reply is not the pending heartbeat's.
//
// THE DEADLINE (WAKE_PROBE_DEADLINE_MS, option `deadlineMs`). 1500 ms. The
// numbers it rests on, all measured on a LAN, none on a phone: a ping at the
// wake took 9 to 79 ms on a healthy websocket in desktop Chrome, 31 to 150 ms
// in a phone browser in the simulator, and 97 to 296 ms on long polling. The
// slowest is a fifth of the deadline. A needless drop costs a full rejoin of
// the page (a join reply of about 231,000 characters), a late drop costs a
// little waiting, so when a real phone's numbers come near 1500 the deadline
// is to be raised, not kept.
//
// THE BACKGROUND. Timers stand still while the page is hidden or frozen. A
// deadline that fires late after the next wake says nothing about the
// connection. So:
//   * When the page becomes hidden, the probe in flight is cancelled. The
//     next wake probes again.
//   * When the deadline fires, the clock is read. If it fired more than
//     `lateMs` after it was due, the page was not running (frozen, or the
//     main thread was busy and could not have delivered a reply either): the
//     probe is sent again and nothing is dropped. At most `maxAgain` times in
//     a row; after that it gives up without dropping, and Phoenix's own
//     heartbeat timeout is what is left. Each probe sent has its own cap.
//
// IT SKIPS: while hidden; while `navigator.onLine` is false; while a probe is
// in flight; within `minGapMs` of its last answered heartbeat (the second event of one
// wake, a moment after the first was answered); while `isHeld()` (reload_guard
// holding a reload for a busy upload); and while `isBusy()`, any upload at
// all: a slow but living connection dropped in the middle of an upload could
// break an upload that survives today. The last three are read again at the
// deadline, so an upload that began during the probe is not dropped either.
//
// `onResult(what, info)` reports every step ("sent", "alive", "dropped",
// "again", "cancelled", "skipped", "moot", "gave_up", "refused") for a
// readout or a log. It never changes what the probe does.

export const WAKE_PROBE_DEADLINE_MS = 1500
// One more turn before a drop, with the listener still on.
export const WAKE_PROBE_GRACE_MS = 50
// The longest one probe waits in all, however many messages extend it. Past
// it: give up without dropping (Phoenix's own heartbeat is the backstop).
export const WAKE_PROBE_CAP_MS = 10000
// How late the deadline timer may fire and still be believed.
export const WAKE_PROBE_LATE_MS = 250
export const WAKE_PROBE_MIN_GAP_MS = 1000
export const WAKE_PROBE_MAX_AGAIN = 3

export function createWakeProbe({
  socket = () => null,
  drop = () => false,
  doc = document,
  nav = typeof navigator === "undefined" ? null : navigator,
  now = () => Date.now(),
  defer = (fn, ms) => setTimeout(fn, ms),
  cancelDeferred = (id) => clearTimeout(id),
  isHeld = () => false,
  isBusy = () => false,
  deadlineMs = WAKE_PROBE_DEADLINE_MS,
  graceMs = WAKE_PROBE_GRACE_MS,
  capMs = WAKE_PROBE_CAP_MS,
  lateMs = WAKE_PROBE_LATE_MS,
  minGapMs = WAKE_PROBE_MIN_GAP_MS,
  maxAgain = WAKE_PROBE_MAX_AGAIN,
  onResult = () => {},
} = {}) {
  // The probe in flight: {s, conn, ref, startedAt, dueAt, graced, reason,
  // again, timer, msgRef}.
  let flight = null
  let lastAliveAt = -Infinity

  const hidden = () => doc.visibilityState === "hidden"
  const offline = () => !!nav && nav.onLine === false

  function report(what, info = {}) {
    try {
      onResult(what, info)
    } catch (_e) {}
  }

  // Why no probe may start, or no drop may follow, right now.
  function blocked() {
    if (hidden()) return "hidden"
    if (offline()) return "offline"
    if (isHeld()) return "held"
    if (isBusy()) return "upload"
    return null
  }

  function end(f) {
    cancelDeferred(f.timer)
    f.s.off([f.msgRef])
    flight = null
  }

  // (Re)start the wait: `ms` from now.
  function arm(f, ms, graced) {
    cancelDeferred(f.timer)
    f.graced = graced
    f.dueAt = now() + ms
    f.timer = defer(() => due(f), ms)
  }

  function start(s, reason, again) {
    const f = {s, conn: s.conn, ref: s.makeRef(), startedAt: now(), reason, again}
    f.msgRef = s.onMessage((msg) => heard(f, msg))
    flight = f
    arm(f, deadlineMs, false)
    s.push({topic: "phoenix", event: "heartbeat", payload: {}, ref: f.ref})
    report("sent", {reason, again})
  }

  function heard(f, msg) {
    if (flight !== f) return
    // The reply to this probe's own heartbeat: alive.
    if (msg && msg.ref === f.ref && msg.topic === "phoenix") {
      end(f)
      lastAliveAt = now()
      return report("alive", {reason: f.reason, ms: lastAliveAt - f.startedAt})
    }
    // Anything else may be old. It only extends the wait, up to the cap.
    if (now() - f.startedAt >= capMs) {
      end(f)
      return report("gave_up", {reason: f.reason, why: "cap"})
    }
    arm(f, deadlineMs, false)
  }

  function due(f) {
    if (flight !== f) return
    const {s, reason} = f
    // Another conn by now, or this one has reported its close: somebody else
    // is already dealing with it.
    if (s.conn !== f.conn || !s.isConnected()) {
      end(f)
      return report("moot", {reason})
    }
    const why = blocked()
    if (why) {
      end(f)
      return report(why === "hidden" ? "cancelled" : "skipped", {reason, why})
    }
    const late = now() - f.dueAt
    if (late > lateMs) {
      // The timer was held: this silence says nothing about the connection.
      end(f)
      if (f.again >= maxAgain) return report("gave_up", {reason, why: "late", late})
      report("again", {reason, late})
      return start(s, reason, f.again + 1)
    }
    if (now() - f.startedAt >= capMs) {
      end(f)
      return report("gave_up", {reason, why: "cap"})
    }
    // One more short turn with the listener on: a reply that was waiting
    // behind this timer is delivered in it.
    if (!f.graced) return arm(f, graceMs, true)
    end(f)
    const dropped = drop(reason, f.conn)
    report(dropped ? "dropped" : "refused", {reason})
  }

  function probe(reason) {
    const s = typeof socket === "function" ? socket() : socket
    if (!s) return false
    let why = flight ? "in_flight" : blocked()
    if (!why && !s.isConnected()) why = "not_connected"
    if (!why && now() - lastAliveAt < minGapMs) why = "recent"
    if (why) {
      report("skipped", {reason, why})
      return false
    }
    start(s, reason, 0)
    return true
  }

  // Back to the background: timers stand still there.
  const onVisibility = () => {
    if (!flight || !hidden()) return
    const {reason} = flight
    end(flight)
    report("cancelled", {reason, why: "hidden"})
  }
  doc.addEventListener("visibilitychange", onVisibility)

  return {
    probe,
    inFlight: () => flight !== null,
    dispose() {
      if (flight) end(flight)
      doc.removeEventListener("visibilitychange", onVisibility)
    },
  }
}
