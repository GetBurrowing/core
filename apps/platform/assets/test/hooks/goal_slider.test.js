import { describe, it, expect, afterEach, vi } from "vitest"
import { GoalSliders, nearestStop, reading, stopForKey } from "../../js/lib/goal_slider.js"
import SpaceGoal from "../../js/hooks/space_goal.js"

/**
 * The sliders of a space's Goal page (task 01a2cdeb-95e6 stage 4): moving in
 * stops, the keys, what they say, and who wins when the server answers while
 * the thumb moves. Vitest's default env is node, so this drives the controller
 * on small fakes. Real pointer, touch and key events are a browser's job.
 *
 * STOPS is what SpaceGoalForm.cadence_stops/0 renders. space_goal_form_test.exs
 * holds the same positions, so a track that is no longer logarithmic fails
 * there and, if it is copied here, below.
 */

const STOPS = [
  [0, "Every minute"], [87, "Every 2 minutes"], [202, "Every 5 minutes"], [289, "Every 10 minutes"],
  [340, "Every 15 minutes"], [427, "Every 30 minutes"], [514, "Every hour"], [601, "Every 2 hours"],
  [652, "Every 3 hours"], [688, "Every 4 hours"], [739, "Every 6 hours"], [775, "Every 8 hours"],
  [826, "Every 12 hours"], [913, "Every day"], [964, "Every 36 hours"], [1000, "Every 2 days"],
].map(([at, words]) => ({ at, words, hint: `hint ${at}` }))

const BANDS = [[20, "Very low"], [40, "Low"], [60, "Normal"], [80, "High"], [100, "Very high"]]
  .map(([to, words]) => ({ to, words }))

const at = (words) => STOPS.find((stop) => stop.words === words).at

describe("snapping", () => {
  it("every stop is its own nearest, and a position between two takes the closer", () => {
    STOPS.forEach((stop, index) => expect(nearestStop(STOPS, stop.at)).toBe(index))
    expect(STOPS[nearestStop(STOPS, 43)].words).toBe("Every minute")
    expect(STOPS[nearestStop(STOPS, 44)].words).toBe("Every 2 minutes")
    expect(STOPS[nearestStop(STOPS, 500)].words).toBe("Every hour")
    expect(STOPS[nearestStop(STOPS, 890)].words).toBe("Every day")
  })

  it("an hour sits in the middle of the track, not at its start", () => {
    expect(at("Every hour")).toBeGreaterThan(450)
    expect(at("Every hour")).toBeLessThan(550)
  })
})

describe("keys", () => {
  const press = (key, from) => stopForKey(key, from, STOPS.length)

  it("arrows move one stop, Page Up and Down three, Home and End to the ends", () => {
    expect(press("ArrowRight", 6)).toBe(7)
    expect(press("ArrowUp", 6)).toBe(7)
    expect(press("ArrowLeft", 6)).toBe(5)
    expect(press("ArrowDown", 6)).toBe(5)
    expect(press("PageUp", 6)).toBe(9)
    expect(press("PageDown", 6)).toBe(3)
    expect(press("Home", 6)).toBe(0)
    expect(press("End", 6)).toBe(15)
  })

  it("stops at both ends and leaves other keys alone", () => {
    expect(press("ArrowLeft", 0)).toBe(0)
    expect(press("PageUp", 14)).toBe(15)
    expect(press("Tab", 6)).toBe(null)
    expect(press("a", 6)).toBe(null)
  })
})

describe("what a slider says", () => {
  it("the cadence says its words", () => {
    expect(reading({ stops: STOPS }, 700)).toMatchObject({ at: 688, words: "Every 4 hours", text: "Every 4 hours" })
  })

  it("the priority says its band and number, on both sides of every edge", () => {
    for (const [value, words] of [[1, "Very low"], [20, "Very low"], [21, "Low"], [40, "Low"], [41, "Normal"],
      [60, "Normal"], [61, "High"], [80, "High"], [81, "Very high"], [100, "Very high"]]) {
      expect(reading({ bands: BANDS }, value)).toEqual({ at: value, words, number: String(value), text: `${words}, ${value}` })
    }
  })
})

// ── The controller on fakes ───────────────────────────────────────────

function slider(name, value, scale) {
  const parts = {
    "[data-goal-words]": { textContent: "" },
    "[data-goal-hint]": scale.stops ? { textContent: "" } : null,
    "[data-goal-number]": scale.bands ? { textContent: "" } : null,
  }
  const box = {
    dataset: { at: String(value), stops: scale.stops && JSON.stringify(scale.stops), bands: scale.bands && JSON.stringify(scale.bands) },
    querySelector: (selector) => parts[selector],
  }
  const input = {
    type: "range", name, value: String(value), attrs: {}, sent: [],
    closest: () => box,
    setAttribute(key, text) { this.attrs[key] = text },
    dispatchEvent(event) { this.sent.push(event.type); root.fire("input", input) },
  }
  return { input, box, words: () => parts["[data-goal-words]"].textContent, parts }
}

const root = {
  listeners: {}, inputs: [], parentElement: null,
  addEventListener(type, fn) { this.listeners[type] = fn },
  removeEventListener(type) { delete this.listeners[type] },
  querySelectorAll() { return this.inputs },
  fire(type, target, extra = {}) {
    const event = { type, target, defaultPrevented: false, preventDefault() { this.defaultPrevented = true }, ...extra }
    this.listeners[type]?.(event)
    return event
  },
}

describe("GoalSliders", () => {
  const mount = () => {
    const cadence = slider("goal[cadence]", at("Every day"), { stops: STOPS })
    const priority = slider("goal[priority]", 50, { bands: BANDS })
    root.inputs = [cadence.input, priority.input]
    return { cadence, priority, sliders: new GoalSliders(root) }
  }

  it("a drag rests on a stop and says it at once", () => {
    const { cadence } = mount()
    cadence.input.value = "700"
    root.fire("input", cadence.input)
    expect(cadence.input.value).toBe(String(at("Every 4 hours")))
    expect(cadence.words()).toBe("Every 4 hours")
    expect(cadence.input.attrs["aria-valuetext"]).toBe("Every 4 hours")
    expect(cadence.parts["[data-goal-hint]"].textContent).toBe("hint 688")
  })

  it("an arrow key moves the cadence one stop and tells the form", () => {
    const { cadence } = mount()
    const event = root.fire("keydown", cadence.input, { key: "ArrowLeft" })
    expect(event.defaultPrevented).toBe(true)
    expect(cadence.input.value).toBe(String(at("Every 12 hours")))
    expect(cadence.input.attrs["aria-valuetext"]).toBe("Every 12 hours")
    expect(cadence.input.sent).toEqual(["input"])
  })

  it("the priority keeps the browser's own keys: one number per arrow", () => {
    const { priority } = mount()
    const event = root.fire("keydown", priority.input, { key: "ArrowRight" })
    expect(event.defaultPrevented).toBe(false)
    priority.input.value = "81"
    root.fire("input", priority.input)
    expect(priority.input.attrs["aria-valuetext"]).toBe("Very high, 81")
    expect(priority.parts["[data-goal-number]"].textContent).toBe("81")
  })

  it("a late answer does not pull the thumb back; the server's own change does move it", () => {
    const { cadence, sliders } = mount()
    cadence.input.value = String(at("Every hour"))
    root.fire("input", cadence.input)

    // The answer to an earlier position arrives while this one is unanswered.
    cadence.box.dataset.at = String(at("Every 6 hours"))
    cadence.input.value = String(at("Every 6 hours"))
    sliders.sync()
    expect(cadence.input.value).toBe(String(at("Every hour")))
    expect(cadence.words()).toBe("Every hour")

    // Answered. From here on the server's value counts, as after an undo.
    cadence.box.dataset.at = String(at("Every hour"))
    sliders.sync()
    cadence.box.dataset.at = String(at("Every day"))
    sliders.sync()
    expect(cadence.input.value).toBe(String(at("Every day")))
    expect(cadence.words()).toBe("Every day")
  })

  it("a touch the browser takes for scrolling gives the old value back", () => {
    const { cadence } = mount()
    root.fire("pointerdown", cadence.input)
    cadence.input.value = String(at("Every 2 minutes"))
    root.fire("input", cadence.input)
    root.fire("pointercancel", cadence.input)
    expect(cadence.input.value).toBe(String(at("Every day")))
    expect(cadence.words()).toBe("Every day")
    expect(cadence.input.sent).toEqual(["input"])

    // A drag that ends normally keeps its value.
    root.fire("pointerdown", cadence.input)
    cadence.input.value = String(at("Every hour"))
    root.fire("input", cadence.input)
    expect(cadence.words()).toBe("Every hour")
  })

  it("other fields of the form are not its business, and destroy() lets go", () => {
    const { sliders } = mount()
    expect(root.fire("keydown", { type: "text" }, { key: "ArrowLeft" }).defaultPrevented).toBe(false)
    sliders.destroy()
    expect(Object.keys(root.listeners)).toEqual([])
  })
})

describe("the SpaceGoal hook", () => {
  afterEach(() => vi.unstubAllGlobals())

  it("attaches when its bundle is there, and lets go with the page", async () => {
    const made = []
    class Fake {
      constructor(el) { this.el = el; this.calls = []; made.push(this) }
      sync() { this.calls.push("sync") }
      showPill() { this.calls.push("showPill") }
      destroy() { this.calls.push("destroy") }
    }
    vi.stubGlobal("window", { __burrow_goal_slider: { GoalSliders: Fake } })
    const hook = Object.assign(Object.create(SpaceGoal), { el: {} })
    hook.mounted()
    await Promise.resolve()
    hook.updated()
    hook.destroyed()
    expect(made[0].calls).toEqual(["sync", "showPill", "sync", "destroy"])
  })

  it("a bundle that does not load leaves the form alone", async () => {
    const script = {}
    vi.stubGlobal("window", {})
    vi.stubGlobal("document", { createElement: () => script, head: { appendChild() {} } })
    const hook = Object.assign(Object.create(SpaceGoal), { el: {} })
    hook.mounted()
    script.onerror(new Error("404"))
    await new Promise((resolve) => setTimeout(resolve))
    expect(() => { hook.updated(); hook.destroyed() }).not.toThrow()
  })
})
