defmodule Plugins.KitNoText.Page do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="kit-no-text-root">
      <Platform.Plugins.Kit.markdown density={:reading} />
    </div>
    """
  end
end
