// Sheets: the browser half of the grid. Core's PluginHook imports this
// module and calls `hooks.Grid` with `this` bound to the LiveView hook.
//
// The server owns every value (it stores cells and evaluates =SUM). This
// script owns selection, editing, the formula bar, the save status, the
// live wire (a formula's range outlined, one wash on its result when it
// changes) and the polite announcement of a changed total.

export const COLS = ["A", "B", "C", "D", "E", "F", "G", "H"]
export const ROWS = 20

// "B7" -> {col: 1, row: 7}; null for anything outside A1..H20.
export function parseAddr(addr) {
  const m = /^([A-H])([1-9]|1[0-9]|20)$/.exec(String(addr || ""))
  return m ? { col: COLS.indexOf(m[1]), row: Number(m[2]) } : null
}

export function addrOf(col, row) {
  return COLS[col] + String(row)
}

// Moves an address by (dc, dr), clamped to the sheet.
export function move(addr, dc, dr) {
  const p = parseAddr(addr) || { col: 0, row: 1 }
  const col = Math.min(COLS.length - 1, Math.max(0, p.col + dc))
  const row = Math.min(ROWS, Math.max(1, p.row + dr))
  return addrOf(col, row)
}

// "B2:B6" (or "B2") -> every address inside, row by row. [] when invalid.
export function rangeAddrs(range) {
  const [a, b = a] = String(range || "").split(":")
  const p = parseAddr(a)
  const q = parseAddr(b)
  if (!p || !q) return []
  const out = []
  for (let r = Math.min(p.row, q.row); r <= Math.max(p.row, q.row); r++) {
    for (let c = Math.min(p.col, q.col); c <= Math.max(p.col, q.col); c++) {
      out.push(addrOf(c, r))
    }
  }
  return out
}

// Plain digits from the server ("1325", "-4.5") in the viewer's own
// thousands and decimal separators.
export function formatNumber(value, locale) {
  const n = Number(value)
  if (value === null || value === undefined || value === "" || !Number.isFinite(n)) return ""
  const decimals = (String(value).split(".")[1] || "").length
  return new Intl.NumberFormat(locale, {
    minimumFractionDigits: decimals,
    maximumFractionDigits: Math.min(decimals, 20),
  }).format(n)
}

// The formula cells whose range holds `addr`: [{addr, range}].
export function formulasUsing(formulas, addr) {
  return formulas.filter((f) => rangeAddrs(f.range).includes(addr))
}

// Every address the live wire outlines when `addr` is selected or edited:
// a formula's own inputs, and when `addr` is an input of formulas, their
// ranges and result cells. `formulas` is [{addr, range}].
export function wireFor(addr, formulas) {
  const wire = new Set()
  const own = formulas.find((f) => f.addr === addr)
  if (own) rangeAddrs(own.range).forEach((a) => wire.add(a))
  for (const f of formulasUsing(formulas, addr)) {
    rangeAddrs(f.range).forEach((a) => wire.add(a))
    wire.add(f.addr)
  }
  wire.delete(addr)
  return wire
}

// A printable key that starts an edit by replacing the cell's value.
export function startsEdit(event) {
  return event.key.length === 1 && !event.ctrlKey && !event.metaKey && !event.altKey
}

const SAVE_TIMEOUT_MS = 10000
const WASH_MS = 650
const REDUCED_MS = 1000

// PluginHook calls mounted/updated/destroyed with `this` bound to the
// LiveView hook context, not to the object below, so the helpers are copied
// onto that context first.
const Grid = {
  mounted() {
    Object.assign(this, methods)
    this.init()
  },

  updated() {
    if (this.paint) this.paint()
  },

  destroyed() {
    if (this.forgetSheet) this.forgetSheet()
  },
}

const methods = {
  init() {
    this.sel = "A1"
    this.editing = null
    this.inflight = 0
    this.failAnnounced = false
    this.scroll = this.el.querySelector('[data-role="scroll"]')
    this.editor = this.el.querySelector("#sh-editor")
    this.status = this.el.querySelector("#sh-status")
    this.live = this.el.querySelector("#sh-live")
    this.fbar = this.el.querySelector("#sh-fbar")

    this.rememberSheet()
    this.unsaved = this.loadUnsaved()
    // Addresses whose save FAILED (an edit in flight shows its typed value
    // with no mark: "Saving…" lives in the status slot only).
    this.failed = new Set(Object.keys(this.unsaved))

    this.onKey = (e) => this.handleKey(e)
    this.onClick = (e) => {
      const cell = e.target.closest("td[data-addr]")
      if (cell) this.select(cell.dataset.addr, true)
    }
    this.onDbl = (e) => {
      const cell = e.target.closest("td[data-addr]")
      if (cell) this.startEdit(cell.dataset.raw || "")
    }
    this.onFocusIn = (e) => {
      const cell = e.target.closest && e.target.closest("td[data-addr]")
      if (cell && cell.dataset.addr !== this.sel) this.select(cell.dataset.addr, false)
    }
    this.onEditorKey = (e) => this.handleEditorKey(e)
    this.onEditorInput = () => {
      this.fbar.querySelector('[data-role="raw"]').textContent = this.editor.value
    }
    this.onEditorBlur = () => {
      if (this.editing) this.commitEdit(0)
    }
    this.onRetry = (e) => {
      if (e.target.closest('[data-role="retry"]')) this.retry()
    }

    const table = this.el.querySelector("table")
    table.addEventListener("keydown", this.onKey)
    table.addEventListener("click", this.onClick)
    table.addEventListener("dblclick", this.onDbl)
    table.addEventListener("focusin", this.onFocusIn)
    this.editor.addEventListener("keydown", this.onEditorKey)
    this.editor.addEventListener("input", this.onEditorInput)
    this.editor.addEventListener("blur", this.onEditorBlur)
    this.el.addEventListener("click", this.onRetry)

    this.paint()
    // Edits that never reached the server (the connection dropped and the
    // page came back) are tried again, never silently dropped.
    if (Object.keys(this.unsaved).length > 0) this.retry()
  },

  // ── Unsaved edits survive a remount (kept per sheet in sessionStorage) ─
  storageKey() {
    return `sheets:unsaved:${this.el.dataset.sheet || ""}`
  },

  loadUnsaved() {
    try {
      const saved = JSON.parse(window.sessionStorage.getItem(this.storageKey()) || "{}")
      return saved && typeof saved === "object" ? saved : {}
    } catch (_e) {
      return {}
    }
  },

  storeUnsaved() {
    try {
      const key = this.storageKey()
      if (Object.keys(this.unsaved).length === 0) window.sessionStorage.removeItem(key)
      else window.sessionStorage.setItem(key, JSON.stringify(this.unsaved))
    } catch (_e) {
      // Storage unavailable: the edit still shows as Not saved on this page.
    }
  },

  // ── URL: a reload comes back to the open sheet ──────────────────────
  rememberSheet() {
    const id = this.el.dataset.sheet
    if (!id) return
    const url = new URL(window.location.href)
    if (url.searchParams.get("sheet") !== id) {
      url.searchParams.set("sheet", id)
      window.history.replaceState(window.history.state, "", url)
    }
  },

  forgetSheet() {
    const url = new URL(window.location.href)
    if (url.searchParams.has("sheet")) {
      url.searchParams.delete("sheet")
      window.history.replaceState(window.history.state, "", url)
    }
  },

  // ── Reading the server's cells ──────────────────────────────────────
  cell(addr) {
    return this.el.querySelector(`td[data-addr="${addr}"]`)
  },

  formulas() {
    return Array.from(this.el.querySelectorAll("td[data-range]")).map((td) => ({
      addr: td.dataset.addr,
      range: td.dataset.range,
    }))
  },

  rawOf(addr) {
    if (addr in this.unsaved) return this.unsaved[addr]
    const td = this.cell(addr)
    return td ? td.dataset.raw || "" : ""
  },

  // ── Painting: everything this script owns, reapplied after each patch ─
  paint() {
    const wire = wireFor(this.editing || this.sel, this.formulas())
    const locale = navigator.language

    for (const td of this.el.querySelectorAll("td[data-addr]")) {
      const addr = td.dataset.addr
      const selected = addr === this.sel
      td.tabIndex = selected ? 0 : -1
      td.setAttribute("aria-selected", selected ? "true" : "false")
      toggle(td, "data-sel", selected)
      toggle(td, "data-wire", wire.has(addr))

      const span = td.querySelector(".sh-v")
      toggle(td, "data-unsaved", this.failed.has(addr))
      if (addr in this.unsaved) {
        span.textContent = this.unsaved[addr]
        continue
      }

      // The server's own text (a patch can land while the cell was showing
      // a typed value), then the viewer's separators for a number.
      span.textContent = td.dataset.shown || ""
      if (td.dataset.value !== undefined && td.dataset.value !== "") {
        span.textContent = formatNumber(td.dataset.value, locale)
        // A number never shows cut off: too wide for its cell, it reads ###.
        if (span.scrollWidth > span.clientWidth + 1) span.textContent = "###"
      }
    }
    this.paintBar()
  },

  paintBar() {
    if (!this.fbar) return
    const td = this.cell(this.sel)
    this.fbar.querySelector('[data-role="addr"]').textContent = this.sel
    const raw = this.editing === this.sel ? this.editor.value : this.rawOf(this.sel)
    this.fbar.querySelector('[data-role="raw"]').textContent = raw
    const reason = td && !(this.sel in this.unsaved) ? td.dataset.reason || "" : ""
    this.fbar.querySelector('[data-role="reason"]').textContent = reason
  },

  select(addr, focus) {
    if (this.editing) this.commitEdit(0)
    this.sel = addr
    this.paint()
    const td = this.cell(addr)
    if (td && focus) {
      td.focus({ preventScroll: false })
      td.scrollIntoView({ block: "nearest", inline: "nearest" })
    }
  },

  // ── Keyboard (ARIA grid) ────────────────────────────────────────────
  handleKey(e) {
    if (e.target === this.editor || this.editing) return
    const moves = { ArrowUp: [0, -1], ArrowDown: [0, 1], ArrowLeft: [-1, 0], ArrowRight: [1, 0] }
    if (moves[e.key]) {
      e.preventDefault()
      const [dc, dr] = moves[e.key]
      this.select(move(this.sel, dc, dr), true)
    } else if (e.key === "Enter" || e.key === "F2") {
      e.preventDefault()
      this.startEdit(this.rawOf(this.sel))
    } else if (e.key === "Delete" || e.key === "Backspace") {
      e.preventDefault()
      this.commit(this.sel, "")
    } else if (startsEdit(e)) {
      e.preventDefault()
      this.startEdit(e.key)
    }
    // Tab is left alone: it leaves the grid (only one cell is tabbable).
  },

  startEdit(initial) {
    const td = this.cell(this.sel)
    if (!td) return
    this.editing = this.sel
    const box = this.scroll.getBoundingClientRect()
    const r = td.getBoundingClientRect()
    Object.assign(this.editor.style, {
      left: `${r.left - box.left + this.scroll.scrollLeft}px`,
      top: `${r.top - box.top + this.scroll.scrollTop}px`,
      width: `${Math.max(r.width, 96)}px`,
      height: `${r.height}px`,
    })
    this.editor.hidden = false
    this.editor.value = initial
    this.editor.setAttribute("aria-label", `Edit ${this.sel}`)
    this.editor.focus()
    this.editor.setSelectionRange(initial.length, initial.length)
    this.editor.scrollIntoView({ block: "nearest", inline: "nearest" })
    this.paint()
  },

  handleEditorKey(e) {
    if (e.key === "Enter") {
      e.preventDefault()
      this.commitEdit(1)
    } else if (e.key === "Escape") {
      e.preventDefault()
      this.cancelEdit()
    } else if (e.key === "Tab") {
      // Commit and let the browser move focus out of the grid.
      this.commitEdit(null)
    }
  },

  // `down`: 1 moves the selection down, 0 stays, null leaves focus alone.
  commitEdit(down) {
    const addr = this.editing
    if (!addr) return
    const raw = this.editor.value
    this.closeEditor()
    if (down === 1) this.sel = move(addr, 0, 1)
    if (raw !== this.rawOf(addr)) this.commit(addr, raw)
    this.paint()
    if (down !== null) {
      const td = this.cell(this.sel)
      if (td) td.focus()
    }
  },

  cancelEdit() {
    this.closeEditor()
    this.paint()
    const td = this.cell(this.sel)
    if (td) td.focus()
  },

  closeEditor() {
    this.editing = null
    this.editor.hidden = true
  },

  // ── Saving ──────────────────────────────────────────────────────────
  commit(addr, raw) {
    this.unsaved[addr] = raw
    this.storeUnsaved()
    this.inflight += 1
    this.setSave("saving")
    this.paint()

    let settled = false
    const timer = setTimeout(() => settle({ ok: false }), SAVE_TIMEOUT_MS)
    const settle = (reply) => {
      if (settled) return
      settled = true
      clearTimeout(timer)
      this.inflight -= 1
      if (reply && reply.ok) {
        if (this.unsaved[addr] === raw) {
          delete this.unsaved[addr]
          this.failed.delete(addr)
        }
        this.storeUnsaved()
        if (Object.keys(this.unsaved).length === 0) {
          this.failAnnounced = false
          if (this.inflight === 0) this.setSave("saved")
        }
        this.paint()
        this.wash(reply.changed || [])
        if (reply.announce) this.announce(reply.announce)
      } else {
        this.failed.add(addr)
        this.setSave("failed")
        this.paint()
        if (!this.failAnnounced) {
          this.failAnnounced = true
          this.announce("Not saved")
        }
      }
    }
    try {
      this.pushEvent("commit", { addr, raw }, (reply) => settle(reply))
    } catch (_e) {
      settle({ ok: false })
    }
  },

  retry() {
    for (const [addr, raw] of Object.entries(this.unsaved)) this.commit(addr, raw)
  },

  // The state lives on the two script-owned elements (phx-update="ignore"),
  // so a server patch of the page never wipes it.
  setSave(state) {
    const line = this.el.querySelector("#sh-failline")
    if (line) line.dataset.save = state
    if (!this.status) return
    this.status.dataset.save = state
    if (state === "saving") this.status.textContent = "Saving…"
    else if (state === "saved") this.status.textContent = "Saved"
    else if (state === "failed") {
      this.status.innerHTML = ""
      this.status.append(...Array.from(line.childNodes).map((n) => n.cloneNode(true)))
    }
  },

  announce(text) {
    if (!this.live) return
    this.live.textContent = ""
    setTimeout(() => {
      this.live.textContent = text
    }, 50)
  },

  // One teal wash on each result cell whose total changed (never on Error;
  // the server leaves those out). Reduced motion: a solid outline for 1 s.
  wash(addrs) {
    const reduced = window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches
    for (const addr of addrs) {
      const td = this.cell(addr)
      if (!td || td.dataset.kind !== "sum") continue
      td.removeAttribute("data-wash")
      void td.offsetWidth
      td.setAttribute("data-wash", "")
      setTimeout(() => {
        const now = this.cell(addr)
        if (now) now.removeAttribute("data-wash")
      }, reduced ? REDUCED_MS : WASH_MS)
    }
  },
}

function toggle(el, attr, on) {
  if (on) el.setAttribute(attr, "")
  else el.removeAttribute(attr)
}

export const hooks = { Grid }
