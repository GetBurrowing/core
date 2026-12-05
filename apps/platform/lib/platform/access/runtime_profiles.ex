defmodule Platform.Access.RuntimeProfiles do
  @moduledoc """
  Access-owned runtime profile writes. A profile orders and limits the modules
  loaded for a runtime; it never grants a permission absent from its owner.
  """

  alias Platform.Access.{Agents, Registry, RuntimeProfile, Scope, ToolPermissions}
  alias Platform.Agents.AgentRuntime
  alias Platform.Federation.ToolSurface
  alias Platform.Repo

  @core_valid_modules ~w(federation space context_read messaging review canvas task plan memory skill attachment files meetings mail experiments code_mode prototype access admin voice_ask plugins)

  @spec get(AgentRuntime.t()) :: RuntimeProfile.t() | nil
  def get(%AgentRuntime{id: id}) when is_binary(id), do: Repo.get(RuntimeProfile, id)
  def get(_), do: nil

  @spec tool_profile(AgentRuntime.t()) :: [String.t()]
  def tool_profile(%AgentRuntime{} = runtime), do: tool_profile(runtime, get(runtime))

  def tool_profile(%AgentRuntime{} = _runtime, profile) do
    case profile do
      %RuntimeProfile{tool_profile: modules} when is_list(modules) -> modules
      %RuntimeProfile{tool_profile: nil} -> ToolSurface.all_bundles()
      nil -> []
    end
  end

  @spec restrictions(AgentRuntime.t()) :: %{String.t() => String.t()} | nil
  def restrictions(%AgentRuntime{} = runtime), do: restrictions(runtime, get(runtime))

  def restrictions(%AgentRuntime{} = _runtime, profile) do
    case profile do
      %RuntimeProfile{restricted_permissions: permissions} -> permissions
      nil -> %{}
    end
  end

  @doc """
  How this runtime's tools are listed: `:full` (every effective tool) or
  `:compact` (only the code-mode entry points). A runtime with no profile row
  reads `:full`. Listing is advertising only; it never changes what the
  runtime may call.
  """
  @spec tool_listing(AgentRuntime.t()) :: :full | :compact
  def tool_listing(%AgentRuntime{} = runtime), do: tool_listing(runtime, get(runtime))

  def tool_listing(%AgentRuntime{} = _runtime, profile) do
    case profile do
      %RuntimeProfile{tool_listing: listing} when listing in [:full, :compact] -> listing
      _ -> :full
    end
  end

  @doc "Every currently loaded module name: core modules plus installed extensions."
  def valid_modules, do: @core_valid_modules ++ Platform.Extensions.tool_bundle_names()

  @spec translated_permissions([String.t()]) :: %{String.t() => String.t()}
  def translated_permissions(modules) do
    modules
    |> Enum.flat_map(&ToolPermissions.bundle_permissions/1)
    |> Map.new(&{&1, "all"})
  end

  @spec create_for_runtime(AgentRuntime.t(), [String.t()], map() | nil) ::
          {:ok, RuntimeProfile.t()} | {:error, Ecto.Changeset.t() | :invalid_module}
  def create_for_runtime(%AgentRuntime{} = runtime, modules, restrictions) do
    if is_list(modules) and Enum.all?(modules, &(&1 in valid_modules())) do
      %RuntimeProfile{}
      |> RuntimeProfile.changeset(%{
        runtime_id: runtime.id,
        tool_profile: modules,
        restricted_permissions: restrictions
      })
      |> Repo.insert()
    else
      {:error, :invalid_module}
    end
  end

  @spec set_tool_profile(AgentRuntime.t(), [String.t()]) ::
          {:ok, RuntimeProfile.t()} | {:error, term()}
  def set_tool_profile(%AgentRuntime{} = runtime, modules) when is_list(modules) do
    persisted = tool_profile(runtime)
    added = Enum.reject(modules, &(&1 in persisted))

    if Enum.all?(added, &(&1 in valid_modules())) do
      upsert(runtime, %{tool_profile: modules})
    else
      {:error, :invalid_module}
    end
  end

  def set_tool_profile(_, _), do: {:error, :invalid_module}

  def set_tool_profile(%Scope{} = scope, %AgentRuntime{} = runtime, modules),
    do:
      if(Agents.manage?(scope, runtime),
        do: set_tool_profile(runtime, modules),
        else: {:error, :unauthorized}
      )

  @spec restrict(AgentRuntime.t(), map() | nil) :: {:ok, RuntimeProfile.t()} | {:error, term()}
  def restrict(%AgentRuntime{} = runtime, nil),
    do: upsert(runtime, %{restricted_permissions: nil})

  def restrict(%AgentRuntime{} = runtime, permissions) when is_map(permissions) do
    if Enum.all?(permissions, fn {key, value} ->
         is_binary(key) and Registry.permission?(key) and value == "all"
       end) do
      upsert(runtime, %{restricted_permissions: permissions})
    else
      {:error, :invalid_permission}
    end
  end

  def restrict(_, _), do: {:error, :invalid_permission}

  def restrict(%Scope{} = scope, %AgentRuntime{} = runtime, permissions),
    do:
      if(Agents.manage?(scope, runtime),
        do: restrict(runtime, permissions),
        else: {:error, :unauthorized}
      )

  @doc """
  Sets the runtime's tool listing (`:full` / `:compact`, or the same as
  strings). On success the runtime's live channel is asked to re-push its
  capabilities, so the change takes effect without a reconnect or deploy.
  """
  @spec set_tool_listing(AgentRuntime.t(), atom() | String.t()) ::
          {:ok, RuntimeProfile.t()} | {:error, :invalid_tool_listing | Ecto.Changeset.t()}
  def set_tool_listing(%AgentRuntime{} = runtime, listing) do
    case normalize_listing(listing) do
      nil ->
        {:error, :invalid_tool_listing}

      value ->
        with {:ok, profile} <- upsert(runtime, %{tool_listing: value}) do
          notify_listing_changed(runtime)
          {:ok, profile}
        end
    end
  end

  def set_tool_listing(_, _), do: {:error, :invalid_tool_listing}

  def set_tool_listing(%Scope{} = scope, %AgentRuntime{} = runtime, listing),
    do:
      if(Agents.manage?(scope, runtime),
        do: set_tool_listing(runtime, listing),
        else: {:error, :unauthorized}
      )

  @doc """
  The message `set_tool_listing/2` broadcasts on the runtime's owner topic
  (`Platform.Agents.NativeAgents.owner_topic/1`), which
  `PlatformWeb.RuntimeChannel` subscribes to and answers by re-pushing its
  capabilities.
  """
  def listing_changed_message(%AgentRuntime{runtime_id: runtime_id}),
    do: {:runtime_listing_changed, %{runtime_id: runtime_id}}

  defp notify_listing_changed(%AgentRuntime{runtime_id: runtime_id} = runtime)
       when is_binary(runtime_id) do
    Phoenix.PubSub.broadcast(
      Platform.PubSub,
      Platform.Agents.NativeAgents.owner_topic(runtime_id),
      listing_changed_message(runtime)
    )
  end

  defp notify_listing_changed(_runtime), do: :ok

  defp normalize_listing(listing) when listing in [:full, :compact], do: listing
  defp normalize_listing("full"), do: :full
  defp normalize_listing("compact"), do: :compact
  defp normalize_listing(_), do: nil

  defp upsert(%AgentRuntime{} = runtime, attrs) do
    profile = get(runtime) || %RuntimeProfile{runtime_id: runtime.id}

    profile
    |> RuntimeProfile.changeset(attrs)
    |> Repo.insert_or_update()
  end
end
