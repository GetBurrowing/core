defmodule Plugins.Digest.Page do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div id="digest-root">Last night's digest is ready.</div>
    """
  end
end
