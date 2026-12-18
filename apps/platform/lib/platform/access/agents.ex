defmodule Platform.Access.Agents do
  @moduledoc "Authorization for agent ownership and responsibility changes."

  import Ecto.Query

  alias Platform.Access
  alias Platform.Access.Scope
  alias Platform.Agents.{AddPolicy, Agent, AgentRuntime}
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @spec manage?(Scope.t(), AgentRuntime.t() | Agent.t() | nil) :: boolean()
  def manage?(%Scope{} = scope, %AgentRuntime{owner_user_id: owner_id}),
    do: manage_owner?(scope, owner_id)

  # An agent may have several runtimes (one per host it federates from), each
  # with its own owner. Managing the agent means managing every one of them;
  # an agent with no runtime is ownerless and needs `agents.manage_all`.
  def manage?(%Scope{} = scope, %Agent{} = agent) do
    runtimes =
      case Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id)) do
        [] -> List.wrap(agent.runtime_id && Repo.get(AgentRuntime, agent.runtime_id))
        runtimes -> runtimes
      end

    case runtimes do
      [] -> manage?(scope, nil)
      runtimes -> Enum.all?(runtimes, &manage?(scope, &1))
    end
  end

  def manage?(%Scope{} = scope, nil), do: Access.holds_anywhere?(scope, "agents.manage_all")
  def manage?(_, _), do: false

  @spec may_federate?(Scope.t()) :: boolean()
  def may_federate?(%Scope{} = scope), do: Access.module_access?(scope, :agents)
  def may_federate?(_), do: false

  @doc """
  May `scope` add an agent on this install? `may_federate?/1`, and then the
  install's `Platform.Agents.AddPolicy`: under `"everyone"` (the default,
  also when no settings row exists) that is enough; under `"admins"` the
  actor must also hold `agents.manage_all` somewhere or be an install admin.
  """
  @spec may_add?(Scope.t()) :: boolean()
  def may_add?(%Scope{} = scope) do
    may_federate?(scope) and
      (not AddPolicy.admins_only?() or
         Access.holds_anywhere?(scope, "agents.manage_all") or
         Access.can?(scope, Access.install_permission()))
  end

  def may_add?(_), do: false

  @doc """
  May `scope` connect (or sign in) `agent`, an agent that already exists?
  Connecting is not adding: whoever manages the agent (`manage?/2`, so its
  owner, or a holder of `agents.manage_all` for an ownerless one) may, and
  the install's "who can add agents" setting does not apply (task 01a285ef
  stage 4). `may_federate?/1` still does.
  """
  @spec may_connect?(Scope.t() | any(), Agent.t() | any()) :: boolean()
  def may_connect?(%Scope{} = scope, %Agent{} = agent),
    do: may_federate?(scope) and manage?(scope, agent)

  def may_connect?(_scope, _agent), do: false

  @doc "The one-line reason a member sees in place of Add under `\"admins\"`."
  @spec add_restricted_message() :: String.t()
  def add_restricted_message, do: "Only admins can add agents on this install."

  @doc "The line a member sees when the server refuses an add under `\"admins\"`."
  @spec add_revoked_message() :: String.t()
  def add_revoked_message,
    do: "Only admins can add agents on this install now, so this agent wasn't added."

  @spec may_create_ownerless?(Scope.t()) :: boolean()
  def may_create_ownerless?(%Scope{} = scope),
    do: Access.holds_anywhere?(scope, "agents.manage_all")

  def may_create_ownerless?(_), do: false

  # ── One gate per create path ───────────────────────────────────────
  #
  # Every user-initiated way to add an agent is named here, with the one
  # gate it answers to. An OWNED path ends in an agent whose runtime row
  # carries `agent_runtimes.owner_user_id` = the actor, so its tool scope is
  # capped by that member (`Platform.Access.Scope.for_runtime/2`); it follows
  # the install's "who can add agents" setting (`may_add?/1`). An OWNERLESS
  # path ends in an agent with no owner to cap it, so it stays with holders
  # of `agents.manage_all` (`may_create_ownerless?/1`) under either setting.
  # There is no `agents.owner_user_id` column: ownership lives on the runtime.
  #
  # The character builder's final button has two entries (task 01a285ef):
  # `:builder` is a way that runs the agent (`Character.create/3` way
  # `:native`, `{:native, :metered, model}` or `:federate`), so the creator
  # owns it; `:builder_none` is "Save for later" (way `:none`), an agent
  # with no runtime and so no owner. `builder_path/1` maps a way to its
  # entry, so the builder's LiveComponent asks only `may_create?/2`.
  @owned_create_paths [:federate, :native, :builder]
  @ownerless_create_paths [:import, :custom, :external, :template, :builder_none]

  # The chooser's own labels, so a refusal names the option, never a kind
  # of agent (a member may well connect their own agent).
  @path_labels %{
    import: "Import",
    custom: "Create Custom",
    external: "External Agent",
    template: "From a Template",
    builder_none: "Save for later"
  }

  @typedoc "A user-initiated way to add an agent."
  @type create_path ::
          :federate
          | :native
          | :builder
          | :import
          | :custom
          | :external
          | :template
          | :builder_none

  @doc """
  The create path of a character builder way (`Platform.Agents.Character.
  create/3`'s `:way`): `:none` is `:builder_none` (ownerless), every way
  with a runtime is `:builder` (owned by its creator).
  """
  @spec builder_path(term()) :: :builder | :builder_none
  def builder_path(:none), do: :builder_none
  def builder_path(_runtime_way), do: :builder

  @doc "Create paths that end in an agent the actor owns (through its runtime)."
  @spec owned_create_paths() :: [create_path()]
  def owned_create_paths, do: @owned_create_paths

  @doc "Create paths that end in an agent with no owner."
  @spec ownerless_create_paths() :: [create_path()]
  def ownerless_create_paths, do: @ownerless_create_paths

  @doc """
  May `scope` add an agent through `path`? Owned paths answer to
  `may_add?/1`; ownerless paths to `may_create_ownerless?/1`. An unknown
  path is refused.
  """
  @spec may_create?(Scope.t() | any(), create_path() | any()) :: boolean()
  def may_create?(scope, path) when path in @owned_create_paths, do: may_add?(scope)

  def may_create?(scope, path) when path in @ownerless_create_paths,
    do: may_create_ownerless?(scope)

  def may_create?(_scope, _path), do: false

  @doc """
  The one line a member sees for ownerless create paths they may not use:
  `Only admins can use "Import".`, listing every label given.
  """
  @spec ownerless_locked_message([create_path()] | create_path()) :: String.t()
  def ownerless_locked_message(path) when is_atom(path), do: ownerless_locked_message([path])

  def ownerless_locked_message(paths) when is_list(paths) do
    labels = Enum.map(paths, &~s("#{Map.fetch!(@path_labels, &1)}"))

    listed =
      case labels do
        [one] -> one
        many -> Enum.join(Enum.drop(many, -1), ", ") <> " and " <> List.last(many)
      end

    "Only admins can use #{listed}."
  end

  def may_assign?(scope, agent), do: manage?(scope, agent)
  def may_release?(scope, agent), do: manage?(scope, agent)

  defp manage_owner?(scope, owner_id) when is_binary(owner_id) do
    own? =
      match?(%{id: ^owner_id}, scope.actor) and may_federate?(scope)

    cond do
      own? ->
        true

      Access.can?(scope, "install.admin") ->
        true

      true ->
        from(m in OrgMembership,
          where: m.user_id == ^owner_id and not m.external,
          select: m.org_id
        )
        |> Repo.all()
        |> Enum.any?(&Access.can?(scope, "agents.manage_all", &1))
    end
  end

  defp manage_owner?(scope, _), do: may_create_ownerless?(scope)
end
