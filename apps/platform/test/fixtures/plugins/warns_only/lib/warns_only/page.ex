defmodule Plugins.WarnsOnly.Page do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    unused = "a swarm"

    ~H"""
    <div id="warns-only-root">Honey is ready in late summer.</div>
    """
  end
end
