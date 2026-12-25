// A dialog whose content changes by itself (task 01a29583). When a change takes away
// what had the focus, the focus goes to the element with the same id in the new
// content, else to the first of `data-focus`'s ids on the page. Anything that still
// has the focus keeps it, and a reader who had it nowhere isn't pulled in.
import {focusAfter} from "./credits_card"

export function keepFocus(had, ids, doc = document) {
  return focusAfter(had, had && had.id ? `${had.id} ${ids}` : ids, doc)
}

export const KeepFocus = {
  mounted() {
    this.onFocusIn = ({target}) => { this.had = this.el.contains(target) ? target : null }
    // The reader left for nothing: once a running update is through.
    this.onFocusOut = () => queueMicrotask(() => {
      if (document.activeElement === document.body) this.had = null
    })
    if (this.el.contains(document.activeElement)) this.had = document.activeElement
    document.addEventListener("focusin", this.onFocusIn)
    document.addEventListener("focusout", this.onFocusOut)
  },

  updated() {
    keepFocus(this.had, this.el.dataset.focus || "")?.focus()
  },

  destroyed() {
    document.removeEventListener("focusin", this.onFocusIn)
    document.removeEventListener("focusout", this.onFocusOut)
  },
}
