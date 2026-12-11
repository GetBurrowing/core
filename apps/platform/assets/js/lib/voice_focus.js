// The Voice tab's capability states (task 01a23353 stages 4-5): focus moves
// to the selector the server names for the new state (`phx:voice_focus`)
// when the control that held it was removed (Try again, Connect your AI,
// Talk to <Other>, or V1's focused status line), and onto the mic on
// entering V0 when nothing holds focus. Focus held anywhere else stays put.
//
// The move waits one animation frame so the patched DOM is in place. Two
// state changes can land in that frame (V4 -> V1 -> V4 when the check
// answers fast), so the TARGET is kept pending and read when the frame
// runs: a later event replaces it instead of being dropped, and focus never
// goes to a node that the second patch removed.
export function installVoiceFocus({ win = window, doc = document, raf } = {}) {
  // A frame, with a timer behind it: a page in a background tab runs no
  // animation frames, and the move must not wait for the tab to show.
  // `move` runs once per target (it clears `pending`), so the later of the
  // two finds nothing to do.
  const schedule =
    raf ||
    (cb => {
      if (typeof requestAnimationFrame === "function") requestAnimationFrame(cb)
      setTimeout(cb, 100)
    })

  let stateHadFocus = false
  let pending = null

  const inState = t => !!(t && typeof t.closest === "function" && t.closest("#voice-state"))

  doc.addEventListener("focusin", e => {
    stateHadFocus = inState(e.target)
  })

  // A press on a state control counts too: a window that does not hold
  // system focus (a background browser window, an automation harness)
  // fires no focusin, but the control the press removes still had focus.
  doc.addEventListener(
    "click",
    e => {
      if (inState(e.target)) stateHadFocus = true
    },
    true
  )

  const lost = () => !doc.activeElement || doc.activeElement === doc.body

  const move = () => {
    const selector = pending
    pending = null
    const el = selector && doc.querySelector(selector)
    if (el && typeof el.focus === "function") {
      el.focus()
      // Focus this put into the state block is the state block's, whether or
      // not the window fired focusin for it.
      if (inState(el)) stateHadFocus = true
    }
  }

  win.addEventListener("phx:voice_focus", e => {
    const selector = e.detail && e.detail.selector
    if (!selector) return

    // A move is already queued for this frame: the newest state wins.
    if (pending) {
      pending = selector
      return
    }

    if (!lost() || (selector !== "#mic" && !stateHadFocus)) return
    stateHadFocus = false
    pending = selector
    schedule(move)
  })
}
