defmodule Platform.Plugins do
  @moduledoc """
  Runtime plugins (ADR 0065): `Platform.Extension` implementations compiled
  from the install's plugins directory into the running release, with no
  image rebuild. See `Platform.Plugins.Loader` for the load and failure
  rules and `Platform.Plugins.Config` for how an install switches them on.
  """

  alias Platform.Plugins.{Loader, Registry}

  @doc "The PubSub topic plugin changes are broadcast on."
  @spec topic() :: String.t()
  def topic, do: Loader.topic()

  @doc """
  Subscribes the caller to `{:plugin_changed, name, :reloaded | :off}` on
  `topic/0`.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Platform.PubSub, topic())

  @doc """
  Compiles plugin `name` again from the plugins directory and swaps it in
  only if it passes; a failing reload keeps the running version. Returns
  `{:ok, module}` or `{:error, reason, error_text}`.
  """
  @spec reload(String.t()) :: {:ok, module()} | {:error, String.t(), String.t()}
  def reload(name), do: Loader.call_reload(name)

  @doc "Switches plugin `name` off. Its files stay where they are."
  @spec unload(String.t()) :: :ok | {:error, String.t(), String.t()}
  def unload(name), do: Loader.call_unload(name)

  @doc "Every plugin's status (see `Platform.Plugins.Registry`)."
  @spec statuses() :: [map()]
  def statuses, do: Registry.statuses()
end
