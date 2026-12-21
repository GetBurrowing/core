import {guardOffline} from "../lib/offline_guard"
// InviteSearchEnter (task 01a192d6 stage 3; search on input, task 01a27b4f).
//
// Two jobs on the invite search box:
//
// 1. SEARCH on every text change. The box used to search on `phx-keyup`,
//    so text that arrives with no key events never searched: tapping an iOS
//    QuickType suggestion, autocorrect, dictation, paste and autofill all
//    fire `input` and no `keyup`, and the box read the text with no
//    dropdown. The hook listens for `input` instead, debounced 120 ms (the
//    value `phx-debounce` had), and pushes the control's `data-search-event`
//    with `{value}`. While an IME composition is open nothing is pushed; the
//    finished text is pushed once on `compositionend`. A hook rather than
//    `phx-change` because the calendar editor's box is an UNNAMED input
//    inside another form and the details panel's box is in no form at all.
//
// 2. Enter commits the highlighted dropdown option. Without this, Enter
//    inside the create sheet's form submits the whole form and the typed
//    address is silently dropped.
//
// Enter pushes the RAW typed value rather than clicking a rendered option:
// the dropdown only exists after the 120ms-debounced search round trip, so
// a fast type-then-Enter would find no option to click. The server
// re-resolves the value and stages the option the dropdown would highlight.

export const SEARCH_DEBOUNCE_MS = 120

// The input keeps focus after Enter, and LiveView does not overwrite a
// focused input's value, so the server emptying its query does not empty the
// box. The server replies `staged: true` when it staged something; only then
// is the box cleared, so a refused or ambiguous Enter keeps what was typed.
export function clearIfStaged(el, reply) {
  if (reply && reply.staged) el.value = ""
}

// A TAP on a dropdown row is a plain `phx-click`, so it has no reply to
// clear the box with; the server pushes `invite-search:clear` instead
// (task 01a199ac). The payload names the input it means: the detail panel's
// control uses this hook too, and its box must not clear when a create-sheet
// invite is staged.
export function clearIfTargeted(el, payload) {
  if (payload && payload.id === el.id) el.value = ""
}

// Enter also drops a search still waiting on its debounce: the commit
// re-resolves the same text, and a late search landing after the server
// emptied its query would reopen the dropdown for a person just staged.
export function handleEnter(hook, e) {
  if (e.key !== "Enter" || e.isComposing) return false
  e.preventDefault()
  if (guardOffline()) return true
  cancelSearch(hook)
  const target = hook.el.getAttribute("phx-target")
  hook.pushEventTo(
    target || hook.el,
    hook.el.dataset.commitEvent,
    { value: hook.el.value },
    (reply) => clearIfStaged(hook.el, reply),
  )
  return true
}

function pushSearch(hook) {
  const target = hook.el.getAttribute("phx-target")
  hook.pushEventTo(target || hook.el, hook.el.dataset.searchEvent, { value: hook.el.value })
}

function cancelSearch(hook) {
  if (hook.searchTimer) clearTimeout(hook.searchTimer)
  hook.searchTimer = null
}

function scheduleSearch(hook) {
  cancelSearch(hook)
  hook.searchTimer = setTimeout(() => {
    hook.searchTimer = null
    pushSearch(hook)
  }, SEARCH_DEBOUNCE_MS)
}

// An `input` from a key, a QuickType tap, autocorrect, dictation, paste or
// autofill alike. Inside an open composition the text is not final yet.
export function handleInput(hook, e) {
  if (e && e.isComposing) return false
  scheduleSearch(hook)
  return true
}

// The composition's finished text, pushed once. Some engines also fire a
// final non-composing `input` after this; the shared debounce timer folds
// the two into one push.
export function handleCompositionEnd(hook) {
  scheduleSearch(hook)
  return true
}

// Enter's KEYUP used to be swallowed here so it never reached the old
// `phx-keyup` search binding. The box has no keyup binding any more and
// Enter changes no text, so it fires no `input`: that guard was dead and is
// gone.

const InviteSearchEnter = {
  mounted() {
    this.searchTimer = null
    this.onKeydown = (e) => handleEnter(this, e)
    this.onInput = (e) => handleInput(this, e)
    this.onCompositionEnd = () => handleCompositionEnd(this)
    this.el.addEventListener("keydown", this.onKeydown)
    this.el.addEventListener("input", this.onInput)
    this.el.addEventListener("compositionend", this.onCompositionEnd)
    this.handleEvent("invite-search:clear", (payload) => clearIfTargeted(this.el, payload))
  },

  destroyed() {
    cancelSearch(this)
    this.el.removeEventListener("keydown", this.onKeydown)
    this.el.removeEventListener("input", this.onInput)
    this.el.removeEventListener("compositionend", this.onCompositionEnd)
  },
}

export default InviteSearchEnter
