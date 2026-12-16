import { describe, it, expect, vi, beforeEach, afterEach } from "vitest"
import InviteSearchEnter, {
  clearIfStaged,
  clearIfTargeted,
  handleEnter,
  SEARCH_DEBOUNCE_MS,
} from "../../js/hooks/invite_search_enter.js"

/**
 * Tests for the `InviteSearchEnter` hook (task 01a192d6 stage 3). The
 * vitest suite runs in plain node with no DOM, so the element and the key
 * event are plain objects with the members the hook reads. The server side
 * (what a commit stages) is covered in
 * `meeting_live_create_sheet_invite_test.exs`.
 */
function setup({ target = null } = {}) {
  const pushes = []
  const listeners = {}
  const serverEvents = {}
  const el = {
    id: "meeting-create-invite-search",
    value: "guest@example.com",
    dataset: {
      commitEvent: "meeting_create_invite_commit",
      searchEvent: "meeting_create_invite_search",
    },
    getAttribute: (name) => (name === "phx-target" ? target : null),
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: (name, fn) => {
      if (listeners[name] === fn) delete listeners[name]
    },
  }
  const hook = Object.create(InviteSearchEnter)
  hook.el = el
  hook.pushEventTo = (to, event, payload, onReply) => pushes.push({ to, event, payload, onReply })
  hook.handleEvent = (event, fn) => (serverEvents[event] = fn)
  hook.mounted()
  return { hook, el, pushes, listeners, serverEvents }
}

function keyEvent(key, extra = {}) {
  const e = { key, isComposing: false, prevented: false, ...extra }
  e.preventDefault = () => (e.prevented = true)
  return e
}

describe("clearIfStaged", () => {
  it("tolerates a missing reply", () => {
    const el = { value: "x" }
    clearIfStaged(el, undefined)
    expect(el.value).toBe("x")
  })
})

describe("clearIfTargeted", () => {
  it("clears the box when the payload names it", () => {
    const el = { id: "meeting-create-invite-search", value: "guest@example.com" }
    clearIfTargeted(el, { id: "meeting-create-invite-search" })
    expect(el.value).toBe("")
  })

  it("leaves the box alone when the payload names another input", () => {
    const el = { id: "meeting-invite-search", value: "guest@example.com" }
    clearIfTargeted(el, { id: "meeting-create-invite-search" })
    expect(el.value).toBe("guest@example.com")
  })

  it("tolerates a missing payload", () => {
    const el = { id: "meeting-create-invite-search", value: "x" }
    clearIfTargeted(el, null)
    clearIfTargeted(el, undefined)
    expect(el.value).toBe("x")
  })
})

describe("InviteSearchEnter", () => {
  it("mounted registers invite-search:clear, which clears the targeted box", () => {
    const { el, serverEvents } = setup()
    expect(typeof serverEvents["invite-search:clear"]).toBe("function")

    serverEvents["invite-search:clear"]({ id: "some-other-search" })
    expect(el.value).toBe("guest@example.com")

    serverEvents["invite-search:clear"]({ id: "meeting-create-invite-search" })
    expect(el.value).toBe("")
  })

  it("Enter prevents the form submit and pushes the commit event with the raw value", () => {
    const { el, pushes, listeners } = setup()
    const e = keyEvent("Enter")
    listeners.keydown(e)

    expect(e.prevented).toBe(true)
    expect(pushes.length).toBe(1)
    expect(pushes[0].to).toBe(el)
    expect(pushes[0].event).toBe("meeting_create_invite_commit")
    expect(pushes[0].payload).toEqual({ value: "guest@example.com" })
  })

  it("clears the box when the server replies that it staged, and only then", () => {
    const { el, pushes, listeners } = setup()
    listeners.keydown(keyEvent("Enter"))

    pushes[0].onReply({})
    expect(el.value).toBe("guest@example.com")

    pushes[0].onReply({ staged: true })
    expect(el.value).toBe("")
  })

  it("pushes to the phx-target when the control has one", () => {
    const { pushes, listeners } = setup({ target: "#some-component" })
    listeners.keydown(keyEvent("Enter"))
    expect(pushes[0].to).toBe("#some-component")
  })

  it("other keys neither prevent nor push", () => {
    const { pushes, listeners } = setup()
    for (const key of ["a", "Tab", "ArrowDown", "Escape"]) {
      const e = keyEvent(key)
      listeners.keydown(e)
      expect(e.prevented).toBe(false)
    }
    expect(pushes).toEqual([])
  })

  it("Enter during IME composition neither prevents nor pushes", () => {
    const { pushes, listeners } = setup()
    const e = keyEvent("Enter", { isComposing: true })
    listeners.keydown(e)
    expect(e.prevented).toBe(false)
    expect(pushes).toEqual([])
  })

  it("registers no keyup listener: the old phx-keyup guard is gone with the binding", () => {
    const { listeners } = setup()
    expect(listeners.keyup).toBeUndefined()
  })

  it("handleEnter reports whether it handled the key", () => {
    const { hook } = setup()
    expect(handleEnter(hook, keyEvent("Enter"))).toBe(true)
    expect(handleEnter(hook, keyEvent("x"))).toBe(false)
  })
})

// Task 01a27b4f: the search is pushed on `input`, so text that arrives with
// no key event (an iOS QuickType tap, autocorrect, dictation, paste,
// autofill) still opens the dropdown.
describe("InviteSearchEnter search on input", () => {
  beforeEach(() => vi.useFakeTimers())
  afterEach(() => vi.useRealTimers())

  const inputEvent = (extra = {}) => ({ isComposing: false, ...extra })
  const searches = (pushes) => pushes.filter((p) => p.event === "meeting_create_invite_search")

  it("debounces at the 120 ms phx-debounce used to apply", () => {
    expect(SEARCH_DEBOUNCE_MS).toBe(120)
  })

  it("(a) an input with no key events pushes the search with the value after 120 ms", () => {
    const { el, pushes, listeners } = setup()
    el.value = "car"
    listeners.input(inputEvent())

    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS - 1)
    expect(pushes).toEqual([])

    vi.advanceTimersByTime(1)
    expect(pushes.length).toBe(1)
    expect(pushes[0].to).toBe(el)
    expect(pushes[0].event).toBe("meeting_create_invite_search")
    expect(pushes[0].payload).toEqual({ value: "car" })
  })

  it("pushes the search to the phx-target when the control has one", () => {
    const { el, pushes, listeners } = setup({ target: "#some-component" })
    el.value = "bo"
    listeners.input(inputEvent())
    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS)
    expect(pushes[0].to).toBe("#some-component")
  })

  it("(b) three quick inputs push once, with the last value", () => {
    const { el, pushes, listeners } = setup()
    for (const value of ["c", "ca", "car"]) {
      el.value = value
      listeners.input(inputEvent())
      vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS - 20)
    }
    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS)

    expect(searches(pushes).length).toBe(1)
    expect(pushes[0].payload).toEqual({ value: "car" })
  })

  it("(c) a composing input pushes nothing until compositionend, then pushes once", () => {
    const { el, pushes, listeners } = setup()
    el.value = "か"
    listeners.input(inputEvent({ isComposing: true }))
    el.value = "かい"
    listeners.input(inputEvent({ isComposing: true }))
    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS * 5)
    expect(pushes).toEqual([])

    el.value = "会"
    listeners.compositionend({})
    // Some engines fire one more, non-composing input right after.
    listeners.input(inputEvent())
    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS)

    expect(searches(pushes).length).toBe(1)
    expect(pushes[0].payload).toEqual({ value: "会" })
  })

  it("(d) Enter commits and does not search, even with a search still debouncing", () => {
    const { el, pushes, listeners } = setup()
    el.value = "bob"
    listeners.input(inputEvent())
    listeners.keydown(keyEvent("Enter"))
    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS * 5)

    expect(pushes.map((p) => p.event)).toEqual(["meeting_create_invite_commit"])
    expect(pushes[0].payload).toEqual({ value: "bob" })
  })

  it("destroyed removes the listeners and drops a pending search", () => {
    const { hook, el, pushes, listeners } = setup()
    el.value = "bo"
    listeners.input(inputEvent())
    hook.destroyed()
    vi.advanceTimersByTime(SEARCH_DEBOUNCE_MS * 5)

    expect(pushes).toEqual([])
    expect(listeners.input).toBeUndefined()
    expect(listeners.compositionend).toBeUndefined()
    expect(listeners.keydown).toBeUndefined()
  })
})
