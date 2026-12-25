// Wake timing recorder (task 01a2ab9f stage 1, "Back in the app faster").
//
// WHY. After a phone wake the app can sit for a while before it is live
// again. Where that wait goes (a socket that is dead but still says "open",
// the connect, the page rejoin, or a full page load) was read from code and
// never measured. This module measures it in the page itself, so the numbers
// can be read off a real phone.
//
// OFF BY DEFAULT. Nothing is listened to, stored or drawn unless the debug
// flag is on. The flag lives in ClientState under `debug` / `wake_timing`
// and is switched by opening any page with `?wake_timing=on` (or `=off`).
//
// NO CONTENT. A row holds times, counts of milliseconds and booleans, plus
// the names of the events that started it. It never holds message text, a
// space name, a URL or an id.
//
// WHAT ONE ROW IS. One wake: a `visibilitychange` to visible, a document
// `resume` (the iOS shell) or a window `online`. Events closer together than
// `burstMs` are one wake. For each wake:
//   bg_ms       how long the page had been hidden (null if it was not)
//   claimed     socket.isConnected() at the event
//   state       socket.connectionState() at the event
//   tr          transport at the event ("ws" or "lp"), tr_after once open
//   ping_ms     round trip of one socket.ping() sent at the event
//   closed_ms   when the socket's close was noticed, after the event
//   tries       every connect attempt after the event: when it started,
//               on which transport, how it ended (opened, error, closed,
//               replaced by the next attempt) and when
//   open_ms     when a NEW socket opened, after the event
//   join_start_ms / joined_ms   the page rejoin: phx:page-loading-start and
//               phx:page-loading-stop
//   notice      every change of the connection notice (#connection-status
//               data-state) with its time, so "how long did the notice stay
//               after the page was back" can be read off. The readout
//               says `notice=shown[...]` when the line and pill (or the red
//               toast) were on screen in this wake, `notice=quiet[...]` when
//               the loss stayed inside the quiet window and nothing showed
//   msg_ms      when the first new message row appeared in the timeline
//   reloaded    a fresh document load followed this wake
//   ord         the wake events of this row in the order they arrived, each
//               with its time after the first (task 01a2ab9f stage 2: does
//               `resume` come before or after `visibilitychange` on a phone?)
//               A `resume` or `online` entry also says whether the page
//               already reported visible when it came (`vis`): only then
//               does the case exist that reconnect_now's note was built for.
//   net         reconnect_now's safety net was needed for this wake: no
//               `visibilitychange` had come VISIBILITY_NET_MS after a
//               `resume` or `online`. reconnect_now reports it (netFired).
// A row keeps filling for `windowMs`, or until the next wake starts.
//
// The recorder (createWakeRecorder) is pure: the clock, the store and every
// signal are passed in. installWakeTiming is the thin glue to the page.

import ClientState from "../client_state.js"

export const NAMESPACE = "debug"
export const FLAG_KEY = "wake_timing"
export const ROWS_KEY = "wake_timing_rows"
export const BURST_MS = 1000
export const WINDOW_MS = 120000
export const MAX_ROWS = 30
export const MAX_TRIES = 12
export const MAX_NOTICE = 12
export const MAX_ORD = 8
export const READOUT_ID = "wake-timing-readout"

const round = (n) => Math.round(n)

export function createWakeRecorder({
  now = () => Date.now(),
  wall = () => Date.now(),
  load = () => [],
  save = () => {},
  burstMs = BURST_MS,
  windowMs = WINDOW_MS,
  maxRows = MAX_ROWS,
  onChange = () => {},
} = {}) {
  let rows = []
  try {
    const stored = load()
    if (Array.isArray(stored)) rows = stored.filter((r) => r && typeof r === "object").slice(-maxRows)
  } catch (_e) {
    rows = []
  }
  let current = null // the row still filling
  let startedAt = -Infinity // monotonic time of the current row's event
  let hiddenAt = null

  function commit() {
    if (rows.length > maxRows) rows = rows.slice(-maxRows)
    try {
      save(rows)
    } catch (_e) {}
    onChange(rows)
  }

  const open = () => (current && now() - startedAt <= windowMs ? current : null)

  // Set a time field once: the first time the thing happens after the wake.
  function mark(field) {
    const row = open()
    if (!row || row[field] != null) return false
    row[field] = round(now() - startedAt)
    commit()
    return true
  }

  return {
    hidden() {
      hiddenAt = now()
    },

    // A wake event. Returns the row when this event STARTED one (the caller
    // then sends the ping), or null when it joined the row of a burst.
    begin(trigger, {connected = false, state = "unknown", transport = "?", notice = null, visible = null} = {}) {
      const t = now()
      // One arrival. `vis`: document.visibilityState was "visible" when a
      // `resume` or `online` came.
      const arrival = (atMs) => {
        const entry = {ev: String(trigger), at_ms: atMs}
        if (trigger !== "visible" && typeof visible === "boolean") entry.vis = visible
        return entry
      }
      if (current && t - startedAt < burstMs) {
        if (!current.trigger.split("+").includes(trigger)) current.trigger += "+" + trigger
        if (!current.ord) current.ord = []
        if (current.ord.length < MAX_ORD) current.ord.push(arrival(round(t - startedAt)))
        commit()
        return null
      }
      startedAt = t
      current = {
        at: wall(),
        trigger,
        bg_ms: hiddenAt == null ? null : round(t - hiddenAt),
        claimed: !!connected,
        state: String(state),
        tr: String(transport),
        tr_after: null,
        ping_ms: null,
        closed_ms: null,
        tries: [],
        open_ms: null,
        join_start_ms: null,
        joined_ms: null,
        notice_at_wake: notice == null ? null : String(notice),
        notice: [],
        msg_ms: null,
        reloaded: false,
        ord: [arrival(0)],
        net: false,
      }
      hiddenAt = null
      rows.push(current)
      commit()
      return current
    },

    // `row` is the row the ping was sent for: a reply that comes back after
    // the next wake began must not land on that later row.
    pingReplied(row, ms) {
      if (!row || row.ping_ms != null || typeof ms !== "number") return
      row.ping_ms = round(ms)
      // Did the reply come over the socket that was open at the event?
      row.ping_before_open = row.open_ms == null
      commit()
    },
    // A connect attempt started (Phoenix's transportConnect). An attempt
    // that was still running is ended as "replaced".
    attemptStarted(transport) {
      const row = open()
      if (!row) return
      const t = round(now() - startedAt)
      const last = row.tries[row.tries.length - 1]
      if (last && last.end == null) {
        last.end = "replaced"
        last.end_ms = t
      }
      if (row.tries.length < MAX_TRIES) row.tries.push({at_ms: t, tr: String(transport), end: null, end_ms: null})
      commit()
    },
    // How the running attempt ended: "opened", "error" or "closed". An error
    // followed by its close stays "error".
    attemptEnded(how) {
      const row = open()
      if (!row) return
      const last = row.tries[row.tries.length - 1]
      if (!last || last.end != null) return
      last.end = String(how)
      last.end_ms = round(now() - startedAt)
      commit()
    },
    socketClosed: () => mark("closed_ms"),
    socketOpened(transport) {
      const row = open()
      if (mark("open_ms") && transport != null) {
        row.tr_after = String(transport)
        commit()
      }
    },
    joinStarted: () => mark("join_start_ms"),
    pageJoined: () => mark("joined_ms"),
    // The connection notice changed state ("idle" means it is gone).
    noticeChanged(state) {
      const row = open()
      if (!row) return
      const last = row.notice[row.notice.length - 1]
      const before = last ? last.state : row.notice_at_wake
      if (before === String(state) || row.notice.length >= MAX_NOTICE) return
      row.notice.push({state: String(state), at_ms: round(now() - startedAt)})
      commit()
    },
    messageArrived: () => mark("msg_ms"),
    // reconnect_now's safety net was needed (see `net` above).
    netFired() {
      const row = open()
      if (!row || row.net) return
      row.net = true
      commit()
    },

    // A fresh document: this page's script started. If the last stored wake
    // is recent, that wake ended in a page load.
    documentLoaded({navType = "navigate"} = {}) {
      const last = rows[rows.length - 1]
      const w = wall()
      let afterWake = null
      if (last && last.trigger !== "document" && w - last.at >= 0 && w - last.at <= windowMs) {
        last.reloaded = true
        afterWake = round(w - last.at)
      }
      rows.push({at: w, trigger: "document", nav: String(navType), after_wake_ms: afterWake})
      current = null
      commit()
    },

    rows: () => rows.slice(),
    clear() {
      rows = []
      current = null
      commit()
    },
  }
}

// Was the socket that claimed to be open really alive? "yes" when the ping
// came back over it; "no" when it claimed open and a close or a new open
// came first; "?" while neither has happened; "-" when it did not claim open.
export function aliveVerdict(row) {
  if (!row || !row.claimed) return "-"
  if (row.ping_ms != null && row.ping_before_open !== false) return "yes"
  if (row.closed_ms != null || row.open_ms != null) return "no"
  return "?"
}

const two = (n) => String(n).padStart(2, "0")
const ms = (v) => (v == null ? "-" : String(v))

export function formatClock(epochMs) {
  const d = new Date(epochMs)
  return `${two(d.getHours())}:${two(d.getMinutes())}:${two(d.getSeconds())}`
}

// When the notice was last seen going away ("idle"), or null.
export function noticeGoneMs(row) {
  const changes = (row && row.notice) || []
  for (let i = changes.length - 1; i >= 0; i--) if (changes[i].state === "idle") return changes[i].at_ms
  return null
}

const SHORT_NOTICE = {idle: "off", pending: "wait", reconnecting: "recon", up_to_date: "done", escalated: "red"}

export function formatTries(tries) {
  if (!tries || tries.length === 0) return "tries=0"
  const parts = tries.map((t) => `${t.tr}@${t.at_ms}>${t.end == null ? "?" : `${t.end}@${t.end_ms}`}`)
  return `tries=${tries.length}[${parts.join(",")}]`
}

// The states in which something is on screen: the line and pill, or the red
// toast. "pending" (wait) is a loss inside the quiet window: nothing shown.
const SHOWN_NOTICE = new Set(["reconnecting", "up_to_date", "escalated"])

// Was a notice on screen at any time in this wake row (task 01a2ab9f stage
// 3)? True also when it was already up at the wake.
export function noticeShown(row) {
  if (!row) return false
  if (SHOWN_NOTICE.has(row.notice_at_wake)) return true
  return (row.notice || []).some((c) => SHOWN_NOTICE.has(c.state))
}

// "notice=quiet[wait@3>off@700]": a loss was seen and nothing was shown.
// "notice=shown[wait@3>recon@1503>done@2100>off@3600]": the notice was on
// screen. "notice=none": the notice slot never changed.
export function formatNotice(row) {
  const changes = (row && row.notice) || []
  const start = row && row.notice_at_wake && row.notice_at_wake !== "idle" ? [SHORT_NOTICE[row.notice_at_wake] || row.notice_at_wake] : []
  const parts = start.concat(changes.map((c) => `${SHORT_NOTICE[c.state] || c.state}@${c.at_ms}`))
  if (parts.length === 0) return "notice=none"
  return `notice=${noticeShown(row) ? "shown" : "quiet"}[${parts.join(">")}]`
}

const SHORT_EVENT = {visible: "vis"}

// "ord=resume+0,vis+12,online+40": the wake events in arrival order.
export function formatOrd(row) {
  const ord = (row && row.ord) || []
  if (ord.length === 0) return "ord=-"
  return `ord=${ord.map((o) => `${SHORT_EVENT[o.ev] || o.ev}+${o.at_ms}`).join(",")}`
}

// "vis@resume=yes vis@online=no": did the page already report visible when
// the first `resume` / `online` of this wake came? Empty when neither came.
export function formatVisAt(row) {
  const ord = (row && row.ord) || []
  return ["resume", "online"]
    .map((ev) => [ev, ord.find((o) => o.ev === ev && typeof o.vis === "boolean")])
    .filter(([, o]) => o)
    .map(([ev, o]) => `vis@${ev}=${o.vis ? "yes" : "no"}`)
    .join(" ")
}

// Two plain lines per wake. Times are milliseconds after the wake event.
export function formatRow(row) {
  if (!row) return ""
  const clock = formatClock(row.at)
  if (row.trigger === "document") {
    const after = row.after_wake_ms == null ? "" : ` ${row.after_wake_ms} ms after a wake`
    return `${clock} page load (${row.nav})${after}`
  }
  const bg = row.bg_ms == null ? "-" : `${Math.round(row.bg_ms / 1000)}s`
  const tr = row.tr_after && row.tr_after !== row.tr ? `${row.tr}>${row.tr_after}` : row.tr || "?"
  const first = [
    clock,
    row.trigger,
    `bg=${bg}`,
    `open=${row.claimed ? "yes" : `no(${row.state})`}`,
    `alive=${aliveVerdict(row)}`,
    `ping=${ms(row.ping_ms)}`,
    `closed=${ms(row.closed_ms)}`,
    `tr=${tr}`,
  ].join(" ")
  const second = [
    formatTries(row.tries),
    `sock=${ms(row.open_ms)}`,
    `join=${ms(row.join_start_ms)}..${ms(row.joined_ms)}`,
    formatNotice(row),
    `msg=${ms(row.msg_ms)}`,
    `reload=${row.reloaded ? "yes" : "no"}`,
    formatOrd(row),
    formatVisAt(row),
    `net=${row.net ? "yes" : "no"}`,
  ]
    .filter(Boolean)
    .join(" ")
  return `${first}\n  ${second}`
}

export function formatRows(rows, limit = 4) {
  return (rows || []).slice(-limit).map(formatRow).join("\n")
}

// "on" / "off" from the page's query string, or null when it says nothing.
export function flagFromSearch(search) {
  const m = /[?&]wake_timing=(on|off|1|0)(?:&|$)/.exec(String(search || ""))
  if (!m) return null
  return m[1] === "on" || m[1] === "1"
}

// On when the person switched it on, or when the server says "on by default"
// and the person has not switched it off (`?wake_timing=off` stores false).
export function wakeTimingEnabled(state = ClientState, serverDefault = false) {
  const stored = state.get(NAMESPACE, FLAG_KEY, null)
  if (stored === true) return true
  return serverDefault === true && stored !== false
}

// The server's yes or no: <meta name="wake-timing-default" content="yes">,
// rendered only when the install was started with WAKE_TIMING_DEFAULT set.
// The page gets nothing else from it.
export const DEFAULT_META = "wake-timing-default"
export function serverDefault(doc) {
  try {
    const meta = doc && typeof doc.querySelector === "function" ? doc.querySelector(`meta[name="${DEFAULT_META}"]`) : null
    return !!meta && meta.getAttribute("content") === "yes"
  } catch (_e) {
    return false
  }
}

export const BOX_WAKES = 8
export const SETTLE_MS = 3000

// The wakes the box shows: the newest `limit`, numbered, page loads left out.
export function boxText(rows, limit = BOX_WAKES) {
  const wakes = (rows || []).filter((r) => r && r.trigger !== "document")
  const shown = wakes.slice(-limit)
  const first = wakes.length - shown.length + 1
  const head = `Wake timing: last ${shown.length} wake${shown.length === 1 ? "" : "s"}, newest last. Times in ms after the wake.`
  if (shown.length === 0) return `${head}\nNo wake yet.`
  return [head].concat(shown.map((r, i) => `${first + i}. ${formatRow(r)}`)).join("\n")
}

// May the box be drawn for this wake? Only once the page is back and the
// notice is gone, so drawing it cannot disturb what is being measured:
//   * the socket is connected and the notice is not showing;
//   * a wake that lost the socket has rejoined the page;
//   * a wake whose socket stayed has its ping back, or SETTLE_MS have passed.
export function readyToShow(row, {connected = false, notice = null, elapsedMs = 0, settleMs = SETTLE_MS} = {}) {
  if (!row || !connected) return false
  if (notice != null && notice !== "idle") return false
  const lost = !row.claimed || row.closed_ms != null || row.open_ms != null || (row.tries || []).length > 0
  if (lost) return row.open_ms != null && row.joined_ms != null
  return row.ping_ms != null || elapsedMs >= settleMs
}

// Glue to the page. Returns null (and touches nothing) when the flag is off.
export function installWakeTiming({
  socket = () => null,
  win = window,
  doc = document,
  state = ClientState,
  now = () => (win.performance && win.performance.now ? win.performance.now() : Date.now()),
  wall = () => Date.now(),
  messageListId = "message-list",
  noticeId = "connection-status",
} = {}) {
  const byDefault = serverDefault(doc)
  const fromUrl = flagFromSearch(win.location && win.location.search)
  if (fromUrl === true) state.set(NAMESPACE, FLAG_KEY, true)
  if (fromUrl === false) {
    // With the server default on, "off" has to be remembered; without it,
    // nothing is kept, as before.
    if (byDefault) state.set(NAMESPACE, FLAG_KEY, false)
    else state.remove(NAMESPACE, FLAG_KEY)
    state.remove(NAMESPACE, ROWS_KEY)
  }
  if (!wakeTimingEnabled(state, byDefault)) return null

  // THE BOX. It covers the page below the status bar, so a screenshot shows
  // the wakes and no chat. It is not on screen while a wake is being
  // measured: a wake removes it, and it is drawn again only when
  // readyToShow says the page is back and the notice is gone. The x closes
  // it until the next wake.
  let readout = null
  let pending = null // {row, at}: a wake whose box has not been drawn yet
  let pollTimer = null
  function hide() {
    if (readout && readout.parentNode) readout.parentNode.removeChild(readout)
  }
  function show() {
    if (!doc.body) return
    if (!readout) {
      readout = doc.createElement("div")
      readout.id = READOUT_ID
      readout.setAttribute("data-wake-timing", "")
      readout.style.cssText =
        "position:fixed;left:0;right:0;bottom:0;top:env(safe-area-inset-top, 0px);z-index:1000;" +
        "box-sizing:border-box;padding:6px 8px calc(env(safe-area-inset-bottom, 0px) + 6px);" +
        "background:#000;color:#fff;overflow:auto;-webkit-overflow-scrolling:touch;"
      const close = doc.createElement("button")
      close.setAttribute("type", "button")
      close.setAttribute("aria-label", "Close wake timing")
      close.setAttribute("data-wake-timing-close", "")
      close.textContent = "\u00d7"
      close.style.cssText =
        "position:sticky;top:0;float:right;width:36px;height:36px;margin:0 0 4px 8px;border:1px solid #888;" +
        "border-radius:6px;background:#222;color:#fff;font:20px/1 system-ui,sans-serif;"
      // Closed until the next wake: nothing draws the box again before then.
      close.addEventListener("click", () => hide())
      const text = doc.createElement("pre")
      text.setAttribute("data-wake-timing-text", "")
      text.style.cssText =
        "margin:0;font:10px/1.4 ui-monospace,Menlo,monospace;white-space:pre-wrap;overflow-wrap:anywhere;"
      readout.appendChild(close)
      readout.appendChild(text)
      readout.textNode = text
    }
    // Written only when it changed: the page observer sees every write here.
    const text = boxText(recorder.rows())
    if (readout.textNode.textContent !== text) readout.textNode.textContent = text
    if (!readout.isConnected) doc.body.appendChild(readout)
  }
  // Draw the box for the pending wake if the page is back; called on every
  // recorder change, on notice changes and on a slow timer.
  function check() {
    if (!pending) {
      // No wake under way: keep an open box current (a late field).
      if (readout && readout.isConnected) show()
      return false
    }
    const s = getSocket()
    const ready = readyToShow(pending.row, {
      connected: !!(s && typeof s.isConnected === "function" && s.isConnected()),
      notice: noticeState(),
      elapsedMs: now() - pending.at,
    })
    if (!ready) return false
    pending = null
    stopPolling()
    show()
    return true
  }
  function stopPolling() {
    if (pollTimer != null && typeof win.clearInterval === "function") win.clearInterval(pollTimer)
    pollTimer = null
  }
  function startPolling() {
    stopPolling()
    if (typeof win.setInterval !== "function") return
    pollTimer = win.setInterval(() => {
      if (!pending || now() - pending.at > WINDOW_MS) return stopPolling()
      check()
    }, 500)
  }

  const recorder = createWakeRecorder({
    now,
    wall,
    load: () => state.get(NAMESPACE, ROWS_KEY, []),
    save: (rows) => state.set(NAMESPACE, ROWS_KEY, rows),
    onChange: () => check(),
  })

  let navType = "navigate"
  try {
    const nav = win.performance.getEntriesByType("navigation")[0]
    if (nav && nav.type) navType = nav.type
  } catch (_e) {}
  recorder.documentLoaded({navType})

  const getSocket = () => (typeof socket === "function" ? socket() : socket)
  const transportOf = (s) => {
    if (!s || !s.transport) return "?"
    return win.WebSocket && s.transport === win.WebSocket ? "ws" : "lp"
  }
  let hooked = null
  function hook(s) {
    if (!s || hooked === s) return
    hooked = s
    if (typeof s.onOpen === "function") {
      s.onOpen(() => {
        recorder.attemptEnded("opened")
        recorder.socketOpened(transportOf(s))
      })
    }
    if (typeof s.onError === "function") s.onError(() => recorder.attemptEnded("error"))
    if (typeof s.onClose === "function") {
      s.onClose(() => {
        recorder.attemptEnded("closed")
        recorder.socketClosed()
      })
    }
    // Every connect attempt goes through transportConnect, Phoenix's own
    // backoff retries and reconnect_now's included.
    if (typeof s.transportConnect === "function") {
      const original = s.transportConnect
      s.transportConnect = function timedTransportConnect(...args) {
        recorder.attemptStarted(transportOf(s))
        return original.apply(this, args)
      }
    }
  }

  const noticeState = () => {
    const el = doc.getElementById(noticeId)
    return el ? el.getAttribute("data-state") || "idle" : null
  }

  // Ids of the message rows on screen at the wake, so a row that was already
  // there and is patched again does not count as a new message.
  let known = null
  const messageIds = () => {
    const list = doc.getElementById(messageListId)
    return new Set(list ? Array.from(list.children, (el) => el.id).filter(Boolean) : [])
  }

  function wake(trigger) {
    const s = getSocket()
    hook(s)
    const connected = !!(s && typeof s.isConnected === "function" && s.isConnected())
    const stateNow = s && typeof s.connectionState === "function" ? s.connectionState() : "none"
    const row = recorder.begin(trigger, {
      connected,
      state: stateNow,
      transport: transportOf(s),
      notice: noticeState(),
      visible: doc.visibilityState === "visible",
    })
    if (!row) return
    // A new wake: the box goes away at once and comes back when this wake
    // has settled.
    hide()
    pending = {row, at: now()}
    startPolling()
    known = messageIds()
    if (connected && typeof s.ping === "function") {
      try {
        s.ping((rtt) => recorder.pingReplied(row, rtt))
      } catch (_e) {}
    }
  }

  const onVisibility = () => {
    if (doc.visibilityState === "visible") wake("visible")
    else recorder.hidden()
  }
  const onResume = () => wake("resume")
  const onOnline = () => wake("online")
  const onJoined = () => recorder.pageJoined()
  const onJoinStart = () => recorder.joinStarted()

  // Capture phase, and installed before reconnect_now: the socket state must
  // be read before anything reacts to the same event.
  doc.addEventListener("visibilitychange", onVisibility, true)
  doc.addEventListener("resume", onResume, true)
  win.addEventListener("online", onOnline, true)
  win.addEventListener("phx:page-loading-stop", onJoined)
  win.addEventListener("phx:page-loading-start", onJoinStart)

  let observer = null
  if (typeof win.MutationObserver === "function") {
    observer = new win.MutationObserver(() => {
      const notice = noticeState()
      if (notice != null) recorder.noticeChanged(notice)
      check()
      if (!known) return
      for (const id of messageIds()) {
        if (!known.has(id)) {
          known = null
          recorder.messageArrived()
          return
        }
      }
    })
    const start = () => doc.body && observer.observe(doc.body, {childList: true, subtree: true, attributes: true, attributeFilter: ["data-state"]})
    if (doc.body) start()
    else doc.addEventListener("DOMContentLoaded", start, {once: true})
  }

  hook(getSocket())

  return {
    recorder,
    check,
    dispose() {
      stopPolling()
      doc.removeEventListener("visibilitychange", onVisibility, true)
      doc.removeEventListener("resume", onResume, true)
      win.removeEventListener("online", onOnline, true)
      win.removeEventListener("phx:page-loading-stop", onJoined)
      win.removeEventListener("phx:page-loading-start", onJoinStart)
      if (observer) observer.disconnect()
      if (readout && readout.parentNode) readout.parentNode.removeChild(readout)
    },
  }
}
