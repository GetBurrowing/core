import {describe, it, expect, beforeEach} from "vitest"
import {installReloadGuard} from "../../js/lib/reload_guard.js"

/**
 * The failsafe reload hold while offline or hidden (task 01a296f2 stage 1).
 * LiveView's `reloadWithJitter` fires on any socket close with code 1000,
 * including Phoenix's heartbeat-timeout teardown; offline that reload lands
 * on the browser's error page. `reloads` counts calls that reached the
 * ORIGINAL reloadWithJitter, which is what navigates.
 */

function fakeLiveSocket() {
  const socket = {
    reconnects: 0,
    isConnected: () => false,
    connectionState: () => "closed",
    reconnectTimer: {
      scheduleTimeout() {
        socket.reconnects += 1
      },
    },
  }
  return {
    reloads: [],
    socket,
    getSocket: () => socket,
    reloadWithJitter(view, log) {
      this.reloads.push([view, log])
    },
  }
}

function fakeView() {
  return {connected: false, isConnected() { return this.connected }, isDestroyed: () => false}
}

function fakeTimers() {
  const queue = []
  return {
    setTimeout: (fn, ms) => {
      const t = {fn, ms, cleared: false}
      queue.push(t)
      return t
    },
    clearTimeout: (t) => {
      if (t) t.cleared = true
    },
    run() {
      for (const t of queue.splice(0)) if (!t.cleared) t.fn()
    },
  }
}

function fakeTarget() {
  const listeners = {}
  return {
    addEventListener: (t, fn) => (listeners[t] ||= []).push(fn),
    removeEventListener: (t, fn) => {
      listeners[t] = (listeners[t] || []).filter((f) => f !== fn)
    },
    fire: (t) => (listeners[t] || []).forEach((fn) => fn({})),
  }
}

describe("reload_guard: offline or hidden", () => {
  let ls, timers, online, hidden, busy, win, doc, guard
  beforeEach(() => {
    ls = fakeLiveSocket()
    timers = fakeTimers()
    online = true
    hidden = false
    busy = false
    win = fakeTarget()
    doc = fakeTarget()
    guard = installReloadGuard(ls, {
      isBusy: () => busy,
      isOnline: () => online,
      isHidden: () => hidden,
      win,
      doc,
      retryMs: 2000,
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
      log: () => {},
    })
  })

  it("online and visible: a failsafe reload (e.g. a server disconnect broadcast) goes ahead unchanged", () => {
    const view = fakeView()
    const log = () => {}
    ls.reloadWithJitter(view, log)
    expect(ls.reloads).toEqual([[view, log]])
  })

  it("holds the reload while offline, then lets it go ahead unchanged once online", () => {
    online = false
    const view = fakeView()
    const log = () => {}
    ls.reloadWithJitter(view, log)
    for (let i = 0; i < 30; i++) timers.run()
    expect(ls.reloads).toEqual([])
    expect(guard.pending()).toBe(true)
    // An offline hold does not disconnect or hammer the socket.
    expect(ls.socket.reconnects).toBe(0)

    online = true
    win.fire("online")
    timers.run()
    expect(ls.reloads).toEqual([[view, log]])
    expect(guard.pending()).toBe(false)
  })

  it("holds the reload while hidden, then lets it go ahead once visible", () => {
    hidden = true
    const view = fakeView()
    ls.reloadWithJitter(view)
    for (let i = 0; i < 30; i++) timers.run()
    expect(ls.reloads).toEqual([])

    hidden = false
    doc.fire("visibilitychange")
    timers.run()
    expect(ls.reloads).toHaveLength(1)
    expect(ls.reloads[0][0]).toBe(view)
  })

  it("visible but still offline keeps holding", () => {
    hidden = true
    online = false
    ls.reloadWithJitter(fakeView())
    hidden = false
    doc.fire("visibilitychange")
    timers.run()
    expect(ls.reloads).toEqual([])
    online = true
    win.fire("online")
    timers.run()
    expect(ls.reloads).toHaveLength(1)
  })

  it("drops the held reload when the view rejoins while hidden", () => {
    hidden = true
    const view = fakeView()
    ls.reloadWithJitter(view)
    view.connected = true
    hidden = false
    doc.fire("visibilitychange")
    timers.run()
    expect(ls.reloads).toEqual([])
    expect(guard.pending()).toBe(false)
  })

  it("uninstall removes the online and visibility listeners", () => {
    guard.uninstall()
    online = false
    ls.reloadWithJitter(fakeView())
    expect(ls.reloads).toHaveLength(1)
  })
})
