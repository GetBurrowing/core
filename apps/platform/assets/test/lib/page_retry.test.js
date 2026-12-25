import {readFileSync} from "node:fs"
import {describe, it, expect, beforeEach, afterEach, vi} from "vitest"

/**
 * The page that waits while Burrow isn't available (task 01a2aa81 stage 4). Runs
 * priv/static/page_retry.js, the file that is served, with a small fake page.
 */
const source = readFileSync(new URL("../../../priv/static/page_retry.js", import.meta.url), "utf8")

describe("page_retry.js", () => {
  let page

  beforeEach(() => {
    vi.useFakeTimers()
    page = open()
  })
  afterEach(() => vi.useRealTimers())

  // `draw` is Math.random. A question stays open until `answer`/`fail`.
  function open(draw = () => 1, storage = kept()) {
    const listeners = {}
    const on = (name, fn) => { listeners[name] = fn }
    const asked = []
    const window = {addEventListener: on, location: {href: "/auth/oidc/callback?code=once", reload: vi.fn()}}
    Object.defineProperty(window, "sessionStorage", {get: () => storage()})
    const document = {addEventListener: on, visibilityState: "visible"}
    const fetch = vi.fn((url, options) => new Promise((resolve, reject) => {
      const question = {url, options, answer: (status, type = "basic") => resolve({status, type}), fail: reject}
      options.signal.addEventListener("abort", () => reject(new Error("aborted")))
      asked.push(question)
    }))
    const random = {...Object.fromEntries(["min", "max"].map((n) => [n, Math[n]])), random: draw}
    new Function("window", "document", "fetch", "Math", source)(window, document, fetch, random)
    return {
      window, document, asked, reload: window.location.reload,
      event: (name) => listeners[name](),
      last: () => asked[asked.length - 1],
      after: (ms) => vi.advanceTimersByTimeAsync(ms),
    }
  }

  // What the browser keeps for the tab, over a reload.
  function kept(items = {}) {
    return () => ({getItem: (k) => items[k] ?? null, setItem: (k, v) => { items[k] = String(v) }})
  }

  // /ready always says yes and the page always fails: how long after each load
  // (which takes `load` ms) the page is loaded again.
  async function reloads(storage, count, load = 500) {
    const found = []
    for (let i = 0; i < count; i++) {
      const p = open(() => 1, storage)
      let waited = 0
      while (p.asked.length === 0) { await p.after(100); waited += 100 }
      p.last().answer(204)
      await p.after(0)
      expect(p.reload).toHaveBeenCalledTimes(1)
      found.push(waited)
      await p.after(load)
    }
    return found
  }

  // Lets one question after the other fail and returns the pauses between them.
  async function pauses(p, count) {
    const found = []
    for (let i = 0; i < count; i++) {
      const before = p.asked.length
      let waited = 0
      while (p.asked.length === before) { await p.after(100); waited += 100 }
      found.push(waited)
      p.last().answer(503)
      await p.after(0)
    }
    return found
  }

  it("asks the small address, never its own", async () => {
    await pauses(page, 6)
    expect(new Set(page.asked.map((q) => q.url))).toEqual(new Set(["/ready"]))
    expect(page.asked[0].options).toMatchObject({cache: "no-store", credentials: "omit", redirect: "manual"})
  })

  it("asks before it reloads, and reloads once", async () => {
    await page.after(60_000)
    expect(page.reload).not.toHaveBeenCalled()
    page.last().answer(204)
    await page.after(0)
    expect(page.reload).toHaveBeenCalledTimes(1)
    // Nothing is asked any more, however long the browser takes to load it again.
    const questions = page.asked.length
    page.event("online")
    await page.after(120_000)
    expect(page.asked.length).toBe(questions)
    expect(page.reload).toHaveBeenCalledTimes(1)
  })

  it("waits longer each time, 30 s at most", async () => {
    expect(await pauses(page, 7)).toEqual([2000, 4000, 8000, 16000, 30000, 30000, 30000])
  })

  // The mutant is the file as it was: every reload began again with 2 s.
  it("reloads less and less often while the page fails although /ready says yes", async () => {
    expect(await reloads(kept(), 7)).toEqual([2000, 4000, 8000, 16000, 30000, 30000, 30000])
    expect(await reloads(kept(), 6, 15_000)).toEqual([2000, 4000, 8000, 16000, 30000, 30000])
  })

  it("begins small again when it is back later than a minute", async () => {
    const storage = kept()
    await reloads(storage, 5)
    await page.after(60_000)
    expect(await reloads(storage, 2)).toEqual([2000, 4000])
  })

  it("starts with a longer pause when nothing can be kept", async () => {
    const no = () => { throw new Error("blocked") }
    for (const storage of [no, () => ({getItem: no, setItem: no}), () => ({getItem: () => null, setItem: no}), () => null]) {
      expect(await reloads(storage, 3)).toEqual([15000, 15000, 15000])
    }
    expect(await pauses(open(() => 1, no), 3)).toEqual([15000, 30000, 30000])
  })

  it("reads nothing strange out of what was kept", async () => {
    const said = (value) => kept({"burrow:page_retry": JSON.stringify(value)})
    const at = Date.now()
    expect(await reloads(said({pause: 1, at}), 1)).toEqual([2000])
    expect(await reloads(said({pause: 1e9, at: Date.now()}), 1)).toEqual([30000])
    expect(await reloads(said({pause: 30000, at: Date.now() + 5_000}), 1)).toEqual([2000])
    expect(await reloads(said({pause: 30000}), 1)).toEqual([2000])
    expect(await reloads(said("x"), 1)).toEqual([2000])
  })

  it("draws each pause between half and full", async () => {
    expect(await pauses(open(() => 0), 6)).toEqual([1000, 2000, 4000, 8000, 15000, 15000])
  })

  for (const status of [200, 302, 404, 500, 502, 503]) {
    it(`goes on waiting after ${status}`, async () => {
      await page.after(2000)
      page.last().answer(status)
      await page.after(4000)
      expect(page.reload).not.toHaveBeenCalled()
      expect(page.asked.length).toBe(2)
    })
  }

  it("goes on waiting after a redirect and a network error", async () => {
    await page.after(2000)
    page.last().answer(0, "opaqueredirect")
    await page.after(4000)
    page.last().fail(new TypeError("network"))
    await page.after(8000)
    expect(page.asked.length).toBe(3)
    expect(page.reload).not.toHaveBeenCalled()
  })

  it("gives up a question after 10 s, and has one open at most", async () => {
    await page.after(2000)
    page.event("online")
    page.event("visibilitychange")
    await page.after(9_000)
    page.event("online")
    expect(page.asked.length).toBe(1)
    expect(page.asked[0].options.signal.aborted).toBe(false)
    await page.after(1_000)
    expect(page.asked[0].options.signal.aborted).toBe(true)
    await page.after(4_000)
    expect(page.asked.length).toBe(2)
  })

  it("asks at once when the network is back or somebody looks, once a second at most", async () => {
    await pauses(page, 5)
    page.event("online")
    expect(page.asked.length).toBe(5)
    await page.after(1000)
    page.event("online")
    expect(page.asked.length).toBe(6)
    page.last().answer(503)
    await page.after(1000)
    page.document.visibilityState = "hidden"
    page.event("visibilitychange")
    expect(page.asked.length).toBe(6)
    page.document.visibilityState = "visible"
    page.event("visibilitychange")
    expect(page.asked.length).toBe(7)
    page.last().answer(503)
    // The question it had planned before is gone: one row of them, not two.
    await page.after(29_000)
    expect(page.asked.length).toBe(7)
    await page.after(1_000)
    expect(page.asked.length).toBe(8)
  })
})
