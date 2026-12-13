defmodule Plugins.CoreGone.Page do
  @moduledoc false
  use Phoenix.LiveView

  # Both calls name things core does not have: a function on a module that
  # does not exist, and a component on a core module that does.
  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, :hives, Platform.RetiredForTest.gone(1))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="core-gone-root">
      <PlatformWeb.CoreComponents.retired_for_test_badge label="Swarm" />
    </div>
    """
  end
end
