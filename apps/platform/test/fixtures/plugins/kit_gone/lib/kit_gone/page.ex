defmodule Plugins.KitGone.Page do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="kit-gone-root">
      <Platform.Plugins.Kit.gallery items={["comb", "frame"]} />
    </div>
    """
  end
end
