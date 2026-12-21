// Catch up after a reconnect without moving the reader (task 01a296f2
// stage 4, "Reconnect without the loop").
//
// MEASURED (local dev, headless Chrome, a space with 70 messages, timeline
// scrolled to the middle, composer focused with the caret mid-text, socket
// dropped for 10 s and restored): focus and caret survived the rejoin
// untouched, but the timeline jumped to the bottom during the rejoin patch
// (desktop scrollTop 524 -> 1049, phone 1072 -> 2069), so the reader lost
// their place.
//
// WHAT IT DOES. app.js calls `snapshot()` when the connection is lost (and
// again as the rejoin starts, so reading done while offline counts) and
// `restore()` once the main view has rejoined.
//   * Scroll: the first visible message row (`[data-message-id]`) and its
//     offset inside the timeline scroller, or "pinned" when the reader was at
//     the bottom. Restore puts that row back at the same offset (or keeps the
//     reader at the bottom), and applies it again over the next few hundred
//     milliseconds while the rejoin's layout settles. It stops as soon as the
//     reader scrolls by hand.
//   * Focus: the focused element's id and its selection. Restore refocuses
//     only when focus was actually lost, with `focus({preventScroll: true})`,
//     and puts the caret back. A composer that still has focus is never
//     blurred or refocused (on iOS that flickers the keyboard), and its caret
//     is left alone.

export const SCROLLER_SELECTOR = "#chat-message-scroller"
export const ROW_SELECTOR = "[data-message-id]"
export const PINNED_SLACK_PX = 4
export const RESETTLE_MS = [0, 120, 300, 600]

function textOffset(root, node, offset) {
  // Characters before (node, offset) inside root, for a contenteditable.
  let count = 0
  const walk = (n) => {
    if (n === node) {
      count += n.nodeType === 3 ? offset : 0
      if (n.nodeType !== 3) {
        for (let i = 0; i < offset && i < n.childNodes.length; i++) count += (n.childNodes[i].textContent || "").length
      }
      return true
    }
    if (n.nodeType === 3) {
      count += (n.textContent || "").length
      return false
    }
    for (const c of n.childNodes || []) if (walk(c)) return true
    return false
  }
  walk(root)
  return count
}

function pointAt(root, target, doc) {
  // (node, offset) for the character offset `target` inside root.
  let left = target
  let last = null
  const walk = (n) => {
    if (n.nodeType === 3) {
      const len = (n.textContent || "").length
      last = n
      if (left <= len) return {node: n, offset: left}
      left -= len
      return null
    }
    for (const c of n.childNodes || []) {
      const hit = walk(c)
      if (hit) return hit
    }
    return null
  }
  return walk(root) || (last ? {node: last, offset: (last.textContent || "").length} : {node: root, offset: 0})
}

export function readSelection(el, win) {
  if (!el) return null
  if (typeof el.selectionStart === "number" && typeof el.selectionEnd === "number") {
    return {start: el.selectionStart, end: el.selectionEnd}
  }
  if (el.isContentEditable && win && typeof win.getSelection === "function") {
    const s = win.getSelection()
    if (!s || s.rangeCount === 0 || !el.contains(s.anchorNode) || !el.contains(s.focusNode)) return null
    const a = textOffset(el, s.anchorNode, s.anchorOffset)
    const b = textOffset(el, s.focusNode, s.focusOffset)
    return {start: Math.min(a, b), end: Math.max(a, b)}
  }
  return null
}

function writeSelection(el, sel, doc, win) {
  if (!sel) return
  if (typeof el.setSelectionRange === "function") {
    try {
      el.setSelectionRange(sel.start, sel.end)
    } catch (_e) {}
    return
  }
  if (el.isContentEditable && win && typeof win.getSelection === "function" && typeof doc.createRange === "function") {
    const a = pointAt(el, sel.start, doc)
    const b = pointAt(el, sel.end, doc)
    const r = doc.createRange()
    r.setStart(a.node, a.offset)
    r.setEnd(b.node, b.offset)
    const s = win.getSelection()
    s.removeAllRanges()
    s.addRange(r)
  }
}

export function installCatchUp({
  doc = document,
  win = window,
  setTimer = (fn, ms) => win.setTimeout(fn, ms),
  clearTimer = (t) => win.clearTimeout(t),
  scrollerSelector = SCROLLER_SELECTOR,
  rowSelector = ROW_SELECTOR,
  resettleMs = RESETTLE_MS,
} = {}) {
  let snap = null
  let timers = []
  let gestureAt = 0
  let restoredAt = 0

  const scroller = () => doc.querySelector(scrollerSelector)

  function readScroll() {
    const sc = scroller()
    if (!sc) return null
    if (sc.scrollHeight - sc.scrollTop - sc.clientHeight <= PINNED_SLACK_PX) return {pinned: true}
    const top = sc.getBoundingClientRect().top
    for (const row of sc.querySelectorAll(rowSelector)) {
      const r = row.getBoundingClientRect()
      if (r.bottom > top + 1) return {pinned: false, id: row.getAttribute("data-message-id"), offset: r.top - top}
    }
    return null
  }

  function readFocus() {
    const el = doc.activeElement
    if (!el || el === doc.body || !el.id) return null
    return {id: el.id, selection: readSelection(el, win)}
  }

  function snapshot() {
    snap = {scroll: readScroll(), focus: readFocus()}
    return snap
  }

  function findRow(sc, id) {
    for (const row of sc.querySelectorAll(rowSelector)) if (row.getAttribute("data-message-id") === id) return row
    return null
  }

  function applyScroll(s) {
    const sc = scroller()
    if (!sc || !s) return
    if (s.pinned) {
      sc.scrollTop = sc.scrollHeight
      return
    }
    const row = findRow(sc, s.id)
    if (!row) return
    const shift = row.getBoundingClientRect().top - sc.getBoundingClientRect().top - s.offset
    if (shift !== 0) sc.scrollTop = sc.scrollTop + shift
  }

  function applyFocus(f) {
    if (!f) return
    const el = doc.getElementById(f.id)
    if (!el || typeof el.focus !== "function") return
    // Still focused: never blur and refocus (iOS keyboard flicker), and the
    // caret is where the person left it.
    if (doc.activeElement === el) return
    // Focus moved to something else on purpose while offline: leave it.
    if (doc.activeElement && doc.activeElement !== doc.body) return
    el.focus({preventScroll: true})
    writeSelection(el, f.selection, doc, win)
  }

  function restore() {
    const s = snap
    snap = null
    for (const t of timers) clearTimer(t)
    timers = []
    if (!s) return
    restoredAt = Date.now()
    gestureAt = 0
    applyFocus(s.focus)
    for (const ms of resettleMs) {
      timers.push(
        setTimer(() => {
          if (gestureAt) return
          applyScroll(s.scroll)
        }, ms),
      )
    }
  }

  // A person scrolling ends the re-apply window at once.
  const onGesture = () => {
    if (restoredAt) gestureAt = Date.now()
  }
  for (const t of ["wheel", "touchmove", "keydown", "pointerdown"]) {
    win.addEventListener(t, onGesture, {capture: true, passive: true})
  }

  return {
    snapshot,
    restore,
    pending: () => snap,
    dispose() {
      for (const t of timers) clearTimer(t)
      for (const t of ["wheel", "touchmove", "keydown", "pointerdown"]) win.removeEventListener(t, onGesture, {capture: true})
    },
  }
}
