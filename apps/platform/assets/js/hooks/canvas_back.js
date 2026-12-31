/**
 * CanvasBack — the phone "Back" on the standalone /canvases/:id page
 * (task 01a2ba1f stage 3).
 *
 * The link's href is the server's destination (`assign_close_path/3`: the
 * canvas's space for a member, else /chat), which is right for a pasted link
 * opened in a fresh tab. When the viewer reached the canvas from another
 * Burrow page in this tab, Back should return THERE instead, so the click
 * becomes `history.back()`.
 *
 * Goes back only when all of these hold, otherwise the href navigates:
 *   - `history.length > 1` (there is an entry to go back to);
 *   - `document.referrer` is same-origin;
 *   - the referrer is not a sign-in page (`/auth/…`, `/dev/login`). An
 *     unauthenticated direct link goes through sign-in and lands here with
 *     the sign-in page as referrer; going back to it would loop into sign-in
 *     rather than reach an established Burrow destination;
 *   - the referrer is not this same page (a reload).
 * Modified clicks (new tab, etc.) are left to the browser.
 *
 * Tiny on purpose: it ships in app.js.
 */

const SIGN_IN = /^\/(auth\/|dev\/login(\/|$))/

export function shouldGoBack(win = globalThis.window, doc = globalThis.document) {
  if (!(win?.history?.length > 1)) return false
  let ref
  try {
    ref = new URL(doc?.referrer || "")
  } catch (_e) {
    return false
  }
  if (ref.origin !== win.location.origin) return false
  if (SIGN_IN.test(ref.pathname)) return false
  return ref.pathname !== win.location.pathname
}

export default {
  mounted() {
    this.onClick = (e) => {
      if (e.defaultPrevented || e.button > 0) return
      if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return
      if (!shouldGoBack(window, document)) return
      e.preventDefault()
      window.history.back()
    }
    this.el.addEventListener("click", this.onClick)
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick)
  },
}
