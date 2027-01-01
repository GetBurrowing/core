// Sheet hook — focus management, Escape-to-close, focus-trap, and (opt-in)
// swipe-down-to-close.
// Component: lib/platform_web/components/sheet.ex
// Spec: docs/design-system/components/sheet.md §2
//
// The soft keyboard: every sheet attaches the shared `watchKeyboard` while it
// is mounted, so `data-keyboard-open`, `--keyboard-inset` and
// `--visual-viewport-h` are on <html> on every page, not only in chat. The
// phone rule in app.css lifts a bottom sheet's panel above the keyboard and
// clamps it to the visible height. The watcher is reference-counted, so this
// coexists with ChatDock's own attach.

import { watchKeyboard } from "../lib/keyboard_inset.js"

// A node the browser actually lays out. `checkVisibility` is in every engine
// this app supports; where it is missing (the node test shims) every node
// counts as visible, which is the behaviour before the check existed.
const visible = (node) =>
  !node || typeof node.checkVisibility !== "function" || node.checkVisibility()

// Where focus stood when the sheet opened. A click on a button does not
// focus it in Safari or Firefox on macOS, so activeElement is often the body:
// then the sheet's `data-return-focus` selector (its trigger) is the target.
// A real element (a pill clicked in Chrome, or #mic still holding focus)
// always wins, so focus goes back exactly where it was.
const focusOrigin = (el) => {
  const active = document.activeElement
  if (active && active !== document.body) return active
  const selector = el.dataset.returnFocus
  return (selector && document.querySelector(selector)) || active || null
}

// Whether the sheet was opened from the keyboard: the element holding focus
// shows its focus ring. A tap, a click, or the iOS app's native tab bar (which
// opens the More sheet from outside the page, so WebKit has seen no pointer
// input) leaves nothing focus-visible, and the first row then takes focus
// WITHOUT a ring. Plain `focus()` there matched `:focus-visible` in WebKit and
// painted the ring round the first row on every open. Engines that do not
// know the `focusVisible` option ignore it and keep their own heuristic.
const openedByKeyboard = () => {
  const active = document.activeElement
  if (!active || active === document.body || typeof active.matches !== "function") return false
  try {
    return active.matches(":focus-visible")
  } catch (_e) {
    return false
  }
}

// Masters' threshold (master-mobile.html v3 :802-806): a downward drag of MORE
// than this many pixels closes; anything shorter snaps back.
export const SWIPE_CLOSE_PX = 60

const Sheet = {
  mounted() {
    this.previousFocus = null

    this.handleEscape = (e) => {
      if (e.key === "Escape" && this.el.dataset.open === "true") {
        this._pushClose()
      }
    }

    this.handleFocusTrap = (e) => {
      if (this.el.dataset.open !== "true") return
      // Only what is laid out: a handle hidden at a breakpoint (a popover has
      // none) must not be the trap's first or last stop, or Tab walks out.
      const focusable = Array.from(
        this.el.querySelectorAll(
          'button, [href], input, select, textarea, [tabindex]:not([tabindex="-1"])'
        )
      ).filter(visible)
      if (focusable.length === 0) return
      const first = focusable[0]
      const last = focusable[focusable.length - 1]
      if (e.key === "Tab") {
        if (e.shiftKey && document.activeElement === first) {
          e.preventDefault()
          last.focus()
        } else if (!e.shiftKey && document.activeElement === last) {
          e.preventDefault()
          first.focus()
        }
      }
    }

    document.addEventListener("keydown", this.handleEscape)
    this.el.addEventListener("keydown", this.handleFocusTrap)
    this._setupSwipe()
    this._unwatchKeyboard = watchKeyboard()

    // If the sheet boots open (rare but valid), still grab focus.
    if (this.el.dataset.open === "true") {
      this._captureFocusInto()
    }
  },

  updated() {
    if (this.el.dataset.open === "true" && !this.previousFocus) {
      this._captureFocusInto()
    } else if (this.el.dataset.open === "false" && this.previousFocus) {
      const target = this.previousFocus
      this.previousFocus = null
      // Defer one frame so the close-button blur doesn't steal it back.
      requestAnimationFrame(() => {
        try { target.focus() } catch (_e) { /* trigger may have unmounted */ }
      })
    }
  },

  destroyed() {
    this._restoreFocusOnUnmount()
    if (this._unwatchKeyboard) {
      this._unwatchKeyboard()
      this._unwatchKeyboard = null
    }
    document.removeEventListener("keydown", this.handleEscape)
    this.el.removeEventListener("keydown", this.handleFocusTrap)
    if (this.swipePanel) {
      this.swipePanel.removeEventListener("pointerdown", this.handleSwipeStart)
      this.swipePanel.removeEventListener("pointermove", this.handleSwipeMove)
      this.swipePanel.removeEventListener("pointerup", this.handleSwipeEnd)
      this.swipePanel.removeEventListener("pointercancel", this.handleSwipeCancel)
      this.swipePanel = null
    }
    this.swipe = null
  },

  // The one close path: Escape and swipe both push `on_close` exactly this way.
  // A sheet rendered inside a LiveComponent must close INTO that component —
  // `pushEvent` would land on the parent LiveView, which no longer carries the
  // handler. `data-on-close-target` is set by `sheet/1` whenever
  // `on_close_target` is given (task 01a008f6 st. 2).
  _pushClose() {
    const target = this.el.dataset.onCloseTarget
    if (target) {
      this.pushEventTo(target, this.el.dataset.onClose)
    } else {
      this.pushEvent(this.el.dataset.onClose)
    }
  },

  _reducedMotion() {
    return (
      typeof window !== "undefined" &&
      typeof window.matchMedia === "function" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches
    )
  },

  // Swipe-down-to-close (task 01a1557a-807f stage 4), only when the sheet
  // opted in with `swipe_dismiss` (`data-swipe-dismiss="true"`). A drag starts
  // on the handle, or anywhere on the panel while `.sheet-body` is scrolled to
  // its top; a drag that begins while the list is scrolled belongs to the list.
  // The panel follows the finger downward (not under reduced motion); release
  // past SWIPE_CLOSE_PX closes through `_pushClose`, otherwise it snaps back.
  // Upward movement never moves the panel and never closes.
  _setupSwipe() {
    if (this.el.dataset.swipeDismiss !== "true") return
    const panel = this.el.querySelector(".sheet-panel")
    if (!panel) return
    this.swipePanel = panel
    this.swipe = null

    const reset = () => {
      panel.style.transform = ""
      panel.style.transition = ""
    }

    this.handleSwipeStart = (e) => {
      if (this.el.dataset.open !== "true") return
      if (e.pointerType === "mouse" && e.button !== 0) return
      // Dragging a slider's thumb is not a swipe, however far it strays.
      if (e.target?.type === "range") return
      // No visible drag affordance (a popover hides the handle): no swipe.
      if (!visible(this.el.querySelector(".sheet-handle-button"))) return
      const onHandle =
        e.target && typeof e.target.closest === "function"
          ? e.target.closest(".sheet-handle-button, .sheet-handle")
          : null
      const body = this.el.querySelector(".sheet-body")
      if (!onHandle && body && body.scrollTop > 0) return
      this.swipe = { startY: e.clientY, dy: 0, pointerId: e.pointerId }
    }

    this.handleSwipeMove = (e) => {
      if (!this.swipe || e.pointerId !== this.swipe.pointerId) return
      const dy = Math.max(0, e.clientY - this.swipe.startY)
      this.swipe.dy = dy
      if (this._reducedMotion()) return
      panel.style.transition = "none"
      panel.style.transform = dy > 0 ? `translateY(${dy}px)` : ""
    }

    this.handleSwipeEnd = (e) => {
      if (!this.swipe || e.pointerId !== this.swipe.pointerId) return
      const dy = Math.max(0, e.clientY - this.swipe.startY)
      this.swipe = null
      reset()
      if (dy > SWIPE_CLOSE_PX) this._pushClose()
    }

    this.handleSwipeCancel = () => {
      this.swipe = null
      reset()
    }

    panel.addEventListener("pointerdown", this.handleSwipeStart)
    panel.addEventListener("pointermove", this.handleSwipeMove)
    panel.addEventListener("pointerup", this.handleSwipeEnd)
    panel.addEventListener("pointercancel", this.handleSwipeCancel)
  },

  // A sheet rendered under `:if` never sees data-open flip to "false": closing
  // it removes the node, so updated() never runs its restore and focus falls
  // to <body> (task 01a1ecb3 stage 4, the Goals Change coach sheet). Restore
  // here instead, but only when the origin is still in the document (a page
  // navigation tears both down) and nothing else has taken focus by the next
  // frame (a sheet mounted in the same patch keeps the focus it grabbed).
  _restoreFocusOnUnmount() {
    const target = this.previousFocus
    this.previousFocus = null
    if (!target || target === document.body || target.isConnected === false) return
    requestAnimationFrame(() => {
      const active = document.activeElement
      if (active && active !== document.body) return
      if (target.isConnected === false) return
      try { target.focus() } catch (_e) { /* trigger may have unmounted */ }
    })
  },

  _captureFocusInto() {
    const keyboard = openedByKeyboard()
    this.previousFocus = focusOrigin(this.el)
    const first = this.el.querySelector(
      'button:not([aria-label="Close"]), [href], input, textarea, select'
    )
    if (first) first.focus({ focusVisible: keyboard })
  }
}

export default Sheet
