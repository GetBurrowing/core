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

  @doc """
  Whether the root layout links the plugin kit stylesheet
  (`Platform.Plugins.Kit.stylesheet_url/0`) in the document head for `user`
  (task 01a25388).

  True only when (a) at least one runtime plugin is on and (b) `user` is a
  signed-in, non-external user. (a) is a `:persistent_term` read and is
  checked first, so an install without plugins pays nothing more and its
  pages stay byte-identical. (b) because `GET /plugin-kit/kit.css` sits
  behind sign-in and answers 404 to an external user
  (`PlatformWeb.PluginAssetController`): linking it on a signed-out page or
  for a guest would fetch a redirect or a 404 on every page.

  (b) reads the user's preloaded `org_memberships` (the signed-in user in
  the root layout's assigns comes from `Platform.Accounts.get_user/1`, which
  preloads them), so it issues no query. Only a user struct whose
  memberships are not loaded falls back to `Platform.Tenancy.external_user?/1`.
  """
  @spec kit_in_head?(term()) :: boolean()
  def kit_in_head?(%{id: id} = user) when is_binary(id) do
    Registry.active_entries() != [] and not external?(user)
  end

  def kit_in_head?(_user), do: false

  defp external?(%{org_memberships: memberships}) when is_list(memberships),
    do: Enum.any?(memberships, &(Map.get(&1, :external) == true))

  defp external?(user), do: Platform.Tenancy.external_user?(user)

  @doc "Whether plugin `name` is known to this install (on, off, or stored)."
  @spec known?(String.t()) :: boolean()
  def known?(name) when is_binary(name), do: Registry.status(name) != nil

  @doc "Whether plugin `name` is on."
  @spec on?(String.t()) :: boolean()
  def on?(name) when is_binary(name), do: Registry.active_module(name) != nil

  @doc """
  What opening plugin `name`'s first live page requires, as recorded at its
  last successful load: `%{permission: String.t(), guest_admissible:
  boolean()}`. Kept in the plugin's status (`Platform.Plugins.Registry`), so
  it survives the plugin being switched off, failing a later load, and a
  restart. `nil` when nothing is recorded (it declared no live page, or it
  last loaded before this was recorded); callers must then reveal nothing.
  """
  @spec page_access(String.t()) :: %{permission: String.t(), guest_admissible: boolean()} | nil
  def page_access(name) when is_binary(name) do
    case Registry.status(name) do
      %{page_access: %{permission: permission} = access} when is_binary(permission) -> access
      _ -> nil
    end
  end

  @doc false
  # The `page_access/1` value for extension `module`, computed by the loader
  # when it switches the plugin on (its rail entry is registered by then).
  @spec page_access_of(module()) :: %{permission: String.t(), guest_admissible: boolean()} | nil
  def page_access_of(module) do
    case safe_pages(module) do
      [%{module: key, permission: permission} | _] when is_atom(key) and is_binary(permission) ->
        entry = Platform.Access.Registry.rail_entry(key)
        %{permission: permission, guest_admissible: (entry && entry.guest_admissible) == true}

      _ ->
        nil
    end
  end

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
