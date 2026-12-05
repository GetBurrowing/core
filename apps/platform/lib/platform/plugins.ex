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
  Subscribes the caller to `{:plugin_changed, name, :reloaded | :off |
  :changed_by}` on `topic/0`.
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

  @doc """
  The name of the runtime plugin (on) whose `live_pages/0` claims `prefix`,
  or nil for a built-in module's page or an unclaimed prefix.
  """
  @spec page_plugin(String.t()) :: String.t() | nil
  def page_plugin(prefix) when is_binary(prefix) do
    Enum.find_value(Registry.active_entries(), fn {name, module} ->
      if Enum.any?(safe_pages(module), &(&1.prefix == prefix)), do: name
    end)
  end

  def page_plugin(_prefix), do: nil

  @doc """
  The live pages of plugin `name` while it is on, in its declared order;
  `[]` when it is off, unknown or declares none.
  """
  @spec live_pages(String.t()) :: [map()]
  def live_pages(name) when is_binary(name) do
    case Registry.active_module(name) do
      nil -> []
      module -> safe_pages(module)
    end
  end

  @doc """
  Plugin `name` as people read it: its first live page's title while it is
  on, else the folder name humanized (`"summaries"` -> `"Summaries"`).
  """
  @spec display_name(String.t()) :: String.t()
  def display_name(name) when is_binary(name) do
    case live_pages(name) do
      [%{title: title} | _] when is_binary(title) and title != "" -> title
      _ -> Platform.Plugins.Spaces.humanize(name)
    end
  end

  @doc "Whether plugin `name` is known to this install (on, off, or stored)."
  @spec known?(String.t()) :: boolean()
  def known?(name) when is_binary(name), do: Registry.status(name) != nil

  @doc "Whether plugin `name` is on."
  @spec on?(String.t()) :: boolean()
  def on?(name) when is_binary(name), do: Registry.active_module(name) != nil

  # A plugin's callback is the plugin's code: a raise here must not take a
  # core page down with it.
  defp safe_pages(module) do
    module.live_pages()
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  How many plugins this boot's loader has seen that are off. Zero when
  runtime plugins are off on this install.
  """
  @spec off_count() :: non_neg_integer()
  def off_count do
    if Platform.Plugins.Config.enabled?(),
      do: Enum.count(Registry.statuses(), &(&1.status == :off)),
      else: 0
  end
end
