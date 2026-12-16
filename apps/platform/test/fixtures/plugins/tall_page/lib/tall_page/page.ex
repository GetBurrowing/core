defmodule Plugins.TallPage.Page do
  @moduledoc false
  use Phoenix.LiveView

  # A page taller than any viewport, with no scroll or height styling of its
  # own: the page host has to scroll it. One wide box scrolls sideways inside
  # itself, so the page never does.
  @rows 1..150

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :rows, @rows)

    ~H"""
    <div id="tall-page-root">
      <div id="tall-page-wide" style="overflow-x:auto;max-width:100%">
        <div style="width:2000px">A box 2000px wide that scrolls sideways inside itself.</div>
      </div>
      <p :for={n <- @rows} id={"tall-row-#{n}"}>Row {n}</p>
      <p id="tall-page-end">End of page</p>
    </div>
    """
  end
end
