// The composer's next-message suggestion (task 01a2b499): the decisions and
// the DOM wiring, kept free of LiveView and of mention_field.js so vitest
// (plain node, no jsdom) can drive it with fake elements. Bundled into the
// `compose_suggestion` island (js/compose_suggestion_island.js), NOT app.js;
// js/hooks/compose_suggestion.js loads it when a suggestion first arrives.
//
// Fine pointer: the suggestion is ghost text in the EMPTY, focused field,
// painted by CSS from `data-suggestion` (`.compose-field[data-suggestion]`
// in app.css), so it never touches what the person types.
//   Tab              puts the suggestion in the field to edit.
//   Enter            sends only what is IN the field. With the field empty
//                    and a suggestion showing it sends nothing and inserts
//                    nothing (ENTER_SENDS_SUGGESTION below is false).
//   anything else    (a character, Backspace, an arrow, Escape), a paste or
//                    any input dismisses it until the next suggestion.
// Touch (coarse pointer, no Tab): a chip in the host element instead; a tap
// puts the suggestion in the field.

// THE ENTER SWITCH. false (the reviewed safety behaviour): Enter on an empty
// box never sends the suggestion; Tab or the chip must put it in the box
// first, and Enter then sends what the person can see in it. true: Enter on
// the empty box fills it with the suggestion and lets ComposeInput send it.
// Both sides are covered in test/hooks/compose_suggestion.test.js.
export const ENTER_SENDS_SUGGESTION = false;

const MODIFIER_KEYS = new Set([
  "Shift",
  "Control",
  "Alt",
  "Meta",
  "CapsLock",
  "Fn",
  "OS",
  "Hyper",
  "Super",
]);

// What a keydown does while a suggestion may be showing. `visible` is true
// only when there is a suggestion, the field is empty and the device paints
// ghost text (fine pointer). Returns "accept" | "send" | "dismiss" | "none".
export function keyAction(e, { visible, enterSends = ENTER_SENDS_SUGGESTION }) {
  if (!visible) return "none";
  if (e.isComposing) return "dismiss";
  if (MODIFIER_KEYS.has(e.key)) return "none";

  if (e.key === "Tab") {
    return !e.shiftKey && !e.altKey && !e.metaKey && !e.ctrlKey ? "accept" : "none";
  }

  if (e.key === "Enter") {
    // Off (the default): Enter is left entirely to ComposeInput, which sends
    // nothing from an empty box; the suggestion stays as it was.
    if (!enterSends) return "none";
    // Shift+Enter is a line break in this composer, never a send.
    return e.shiftKey || e.altKey ? "dismiss" : "send";
  }

  return "dismiss";
}

function defaultPlaceCaretAtEnd(field) {
  const doc = field.ownerDocument;
  const win = doc && doc.defaultView;
  if (!doc || !win || !doc.createRange || !win.getSelection) return;
  const range = doc.createRange();
  range.selectNodeContents(field);
  range.collapse(false);
  const sel = win.getSelection();
  sel.removeAllRanges();
  sel.addRange(range);
}

function makeInputEvent() {
  return typeof Event === "function" ? new Event("input", { bubbles: true }) : { type: "input" };
}

export class SuggestionController {
  // `field` is the composer's contenteditable; `host` is #compose-suggestion
  // (the chip's parent on touch). `opts.serialize(field)` reads the field's
  // text and `opts.hydrate(field, text)` writes it (lib/mention_field.js in
  // the app). `opts.coarse` is the touch flag.
  constructor(field, host, opts) {
    this.field = field;
    this.host = host;
    this.serialize = opts.serialize;
    this.hydrate = opts.hydrate;
    this.coarse = !!opts.coarse;
    this.enterSends = opts.enterSends === undefined ? ENTER_SENDS_SUGGESTION : !!opts.enterSends;
    this.doc = opts.doc || (typeof document !== "undefined" ? document : null);
    this.placeCaretAtEnd = opts.placeCaretAtEnd || defaultPlaceCaretAtEnd;
    this.text = null;
    this.key = null;
    this.dismissedKey = null;
    this.chip = null;

    this._onKeydown = (e) => this.onKeydown(e);
    this._onDismiss = () => this.dismiss();
    this._onInput = () => {
      if (!this.fieldEmpty()) this.dismiss();
    };
  }

  attach() {
    // Capture: at the target, capture listeners run before ComposeInput's
    // own keydown listener, so Tab is taken before anything else sees it
    // and Enter fills the field before ComposeInput sends it.
    this.field.addEventListener("keydown", this._onKeydown, true);
    this.field.addEventListener("paste", this._onDismiss, true);
    this.field.addEventListener("input", this._onInput);
    return this;
  }

  detach() {
    this.field.removeEventListener("keydown", this._onKeydown, true);
    this.field.removeEventListener("paste", this._onDismiss, true);
    this.field.removeEventListener("input", this._onInput);
    this.clear();
  }

  // A suggestion from the server (or none). One the person already
  // dismissed stays dismissed: the key names the message it follows.
  set(text, key) {
    if (!text || (key && key === this.dismissedKey)) {
      this.text = null;
      this.key = key || null;
    } else {
      this.text = text;
      this.key = key || null;
    }
    this.render();
  }

  fieldEmpty() {
    return (this.serialize(this.field) || "") === "";
  }

  // What the CSS paints from: `:empty`. A field that serializes to "" but
  // still holds a stray <br> or empty text node is not `:empty`, so no ghost
  // shows there, and Enter must not send a suggestion nobody can see.
  painted() {
    const f = this.field;
    return typeof f.matches !== "function" || f.matches(":empty");
  }

  // Ghost text is on screen: a suggestion, an empty field, a fine pointer.
  visible() {
    return !this.coarse && !!this.text && this.fieldEmpty() && this.painted();
  }

  onKeydown(e) {
    switch (keyAction(e, { visible: this.visible(), enterSends: this.enterSends })) {
      case "accept":
        e.preventDefault();
        if (e.stopImmediatePropagation) e.stopImmediatePropagation();
        this.accept();
        return "accept";
      case "send":
        // Fill only. The event is left to run on to ComposeInput, whose
        // Enter handler sends what is now in the field.
        this.fill();
        return "send";
      case "dismiss":
        this.dismiss();
        return "dismiss";
      default:
        return "none";
    }
  }

  // Write the suggestion into the field and tell ComposeInput (its `input`
  // listener serializes the field into the form and enables Send).
  fill() {
    const text = this.text;
    if (!text) return null;
    this.dismissedKey = this.key;
    this.text = null;
    this.render();
    this.hydrate(this.field, text);
    this.placeCaretAtEnd(this.field);
    this.field.dispatchEvent(makeInputEvent());
    return text;
  }

  accept() {
    const text = this.fill();
    if (text && this.field.focus) this.field.focus();
    return text;
  }

  dismiss() {
    if (this.text === null && !this.chip && !this.field.hasAttribute("data-suggestion")) return;
    if (this.key) this.dismissedKey = this.key;
    this.text = null;
    this.render();
  }

  clear() {
    this.text = null;
    this.render();
  }

  render() {
    const ghost = !this.coarse && this.text;
    if (ghost) {
      // Clear a semantically empty field's leftovers (ComposeInput's `_emit`
      // does the same) so `:empty` applies and the ghost can show.
      if (!this.painted() && this.fieldEmpty() && this.field.firstChild) {
        while (this.field.firstChild) this.field.removeChild(this.field.firstChild);
      }
      if (this.field.getAttribute("data-suggestion") !== this.text) {
        this.field.setAttribute("data-suggestion", this.text);
      }
    } else if (this.field.hasAttribute("data-suggestion")) {
      this.field.removeAttribute("data-suggestion");
    }

    const chip = this.coarse && this.text && this.fieldEmpty();
    if (chip) this.showChip();
    else this.removeChip();
  }

  showChip() {
    if (!this.doc || !this.host) return;
    if (!this.chip) {
      const button = this.doc.createElement("button");
      button.type = "button";
      button.setAttribute("data-role", "compose-suggestion-chip");
      button.className = "compose-suggestion-chip";
      button.addEventListener("mousedown", (e) => e.preventDefault());
      button.addEventListener("click", (e) => {
        e.preventDefault();
        this.accept();
      });
      this.host.appendChild(button);
      this.chip = button;
    }
    this.chip.textContent = this.text;
    this.chip.setAttribute("aria-label", `Use suggestion: ${this.text}`);
  }

  removeChip() {
    if (!this.chip) return;
    if (this.chip.parentNode) this.chip.parentNode.removeChild(this.chip);
    this.chip = null;
  }
}
