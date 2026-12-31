import { describe, it, expect, beforeEach, afterEach, vi } from "vitest"

const SOURCE = "graph TD; A[<b title='x'>&amp;]"

// A container that records what is written as HTML and what as text.
function mount(source) {
  const pre = { textContent: "" }
  const container = { innerHTML: "", querySelector: (sel) => (sel === "pre" ? pre : null) }
  const el = { id: "d1", dataset: { source }, querySelector: () => container }
  return { pre, container, el }
}

describe("MermaidDiagram", () => {
  let hook

  beforeEach(async () => {
    vi.resetModules()
    vi.spyOn(console, "error").mockImplementation(() => {})
    globalThis.window = { mermaid: { initialize: vi.fn(), render: vi.fn() } }
    hook = (await import("../../js/hooks/mermaid_diagram.js")).default
  })

  afterEach(() => {
    vi.restoreAllMocks()
    delete globalThis.window
  })

  it("shows a source that does not render as text", async () => {
    window.mermaid.render.mockRejectedValue(new Error("no"))
    const { pre, container, el } = mount(SOURCE)

    await hook._render.call({ el })

    expect(container.innerHTML).toContain("Diagram render failed")
    expect(container.innerHTML).not.toContain("A[")
    expect(pre.textContent).toBe(SOURCE)
  })

  it("renders with the strict security level", async () => {
    window.mermaid.render.mockResolvedValue({ svg: "<svg></svg>" })
    const { container, el } = mount(SOURCE)

    await hook._render.call({ el })

    expect(window.mermaid.initialize).toHaveBeenCalledWith(
      expect.objectContaining({ securityLevel: "strict" }),
    )
    expect(container.innerHTML).toBe("<svg></svg>")
  })
})
