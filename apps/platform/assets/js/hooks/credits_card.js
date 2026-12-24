// The Burrow credits card (PlatformWeb.Components.CreditsCard, task 01a29583
// stage 4).
//
// 1. When the page becomes visible again it says so: a purchase may have been
//    paid in another window or in the system browser meanwhile. The server looks
//    at most once in 5 seconds.
// 2. When an update takes the focus away from the card (the buy link gives way
//    to "Confirming your payment"), the focus goes to the first of `data-focus`'s
//    ids on the page. An update can also MOVE the card, which blurs what had the
//    focus before any callback runs, so the card remembers it from `focusin`.

/**
 * What to focus after an update, or null to leave the focus alone. `had` is the
 * element in the card that had it.
 */
export function focusAfter(had, ids, doc = document) {
  if (!had || (doc.activeElement && doc.activeElement !== doc.body)) return null
  if (had.isConnected) return had
  for (const id of ids.split(" ")) {
    const el = id && doc.getElementById(id)
    if (el) return el
  }
  return null
}

export const CreditsCard = {
  mounted() {
    this.onVisible = () => {
      if (document.visibilityState === "visible") this.pushEvent("credits_visible", {})
    }
    this.onFocusIn = ({target}) => { this.had = this.el.contains(target) ? target : null }
    // The reader left the card for nothing: once a running update is through.
    this.onFocusOut = () => queueMicrotask(() => {
      if (document.activeElement === document.body) this.had = null
    })
    document.addEventListener("visibilitychange", this.onVisible)
    document.addEventListener("focusin", this.onFocusIn)
    document.addEventListener("focusout", this.onFocusOut)
  },

  // The page may have become visible before the connection was back.
  reconnected() {
    this.onVisible()
  },

  updated() {
    focusAfter(this.had, this.el.dataset.focus || "")?.focus()
  },

  destroyed() {
    document.removeEventListener("visibilitychange", this.onVisible)
    document.removeEventListener("focusin", this.onFocusIn)
    document.removeEventListener("focusout", this.onFocusOut)
  },
}
