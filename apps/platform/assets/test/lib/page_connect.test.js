import {describe, it, expect, vi, afterEach} from "vitest"
import {createPageConnect, MARK_RE, MAX_CONNECT_N} from "../../js/lib/page_connect.js"

/**
 * The page's half of the page connect log line (task 01a2ad34 stage 2): a
 * per-load mark, a connect number counted from the socket's open event, and
 * the native shell flag. The server half is Platform.Telemetry.PageConnectLog.
 */

// The part of Phoenix's Socket the module touches: onOpen(callback).
function fakeSocket() {
  const callbacks = []
  return {
    callbacks,
    onOpen(callback) {
      callbacks.push(callback)
    },
    open() {
      callbacks.forEach((callback) => callback())
    },
  }
}

// A crypto whose n-th call fills the array with the n-th row.
function stubCrypto(...rows) {
  let call = 0
  return {
    getRandomValues(array) {
      array.set(rows[call++ % rows.length])
      return array
    },
  }
}

const shell = (isNativePlatform) => ({Capacitor: {isNativePlatform}})

afterEach(() => {
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
})

describe("createPageConnect", () => {
  it("J1 the mark has the fixed form and is stable", () => {
    expect(MARK_RE.source).toBe("^[0-9a-f]{12}$")

    // Real crypto, as the page uses it.
    const pc = createPageConnect({win: {}})
    const socket = fakeSocket()
    pc.watch(socket)
    const mark = pc.params().pc_mark
    expect(mark).toMatch(MARK_RE)
    for (let i = 0; i < 10; i++) expect(pc.params().pc_mark).toBe(mark)
    for (let i = 0; i < 3; i++) socket.open()
    expect(pc.params().pc_mark).toBe(mark)

    // Known bytes give known hex: two characters per byte, zero padded, lowercase.
    const crypto = stubCrypto([0x00, 0x01, 0xab, 0xff, 0x10, 0x0f], [1, 2, 3, 4, 5, 6])
    const first = createPageConnect({crypto, win: {}})
    const second = createPageConnect({crypto, win: {}})
    expect(first.params().pc_mark).toBe("0001abff100f")
    expect(second.params().pc_mark).toBe("010203040506")
    // Made once, at creation: a later read does not ask crypto again.
    expect(first.params().pc_mark).toBe("0001abff100f")

    // params() hands out a fresh object each time and changes nothing.
    const handed = first.params()
    handed.pc_mark = "changed"
    handed.pc_n = 50
    expect(first.params()).toEqual({pc_mark: "0001abff100f", pc_n: 1})
    expect(Object.keys(first.params())).toEqual(["pc_mark", "pc_n"])
  })

  it("J2 n counts opens, not reads", () => {
    const pc = createPageConnect({win: {}})
    const socket = fakeSocket()
    pc.watch(socket)
    for (let i = 0; i < 5; i++) expect(pc.params().pc_n).toBe(1)
    socket.open()
    expect(pc.params().pc_n).toBe(2)
    expect(pc.params().pc_n).toBe(2)
    socket.open()
    expect(pc.params().pc_n).toBe(3)

    // watch registers once: a second call does not count each open twice.
    pc.watch(socket)
    expect(socket.callbacks).toHaveLength(1)
    socket.open()
    expect(pc.params().pc_n).toBe(4)
  })

  it("J3 n is capped on the page", () => {
    expect(MAX_CONNECT_N).toBe(999)
    const pc = createPageConnect({win: {}})
    const socket = fakeSocket()
    pc.watch(socket)
    for (let i = 0; i < 997; i++) socket.open()
    expect(pc.params().pc_n).toBe(998)
    socket.open()
    expect(pc.params().pc_n).toBe(999)
    for (let i = 998; i < 1500; i++) socket.open()
    expect(pc.params().pc_n).toBe(999)
  })

  it.each([
    ["crypto is null", null],
    ["crypto has no getRandomValues", {}],
    [
      "getRandomValues throws",
      {
        getRandomValues() {
          throw new Error("no entropy")
        },
      },
    ],
    ["getRandomValues returns nothing", {getRandomValues() {}}],
  ])("J4 no crypto, no mark: %s", (_name, crypto) => {
    // Math.random must not stand in: make it loud and predictable.
    const random = vi.spyOn(Math, "random").mockReturnValue(0.5)
    const pc = createPageConnect({crypto, win: {}})
    const socket = fakeSocket()
    pc.watch(socket)
    const params = pc.params()
    expect("pc_mark" in params).toBe(false)
    expect(params).toEqual({pc_n: 1})
    socket.open()
    expect(pc.params()).toEqual({pc_n: 2})
    expect(random).not.toHaveBeenCalled()
  })

  it("J5 the mark is stored nowhere", () => {
    class Storage {
      constructor() {
        this.items = new Map()
      }
      setItem(key, value) {
        this.items.set(String(key), String(value))
      }
      getItem(key) {
        return this.items.has(key) ? this.items.get(key) : null
      }
    }
    const localStorage = new Storage()
    const sessionStorage = new Storage()
    const setItem = vi.spyOn(Storage.prototype, "setItem")

    let cookie = ""
    const cookieSet = vi.fn((value) => {
      cookie = `${cookie}; ${value}`
    })
    const document = {
      get cookie() {
        return cookie
      },
      set cookie(value) {
        cookieSet(value)
      },
      documentElement: {outerHTML: '<html><head><meta name="csrf-token" content="t"></head><body></body></html>'},
    }
    const indexedDB = {open: vi.fn()}
    const history = {pushState: vi.fn(), replaceState: vi.fn()}
    const location = {href: "https://app.test/chat"}
    const win = {localStorage, sessionStorage, document, indexedDB, history, location}
    win.window = win

    vi.stubGlobal("Storage", Storage)
    vi.stubGlobal("localStorage", localStorage)
    vi.stubGlobal("sessionStorage", sessionStorage)
    vi.stubGlobal("document", document)
    vi.stubGlobal("indexedDB", indexedDB)
    vi.stubGlobal("history", history)
    vi.stubGlobal("location", location)
    vi.stubGlobal("window", win)
    const consoleSpies = ["log", "info", "warn", "error", "debug", "trace", "dir", "table"].map((method) =>
      vi.spyOn(console, method).mockImplementation(() => {}),
    )
    const spies = [setItem, cookieSet, indexedDB.open, history.pushState, history.replaceState, ...consoleSpies]

    // Everything the mark could have been left in, as one list of strings.
    const places = () => [
      ...spies.flatMap((spy) => spy.mock.calls.map((args) => args.map(String).join(" "))),
      ...localStorage.items.values(),
      ...sessionStorage.items.values(),
      document.cookie,
      location.href,
      document.documentElement.outerHTML,
      ...Object.entries(win)
        .filter(([, value]) => typeof value === "string" || typeof value === "number")
        .map(([key, value]) => `${key}=${value}`),
      ...Object.keys(win),
    ]

    // No arguments: the page's own globals (the stubbed window, the real crypto).
    const pc = createPageConnect()
    const socket = fakeSocket()
    pc.watch(socket)
    for (let i = 0; i < 3; i++) socket.open()
    let mark
    for (let i = 0; i < 10; i++) mark = pc.params().pc_mark
    expect(mark).toMatch(MARK_RE)

    expect(places().filter((text) => text.includes(mark))).toEqual([])
    // The module exports no other way to the mark.
    expect(Object.keys(pc).sort()).toEqual(["params", "watch"])

    // The check above can see a stored mark: each place, when written to, is found.
    sessionStorage.setItem("probe", mark)
    expect(places().filter((text) => text.includes(mark))).toHaveLength(2)
    sessionStorage.items.clear()
    setItem.mockClear()
    document.cookie = `probe=${mark}`
    expect(places().filter((text) => text.includes(mark))).toHaveLength(2)
    cookie = ""
    cookieSet.mockClear()
    console.log("probe", mark)
    history.replaceState({}, "", `?m=${mark}`)
    indexedDB.open(mark)
    win.probe = mark
    expect(places().filter((text) => text.includes(mark))).toHaveLength(4)
  })

  it("J8 the shell flag is sent only inside the native shell", () => {
    const crypto = stubCrypto([1, 2, 3, 4, 5, 6])
    const inShell = createPageConnect({crypto, win: shell(() => true)})
    expect(inShell.params()).toEqual({pc_mark: "010203040506", pc_n: 1, pc_shell: "app"})

    const absent = [
      ["no Capacitor", {}],
      ["Capacitor without isNativePlatform", {Capacitor: {}}],
      ["isNativePlatform is not a function", {Capacitor: {isNativePlatform: true}}],
      ["returns false", shell(() => false)],
      ["returns a truthy non-boolean", shell(() => "yes")],
      ["returns 1", shell(() => 1)],
      [
        "throws",
        shell(() => {
          throw new Error("bridge not ready")
        }),
      ],
      ["win is null", null],
    ]
    for (const [name, win] of absent) {
      const params = createPageConnect({crypto, win}).params()
      expect("pc_shell" in params, name).toBe(false)
      expect(params, name).toEqual({pc_mark: "010203040506", pc_n: 1})
    }

    // A bridge that appears after creation is picked up at the next read, and
    // one that goes away is dropped again: the shell is read at each call.
    const win = {}
    const late = createPageConnect({crypto, win})
    expect("pc_shell" in late.params()).toBe(false)
    win.Capacitor = {isNativePlatform: () => true}
    expect(late.params().pc_shell).toBe("app")
    win.Capacitor = {isNativePlatform: () => false}
    expect("pc_shell" in late.params()).toBe(false)
  })
})
