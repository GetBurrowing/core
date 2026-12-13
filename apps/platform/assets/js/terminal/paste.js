// Multi-line paste guard. Acts in the browser on the user's own clipboard text
// BEFORE anything is sent; it never looks at what the terminal prints.

/** Number of lines in pasted text: a trailing line break ends a line, it does not start one. */
export function countLines(text) {
  if (typeof text !== "string" || text === "") return 0
  const parts = text.split(/\r\n|\r|\n/)
  if (parts[parts.length - 1] === "") parts.pop()
  return parts.length
}

/** More than one line runs more than one command, so it asks first. */
export const needsConfirm = (text) => countLines(text) > 1

export const confirmText = (text) => `Paste ${countLines(text)} lines into your terminal?`

/**
 * The one paste path, shared by the native paste event and the Paste button.
 * More than one line asks first (`confirm(text)` resolves true or false); then
 * the text goes in as typed input through `term.paste`. Resolves true when it
 * was pasted. Injected so node tests drive the same function the page uses.
 * `getTerm()` and `getMode()` are read on every call, because xterm is created
 * only once a session connects and the mode changes under it.
 */
export function createGuardedPaste({ getTerm, getMode, confirm }) {
  return async (text) => {
    const term = getTerm()
    if (!term || getMode() !== "rw" || typeof text !== "string" || text === "") return false
    if (needsConfirm(text) && !(await confirm(text))) return false
    term.paste(text)
    return true
  }
}
