defmodule Plugins.OwnMissing.Page do
  @moduledoc false
  use Phoenix.LiveView

  # Calls a module of the plugin's own that does not exist: not a core call.
  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :frames, Plugins.OwnMissing.Helper.f(1))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="own-missing-root">Frames: {@frames}</div>
    """
  end
end
