import { describe, it, expect, vi, beforeEach, afterEach } from "vitest"
import CanvasBack, { shouldGoBack } from "../../js/hooks/canvas_back.js"

/**
 * CanvasBack (task 01a2ba1f stage 3): the phone Back on /canvases/:id goes
 * back in history only when the viewer came from another Burrow page in this
 * tab; a direct link, a foreign referrer and a sign-in referrer all let the
 * href navigate to the server's established destination.
 *
 * vitest runs in plain node, so window, document and the link are fakes.
 */

const ORIGIN = "https://burrow.example.test"
const HERE = "/canvases/01a2ba1f-0000-7000-8000-000000000001"

function fakeWindow({ historyLength, pathname = HERE }) {
  return {
    history: { length: historyLength, back: vi.fn() },
    location: { origin: ORIGIN, pathname },
  }
}

function fakeLink() {
  const listeners = {}
  return {
    addEventListener: (type, fn) => (listeners[type] = fn),
    removeEventListener: (type, fn) => {
      if (listeners[type] === fn) delete listeners[type]
    },
    click(init = {}) {
      const event = {
        defaultPrevented: false,
        button: 0,
        metaKey: false,
        ctrlKey: false,
        shiftKey: false,
        altKey: false,
        ...init,
        preventDefault() {
          this.defaultPrevented = true
        },
      }
      listeners.click?.(event)
      return event
    },
    listeners,
  }
}

describe("shouldGoBack", () => {
  it("goes back from another Burrow page in this tab", () => {
    const win = fakeWindow({ historyLength: 3 })
    expect(shouldGoBack(win, { referrer: `${ORIGIN}/chat/design` })).toBe(true)
  })

  it("does not go back on a direct link (no referrer, one history entry)", () => {
    expect(shouldGoBack(fakeWindow({ historyLength: 1 }), { referrer: "" })).toBe(false)
  })

  it("does not go back with a same-origin referrer but no prior entry", () => {
    const win = fakeWindow({ historyLength: 1 })
    expect(shouldGoBack(win, { referrer: `${ORIGIN}/chat` })).toBe(false)
  })

  it("does not go back to another site", () => {
    const win = fakeWindow({ historyLength: 4 })
    expect(shouldGoBack(win, { referrer: "https://mail.example.org/inbox" })).toBe(false)
  })

  it("does not go back to sign-in after an unauthenticated direct link", () => {
    const win = fakeWindow({ historyLength: 3 })
    for (const path of ["/auth/login", "/auth/sign-in", "/auth/oidc/callback?code=x", "/dev/login"]) {
      expect(shouldGoBack(win, { referrer: `${ORIGIN}${path}` })).toBe(false)
    }
  })

  it("does not go back to this same canvas (a reload)", () => {
    const win = fakeWindow({ historyLength: 2 })
    expect(shouldGoBack(win, { referrer: `${ORIGIN}${HERE}` })).toBe(false)
  })

  it("treats an unparsable referrer as none", () => {
    expect(shouldGoBack(fakeWindow({ historyLength: 3 }), { referrer: "::" })).toBe(false)
  })
})

describe("CanvasBack hook", () => {
  let savedWindow
  let savedDocument

  beforeEach(() => {
    savedWindow = globalThis.window
    savedDocument = globalThis.document
  })

  afterEach(() => {
    globalThis.window = savedWindow
    globalThis.document = savedDocument
  })

  function mount(win, referrer) {
    globalThis.window = win
    globalThis.document = { referrer }
    const el = fakeLink()
    const hook = Object.create(CanvasBack)
    hook.el = el
    hook.mounted()
    return { hook, el }
  }

  it("calls history.back() and cancels the href when coming from Burrow", () => {
    const win = fakeWindow({ historyLength: 3 })
    const { el } = mount(win, `${ORIGIN}/chat/design`)
    const event = el.click()
    expect(win.history.back).toHaveBeenCalledTimes(1)
    expect(event.defaultPrevented).toBe(true)
  })

  it("lets the href navigate on a direct link", () => {
    const win = fakeWindow({ historyLength: 1 })
    const { el } = mount(win, "")
    const event = el.click()
    expect(win.history.back).not.toHaveBeenCalled()
    expect(event.defaultPrevented).toBe(false)
  })

  it("lets the href navigate after sign-in, so Back cannot loop to sign-in", () => {
    const win = fakeWindow({ historyLength: 3 })
    const { el } = mount(win, `${ORIGIN}/auth/login`)
    const event = el.click()
    expect(win.history.back).not.toHaveBeenCalled()
    expect(event.defaultPrevented).toBe(false)
  })

  it("leaves a modified click (open in new tab) to the browser", () => {
    const win = fakeWindow({ historyLength: 3 })
    const { el } = mount(win, `${ORIGIN}/chat`)
    const event = el.click({ metaKey: true })
    expect(win.history.back).not.toHaveBeenCalled()
    expect(event.defaultPrevented).toBe(false)
  })

  it("removes its listener when destroyed", () => {
    const win = fakeWindow({ historyLength: 3 })
    const { hook, el } = mount(win, `${ORIGIN}/chat`)
    hook.destroyed()
    expect(el.listeners.click).toBeUndefined()
  })
})
