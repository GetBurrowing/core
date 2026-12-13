/**
 * FlashAutoDismiss — a server flash clears itself (task 01a23377 stage 2).
 *
 * Nothing used to clear a server flash, so a toast stayed up until someone
 * hit its close control, which in the iOS app sat under the status bar.
 * After FLASH_DISMISS_MS the hook runs the container's own phx-click
 * (`lv:clear-flash` + hide), the same command the close control runs, so
 * the server's flash and the DOM agree.
 *
 * Hover or focus inside the toast holds it; leaving starts the delay again.
 * A patch that changes the message starts the delay again; one that keeps
 * it leaves the running delay alone. Only the server flashes (#flash-info,
 * #flash-error) carry the hook: the reconnect toasts belong to the app.js
 * reconnect controller.
 */
export const FLASH_DISMISS_MS = 6000

const FlashAutoDismiss = {
  mounted() {
    this.hover = false
    this.focus = false
    this.text = this.message()
    this.onEnter = () => {
      this.hover = true
      this.arm()
    }
    this.onLeave = () => {
      this.hover = false
      this.arm()
    }
    this.onFocusIn = () => {
      this.focus = true
      this.arm()
    }
    this.onFocusOut = (e) => {
      if (e && e.relatedTarget && this.el.contains(e.relatedTarget)) return
      this.focus = false
      this.arm()
    }
    this.el.addEventListener("mouseenter", this.onEnter)
    this.el.addEventListener("mouseleave", this.onLeave)
    this.el.addEventListener("focusin", this.onFocusIn)
    this.el.addEventListener("focusout", this.onFocusOut)
    this.arm()
  },

  updated() {
    const text = this.message()
    if (text === this.text) return
    this.text = text
    this.arm()
  },

  destroyed() {
    this.clear()
    this.el.removeEventListener("mouseenter", this.onEnter)
    this.el.removeEventListener("mouseleave", this.onLeave)
    this.el.removeEventListener("focusin", this.onFocusIn)
    this.el.removeEventListener("focusout", this.onFocusOut)
  },

  message() {
    return (this.el.textContent || "").trim()
  },

  clear() {
    if (this.timer) clearTimeout(this.timer)
    this.timer = null
  },

  // (Re)start the delay, unless the reader is holding the toast.
  arm() {
    this.clear()
    if (this.hover || this.focus || this.el.hidden) return
    this.timer = setTimeout(() => this.dismiss(), FLASH_DISMISS_MS)
  },

  dismiss() {
    this.timer = null
    if (this.hover || this.focus) return
    const command = this.el.getAttribute("phx-click")
    if (command) this.liveSocket.execJS(this.el, command)
  },
}

export default FlashAutoDismiss
