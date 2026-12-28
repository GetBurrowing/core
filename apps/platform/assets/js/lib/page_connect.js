// The page's half of the server's `page_connect` log line (task 01a2ad34;
// server half: Platform.Telemetry.PageConnectLog; operator note:
// docs/operations/page-connections.md). Three connect params:
//
//   pc_mark   12 hex characters made once per page load, so the log can tell
//             one page connecting five times from five pages. It is held in
//             this closure only: never in storage, a cookie, the page's address, the DOM,
//             `window` or the console, and it is tied to no person or sign-in.
//   pc_n      1 plus the number of times this page's socket has OPENED. The
//             socket's params function is also read on every LiveView join,
//             so the count comes from the open event, not from the reads.
//   pc_shell  "app" when the page runs inside the native app's shell. A
//             self-report, for counting only. Read at each call, because the
//             bridge may arrive after this module is created.
export const MARK_RE = /^[0-9a-f]{12}$/
export const MAX_CONNECT_N = 999

export function createPageConnect({crypto = globalThis.crypto, win = globalThis.window} = {}) {
  let mark = null
  let opens = 0
  let watched = false

  // No crypto, no mark: a guessable or fixed stand-in would merge pages.
  try {
    const hex = Array.from(crypto.getRandomValues(new Uint8Array(6)), (byte) => byte.toString(16).padStart(2, "0")).join("")
    if (MARK_RE.test(hex)) mark = hex
  } catch (_error) {
    mark = null
  }

  return {
    params() {
      const params = {}
      if (mark) params.pc_mark = mark
      params.pc_n = Math.min(opens + 1, MAX_CONNECT_N)
      try {
        if (win?.Capacitor?.isNativePlatform?.() === true) params.pc_shell = "app"
      } catch (_error) {
        // A bridge that throws is not a shell we can vouch for: no key.
      }
      return params
    },

    watch(socket) {
      if (watched) return
      watched = true
      socket.onOpen(() => {
        opens += 1
      })
    },
  }
}
