defmodule Plugins.KitUnusedImport.Page do
  @moduledoc false
  use Phoenix.LiveView

  import Platform.Plugins.Kit

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="kit-unused-import-root">
      <p>Bees forage up to three kilometres.</p>
    </div>
    """
  end
end
