defmodule Platform.Plugins.Spaces do
  @moduledoc """
  Background spaces for runtime plugins (task 01a246e2 stage 1, ADR 0065).

  A background space is a `chat_spaces` row of kind `"background"` that a
  plugin mints for its own work, typically one space per item it handles
  (a document to summarise, say). It is keyed by `(owner, owner_key)`, where
  `owner` is `"plugin:<folder name>"` and `owner_key` is the plugin's own key
  for the item (1 to 200 bytes). A partial unique index
  (`chat_spaces_owner_key_index`) keeps that pair unique.

  ## Example: a generic Summaries plugin

      {:ok, space} = Platform.Plugins.Spaces.get_or_create("summaries", "doc-1")
      {:ok, _} = Platform.Plugins.Spaces.add_agent(space, agent_id)
      :ok = Platform.Plugins.Spaces.subscribe(space)
      {:ok, _} = Platform.Plugins.Spaces.post(space, "Summarise this doc")
      # ... the agent replies through the normal chat path ...
      Platform.Plugins.Spaces.messages(space)

  Which agent to add, what to ask it and how its reply becomes the plugin's
  data are the plugin's business. Core defines no agent assignment and no
  structured reply format here.

  ## Functions

    * `get_or_create/3` - one `INSERT ... ON CONFLICT DO NOTHING` against the
      unique index, then a read by `(owner, owner_key)`. Concurrent callers for
      the same key all get the same row. An archived row for the key is
      un-archived and returned: get-or-create means "a live space for this
      key". Options (`:name`, `:org_id`, `:metadata`) apply only when the row
      is created; an existing row is returned as it is.
    * `get/2`, `archive/2`, `count/1`, `count_by_plugin/0`.
    * `list/2` - keyset-paginated on `owner_key` (`:limit` default 50, max
      200; `:after` cursor; `:archived` `false` for live spaces, `true` for
      archived ones). Returns `%{spaces: [...], next: cursor | nil}`; it never
      loads every space of a plugin.
    * `add_agent/2`, `post/3`, `messages/2`, `subscribe/1` - thin helpers over
      the existing chat functions (`Platform.Chat.add_agent_participant/3`,
      `Platform.Chat.post_message/2`, `Platform.Chat.list_messages/2`,
      `Platform.Chat.PubSub.subscribe/1`).

  `plugin` is the plugin's folder name (`"summaries"`) or any module under its
  namespace (`Plugins.Summaries`, `Plugins.Summaries.Page`).

  ## Events

  `subscribe/1` subscribes the calling process to the space's existing chat
  topic. Messages arrive as the chat events every space emits, including:

    * `{:new_message, %Platform.Chat.Message{}}` - a message was posted;
    * `{:message_updated, %Platform.Chat.Message{}}`;
    * `{:message_deleted, %Platform.Chat.Message{}}`;
    * `{:participant_joined, %Platform.Chat.Participant{}}`.

  Ignore any other tuple you receive.

  ## Agents hear everything

  An agent added with `add_agent/2` is seated with `attention_mode: "all"`,
  the `"background"` kind defaults sit beside `"execution"` in
  `Platform.Chat.DispatchMembership` and `Platform.Chat.AttentionRouter`, and
  the router sends an un-mentioned message in a background space to every
  awake seated agent. So an agent hears every message the plugin posts,
  mentioned or not. An un-mentioned message an AGENT wrote reaches no other
  agent, so two seated agents cannot loop on each other's replies.

  ## Creation has no people side effects

  `get_or_create/3` does not go through `Platform.Chat.create_space/1`: that
  function attaches the historian, seats a channel creator as admin and
  broadcasts `{:space_created, space}` on the global spaces topic every
  connected chat session listens to. A background space does none of that:
  no person is seated, nothing reaches a sidebar, and archive/un-archive are
  plain `UPDATE`s with no lifecycle broadcast.

  ## "Hidden" is not a security boundary

  Hidden is a people-surface rule, NOT a security boundary. A runtime plugin
  runs with core's full authority; the namespace pre-scan only stops
  redefinition (ADR 0065); `plugin_records` has no org scoping. The owner
  columns are bookkeeping for get-or-create, listing and removal, nothing
  more: any code running in core can read or write any background space.
  """

  import Ecto.Query, warn: false

  alias Platform.Chat
  alias Platform.Chat.{Participant, Space}
  alias Platform.Plugins.Loader
  alias Platform.Repo

  @kind "background"
  @owner_prefix "plugin:"
  @default_limit 50
  @max_limit 200
  @default_messages 50
  @max_messages 200

  @type plugin :: String.t() | module()

  @doc "The `owner` value stored for `plugin`: `\"plugin:<folder name>\"`."
  @spec owner(plugin()) :: String.t()
  def owner(plugin), do: @owner_prefix <> plugin_name(plugin)

  @doc """
  The plugin folder name for `plugin`, a folder name or a module under
  `Plugins.<CamelName>`. Raises `ArgumentError` for anything else.
  """
  @spec plugin_name(plugin()) :: String.t()
  def plugin_name(name) when is_binary(name) do
    if Loader.valid_name?(name),
      do: name,
      else: raise(ArgumentError, "not a plugin name: #{inspect(name)}")
  end

  def plugin_name(module) when is_atom(module) and not is_nil(module) do
    with ["Plugins", camel | _] <- Module.split(module),
         name = Macro.underscore(camel),
         true <- Loader.valid_name?(name),
         true <- Loader.namespace(name) == Module.concat(["Plugins", camel]) do
      name
    else
      _ -> raise ArgumentError, "not a plugin module: #{inspect(module)}"
    end
  rescue
    ArgumentError -> raise ArgumentError, "not a plugin module: #{inspect(module)}"
  end

  def plugin_name(other), do: raise(ArgumentError, "not a plugin: #{inspect(other)}")

  @doc """
  A live background space for `plugin` and `key`, created if missing and
  un-archived if archived. See the moduledoc.

  Returns `{:error, :archived_with_org}` for a row archived as part of an org
  archive or scheduled deletion (reviving it would fight the org lifecycle),
  and `{:error, changeset}` for an invalid key or an archived org.
  """
  @spec get_or_create(plugin(), String.t(), keyword()) ::
          {:ok, Space.t()} | {:error, :archived_with_org | Ecto.Changeset.t()}
  def get_or_create(plugin, key, opts \\ []) when is_binary(key) do
    owner = owner(plugin)

    changeset =
      %Space{kind: @kind, owner: owner, owner_key: key}
      |> Space.changeset(%{
        kind: @kind,
        name: Keyword.get(opts, :name) || "#{plugin_name(plugin)}: #{key}",
        org_id: Keyword.get(opts, :org_id),
        metadata: Keyword.get(opts, :metadata, %{})
      })
      |> Platform.Tenancy.Lifecycle.guard_org_active()

    with {:ok, _maybe_inserted} <-
           Repo.insert(changeset,
             on_conflict: :nothing,
             conflict_target: {:unsafe_fragment, "(owner, owner_key) WHERE owner IS NOT NULL"}
           ) do
      owner |> by_key(key) |> Repo.one!() |> revive()
    end
  end

  defp revive(%Space{archived_at: nil} = space), do: {:ok, space}

  defp revive(%Space{archived_cascade_org_id: nil, deletion_scheduled_at: nil} = space) do
    from(s in Space, where: s.id == ^space.id and not is_nil(s.archived_at))
    |> Repo.update_all(set: [archived_at: nil, updated_at: DateTime.utc_now()])

    {:ok, Repo.get!(Space, space.id)}
  end

  defp revive(%Space{}), do: {:error, :archived_with_org}

  @doc "The background space for `plugin` and `key`, archived or not, or nil."
  @spec get(plugin(), String.t()) :: Space.t() | nil
  def get(plugin, key) when is_binary(key), do: plugin |> owner() |> by_key(key) |> Repo.one()

  defp by_key(owner, key) do
    from(s in Space, where: s.owner == ^owner and s.owner_key == ^key and s.kind == @kind)
  end

  @doc """
  One page of `plugin`'s background spaces, ordered by `owner_key`.

  Options: `:limit` (default #{@default_limit}, max #{@max_limit}), `:after`
  (the `next` cursor of the previous page), `:archived` (`false`, the default,
  for live spaces; `true` for archived ones).
  """
  @spec list(plugin(), keyword()) :: %{spaces: [Space.t()], next: String.t() | nil}
  def list(plugin, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> clamp(@max_limit)
    rows = plugin |> list_query(opts) |> limit(^(limit + 1)) |> Repo.all()
    {page, rest} = Enum.split(rows, limit)
    next = if rest != [], do: List.last(page).owner_key

    %{spaces: page, next: next}
  end

  @doc false
  # The query `list/2` runs, without its limit; public so the index test can
  # EXPLAIN exactly what is executed.
  @spec list_query(plugin(), keyword()) :: Ecto.Query.t()
  def list_query(plugin, opts \\ []) do
    owner = owner(plugin)

    query =
      from(s in Space,
        where: s.owner == ^owner and s.kind == @kind,
        order_by: [asc: s.owner_key]
      )

    query =
      if Keyword.get(opts, :archived, false),
        do: where(query, [s], not is_nil(s.archived_at)),
        else: where(query, [s], is_nil(s.archived_at))

    case Keyword.get(opts, :after) do
      cursor when is_binary(cursor) -> where(query, [s], s.owner_key > ^cursor)
      _ -> query
    end
  end

  @doc """
  Archives `plugin`'s space for `key` (an `UPDATE`, never a delete; messages
  are kept). Returns `{:ok, space}`, or `{:error, :not_found}`. Archiving an
  archived space returns it unchanged.
  """
  @spec archive(plugin(), String.t()) :: {:ok, Space.t()} | {:error, :not_found}
  def archive(plugin, key) when is_binary(key) do
    owner = owner(plugin)
    now = DateTime.utc_now()

    owner
    |> by_key(key)
    |> where([s], is_nil(s.archived_at))
    |> Repo.update_all(set: [archived_at: now, updated_at: now])

    case owner |> by_key(key) |> Repo.one() do
      nil -> {:error, :not_found}
      space -> {:ok, space}
    end
  end

  @doc "How many live (non-archived) background spaces `plugin` has."
  @spec count(plugin()) :: non_neg_integer()
  def count(plugin) do
    owner = owner(plugin)

    from(s in Space,
      where: s.owner == ^owner and s.kind == @kind and is_nil(s.archived_at),
      select: count(s.id)
    )
    |> Repo.one()
  end

  @doc """
  Live background space counts for every plugin, in one grouped query:
  `%{"summaries" => 3}`. Plugins with none are absent.
  """
  @spec count_by_plugin() :: %{String.t() => pos_integer()}
  def count_by_plugin do
    prefix = @owner_prefix <> "%"

    from(s in Space,
      where: like(s.owner, ^prefix) and s.kind == @kind and is_nil(s.archived_at),
      group_by: s.owner,
      select: {s.owner, count(s.id)}
    )
    |> Repo.all()
    |> Map.new(fn {@owner_prefix <> name, n} -> {name, n} end)
  end

  @doc """
  Seats agent `agent_id` in `space` so it hears every message there
  (`attention_mode: "all"`). Idempotent: an agent already seated is returned.
  """
  @spec add_agent(Space.t(), binary()) :: {:ok, Participant.t()} | {:error, term()}
  def add_agent(%Space{kind: @kind} = space, agent_id) when is_binary(agent_id) do
    Chat.add_agent_participant(space.id, agent_id, attention_mode: "all")
  end

  @doc """
  Posts `text` into `space` as the plugin (a per-space system participant
  named after the plugin, `opts[:display_name]` to override), through
  `Platform.Chat.post_message/2`, so it is stored, broadcast and routed to
  agent participants like any message. `opts[:metadata]` is stored on the
  message. Returns `{:error, :space_archived}` on an archived space.
  """
  @spec post(Space.t(), String.t(), keyword()) :: {:ok, Chat.Message.t()} | {:error, term()}
  def post(%Space{kind: @kind} = space, text, opts \\ []) when is_binary(text) do
    with {:ok, participant} <- ensure_plugin_participant(space, opts) do
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: text,
        metadata: Map.merge(%{"source" => space.owner}, Keyword.get(opts, :metadata, %{}))
      })
    end
  end

  defp ensure_plugin_participant(%Space{} = space, opts) do
    participant_id = plugin_participant_id(space)

    case Repo.get_by(Participant,
           space_id: space.id,
           participant_type: "system",
           participant_id: participant_id
         ) do
      %Participant{} = p ->
        {:ok, p}

      nil ->
        "plugin:" <> name = space.owner

        Chat.add_participant(space.id, %{
          participant_type: "system",
          participant_id: participant_id,
          display_name: Keyword.get(opts, :display_name) || humanize(name),
          attention_mode: "mention",
          joined_at: DateTime.utc_now()
        })
    end
  end

  # Deterministic per space, as `Platform.Orchestration.ExecutionSpace` does
  # for its system participant, so the same author is reused on every post.
  defp plugin_participant_id(%Space{id: id, owner: owner}) do
    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
      e::binary-size(12), _::binary>> =
      :crypto.hash(:sha256, "#{owner}:#{id}") |> Base.encode16(case: :lower)

    "#{a}-#{b}-#{c}-#{d}-#{e}"
  end

  defp humanize(name), do: name |> String.replace("_", " ") |> String.capitalize()

  @doc """
  The newest messages of `space`, oldest first (newest last). `:limit`
  defaults to #{@default_messages}, max #{@max_messages}.
  """
  @spec messages(Space.t(), keyword()) :: [Chat.Message.t()]
  def messages(%Space{kind: @kind} = space, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_messages) |> clamp(@max_messages)
    space.id |> Chat.list_messages(limit: limit) |> Enum.reverse()
  end

  @doc "Subscribes the calling process to `space`'s chat events (see the moduledoc)."
  @spec subscribe(Space.t()) :: :ok | {:error, term()}
  def subscribe(%Space{kind: @kind} = space), do: Chat.PubSub.subscribe(space.id)

  defp clamp(n, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_n, _max), do: @default_limit
end
