// The two sliders of a space's Goal page (task 01a2cdeb-95e6 stage 4): check-in
// rhythm and priority. Plain `<input type="range">` fields that the server
// reads, snaps and stores by itself. This adds what the browser can't do:
//
//   - the rhythm moves in STOPS. Its raw scale is a logarithmic track from 0
//     to 1000, so the native step would rest between two stops, and an arrow
//     key would move by a minute's fraction;
//   - the words above each track, and `aria-valuetext`, follow the thumb at
//     once instead of after the server's answer;
//   - a touch that turns out to be a scroll changes nothing. The browser moves
//     the thumb as soon as the finger lands, before it knows.
//
// Positions, words and bands come from the server in `data-stops` and
// `data-bands` (PlatformWeb.ChatLive.SpaceGoalForm), so neither the track's
// maths nor its copy exists here.

/** The index of the stop nearest to a raw position. */
export function nearestStop(stops, at) {
  let best = 0
  for (let i = 1; i < stops.length; i++) {
    if (Math.abs(stops[i].at - at) < Math.abs(stops[best].at - at)) best = i
  }
  return best
}

const KEYS = {
  ArrowRight: 1, ArrowUp: 1, ArrowLeft: -1, ArrowDown: -1,
  PageUp: 3, PageDown: -3, Home: -Infinity, End: Infinity,
}

/** The index a key moves to, or null for a key that is not the slider's. */
export function stopForKey(key, index, count) {
  const step = KEYS[key]
  return step === undefined ? null : Math.max(0, Math.min(count - 1, index + step))
}

/** What a slider says at a raw value. */
export function reading({ stops, bands }, value) {
  if (stops) {
    const stop = stops[nearestStop(stops, value)]
    return { at: stop.at, words: stop.words, hint: stop.hint, text: stop.words }
  }
  const { words } = bands.find((band) => value <= band.to) || bands[bands.length - 1]
  return { at: value, words, number: String(value), text: `${words}, ${value}` }
}

const parse = (json) => (json ? JSON.parse(json) : null)

export class GoalSliders {
  constructor(root) {
    this.root = root
    // By field name: a value chosen here that the server has not answered yet.
    this.chosen = new Map()

    this.onInput = (event) => {
      const input = this.slider(event.target)
      if (input) this.choose(input, Number(input.value))
    }

    this.onKeydown = (event) => {
      const input = this.slider(event.target)
      const stops = input && this.scale(input).stops
      if (!stops || event.altKey || event.ctrlKey || event.metaKey) return
      const index = stopForKey(event.key, nearestStop(stops, Number(input.value)), stops.length)
      if (index === null) return
      event.preventDefault()
      this.move(input, stops[index].at)
    }

    // `touch-action: pan-y`: an up-and-down touch is the page's to scroll, and
    // the browser says so by cancelling the pointer.
    this.onPointerDown = (event) => {
      const input = this.slider(event.target)
      this.touched = input && { input, value: input.value }
    }
    this.onPointerCancel = () => {
      const { input, value } = this.touched || {}
      this.touched = null
      if (input && input.value !== value) this.move(input, value)
    }

    this.listeners = {
      input: this.onInput,
      keydown: this.onKeydown,
      pointerdown: this.onPointerDown,
      pointercancel: this.onPointerCancel,
    }
    for (const [type, listener] of Object.entries(this.listeners)) root.addEventListener(type, listener)
  }

  // LiveView and onInput both listen for the event.
  move(input, value) {
    input.value = String(value)
    input.dispatchEvent(new Event("input", { bubbles: true }))
  }

  slider(target) {
    return target && target.type === "range" && target.closest("[data-goal-slider]") ? target : null
  }

  scale(input) {
    const box = input.closest("[data-goal-slider]")
    return { box, stops: parse(box.dataset.stops), bands: parse(box.dataset.bands) }
  }

  choose(input, value) {
    this.chosen.set(input.name, this.paint(input, value))
  }

  paint(input, value) {
    const scale = this.scale(input)
    const now = reading(scale, value)
    if (Number(input.value) !== now.at) input.value = String(now.at)
    input.setAttribute("aria-valuetext", now.text)
    this.say(scale.box, "[data-goal-words]", now.words)
    this.say(scale.box, "[data-goal-hint]", now.hint)
    this.say(scale.box, "[data-goal-number]", now.number)
    return now.at
  }

  say(box, selector, text) {
    const node = text === undefined ? null : box.querySelector(selector)
    if (node && node.textContent !== text) node.textContent = text
  }

  // After a server patch. An answer to an earlier position must not pull the
  // thumb back while it is still moving; once the server has the last one (or
  // somebody undoes the change) its value counts again.
  sync() {
    for (const input of this.root.querySelectorAll('[data-goal-slider] input[type="range"]')) {
      const at = Number(input.closest("[data-goal-slider]").dataset.at)
      const chosen = this.chosen.get(input.name)
      if (chosen === at) this.chosen.delete(input.name)
      this.paint(input, chosen === undefined ? at : chosen)
    }
  }

  // The strip of pills scrolls sideways on a phone, and Goal is near its end.
  showPill() {
    const pages = this.root.parentElement
    const pill = pages && pages.querySelector('[role="tab"][aria-selected="true"]')
    if (pill && pill.scrollIntoView) pill.scrollIntoView({ block: "nearest", inline: "nearest" })
  }

  destroy() {
    for (const [type, listener] of Object.entries(this.listeners)) this.root.removeEventListener(type, listener)
  }
}
