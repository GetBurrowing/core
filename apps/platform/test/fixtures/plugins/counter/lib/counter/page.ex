defmodule Plugins.Counter.Page do
  @moduledoc false
  use Phoenix.LiveView

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :count, 0)}

  @impl true
  def handle_event("inc", _params, socket), do: {:noreply, update(socket, :count, &(&1 + 1))}

  @impl true
  def render(assigns) do
    ~H"""
    <div
      id="counter-root"
      class="counter"
      phx-hook="PluginHook"
      data-plugin="counter"
      data-hook="Counter"
    >
      <button id="counter" phx-click="inc">{@count}</button>
    </div>
    """
  end
end
