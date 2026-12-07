defmodule Plugins.KitStaleAttr.Page do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="kit-stale-attr-root">
      <Platform.Plugins.Kit.markdown text="Bees forage up to three kilometres." tone="loud" />
    </div>
    """
  end
end
