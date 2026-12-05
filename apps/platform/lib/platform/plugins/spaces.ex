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
    * `{:participant_joined, participant}` (a chat participant row).

  Ignore any other tuple you receive.

  ## Agents hear everything

  An agent added with `add_agent/2` is seated with `attention_mode: "all"`,
  the `"background"` kind defaults sit beside `"execution"` in
  `Platform.Chat.DispatchMembership` and `Platform.Chat.AttentionRouter`, and
  the router sends an un-mentioned message in a background space to every
  awake seated agent. So an agent hears every message the plugin posts,
  mentioned or not. An un-mentioned message an AGENT wrote reaches no other
  agent, so two seated agents cannot loop on each other's replies.

  ## Storage lives in Chat

  This module maps a plugin to its owner string (`"plugin:<folder name>"`)
  and delegates every read and write to `Platform.Chat.OwnedSpaces`, which
  holds the queries (task 01a246e2 stage 2). It runs no query of its own.
  Creation has no people side effects (see that module), and people surfaces
  leave background spaces out through `Platform.Chat.PeopleVisible`.

  ## "Hidden" is not a security boundary

  Hidden is a people-surface rule, NOT a security boundary. A runtime plugin
  runs with core's full authority; the namespace pre-scan only stops
  redefinition (ADR 0065); `plugin_records` has no org scoping. The owner
  columns are bookkeeping for get-or-create, listing and removal, nothing
  more: any code running in core can read or write any background space.
  """

  alias Platform.Chat
  alias Platform.Chat.OwnedSpaces
  alias Platform.Plugins.Loader

  @kind "background"
  @owner_prefix "plugin:"
  @default_messages 50
  @max_messages 200

  @type plugin :: String.t() | module()
  @type space :: OwnedSpaces.space()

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
  The plugin folder name that owns a background space (its `owner` is
  `"plugin:<name>"`), or nil for a space no plugin owns.
  """
  @spec owner_plugin(map()) :: String.t() | nil
  def owner_plugin(%{kind: @kind, owner: @owner_prefix <> name}), do: name
  def owner_plugin(_space), do: nil

  @doc """
  A live background space for `plugin` and `key`, created if missing and
  un-archived if archived. See the moduledoc.

  Returns `{:error, :archived_with_org}` for a row archived as part of an org
  archive or scheduled deletion (reviving it would fight the org lifecycle),
  and `{:error, changeset}` for an invalid key or an archived org.
  """
  @spec get_or_create(plugin(), String.t(), keyword()) ::
          {:ok, space()} | {:error, :archived_with_org | Ecto.Changeset.t()}
  def get_or_create(plugin, key, opts \\ []) when is_binary(key) do
    OwnedSpaces.get_or_create(owner(plugin), key, %{
      name: Keyword.get(opts, :name) || "#{plugin_name(plugin)}: #{key}",
      org_id: Keyword.get(opts, :org_id),
      metadata: Keyword.get(opts, :metadata, %{})
    })
  end

  @doc "The background space for `plugin` and `key`, archived or not, or nil."
  @spec get(plugin(), String.t()) :: space() | nil
  def get(plugin, key) when is_binary(key), do: OwnedSpaces.get(owner(plugin), key)

  @doc """
  One page of `plugin`'s background spaces, ordered by `owner_key`.

  Options: `:limit` (default 50, max 200), `:after` (the `next` cursor of the
  previous page), `:archived` (`false`, the default, for live spaces; `true`
  for archived ones).
  """
  @spec list(plugin(), keyword()) :: %{spaces: [space()], next: String.t() | nil}
  def list(plugin, opts \\ []), do: OwnedSpaces.list(owner(plugin), opts)

  @doc false
  # The query `list/2` runs, without its limit; public so the index test can
  # EXPLAIN exactly what is executed.
  @spec list_query(plugin(), keyword()) :: Ecto.Query.t()
  def list_query(plugin, opts \\ []), do: OwnedSpaces.list_query(owner(plugin), opts)

  @doc """
  Archives `plugin`'s space for `key` (an `UPDATE`, never a delete; messages
  are kept). Returns `{:ok, space}`, or `{:error, :not_found}`. Archiving an
  archived space returns it unchanged.
  """
  @spec archive(plugin(), String.t()) :: {:ok, space()} | {:error, :not_found}
  def archive(plugin, key) when is_binary(key), do: OwnedSpaces.archive(owner(plugin), key)

  @doc "How many live (non-archived) background spaces `plugin` has."
  @spec count(plugin()) :: non_neg_integer()
  def count(plugin), do: OwnedSpaces.count(owner(plugin))

  @doc """
  Live background space counts for every plugin, in one grouped query:
  `%{"summaries" => 3}`. Plugins with none are absent.
  """
  @spec count_by_plugin() :: %{String.t() => pos_integer()}
  def count_by_plugin do
    @owner_prefix
    |> OwnedSpaces.count_by_owner()
    |> Map.new(fn {@owner_prefix <> name, n} -> {name, n} end)
  end

  @doc """
  Seats agent `agent_id` in `space` so it hears every message there
  (`attention_mode: "all"`). Idempotent: an agent already seated is returned.
  """
  @spec add_agent(space(), binary()) :: {:ok, struct()} | {:error, term()}
  def add_agent(%{kind: @kind, id: space_id}, agent_id) when is_binary(agent_id) do
    Chat.add_agent_participant(space_id, agent_id, attention_mode: "all")
  end

  @doc """
  Posts `text` into `space` as the plugin (a per-space system participant
  named after the plugin, `opts[:display_name]` to override), through
  `Platform.Chat.post_message/2`, so it is stored, broadcast and routed to
  agent participants like any message. `opts[:metadata]` is stored on the
  message. Returns `{:error, :space_archived}` on an archived space.
  """
  @spec post(space(), String.t(), keyword()) :: {:ok, Chat.Message.t()} | {:error, term()}
  def post(%{kind: @kind} = space, text, opts \\ []) when is_binary(text) do
    @owner_prefix <> name = space.owner

    with {:ok, participant} <-
           OwnedSpaces.ensure_system_participant(space, plugin_participant_id(space), %{
             display_name: Keyword.get(opts, :display_name) || humanize(name)
           }) do
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: text,
        metadata: Map.merge(%{"source" => space.owner}, Keyword.get(opts, :metadata, %{}))
      })
    end
  end

  # Deterministic per space, as `Platform.Orchestration.ExecutionSpace` does
  # for its system participant, so the same author is reused on every post.
  defp plugin_participant_id(%{id: id, owner: owner}) do
    <<a::binary-size(8), b::binary-size(4), c::binary-size(4), d::binary-size(4),
      e::binary-size(12), _::binary>> =
      :crypto.hash(:sha256, "#{owner}:#{id}") |> Base.encode16(case: :lower)

    "#{a}-#{b}-#{c}-#{d}-#{e}"
  end

  @doc """
  The plugin's name as people read it: `"summaries"` -> `"Summaries"`.
  """
  @spec humanize(String.t()) :: String.t()
  def humanize(name), do: name |> String.replace("_", " ") |> String.capitalize()

  @doc """
  The newest messages of `space`, oldest first (newest last). `:limit`
  defaults to #{@default_messages}, max #{@max_messages}.
  """
  @spec messages(space(), keyword()) :: [Chat.Message.t()]
  def messages(%{kind: @kind, id: space_id}, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_messages) |> clamp(@max_messages)
    space_id |> Chat.list_messages(limit: limit) |> Enum.reverse()
  end

  @doc "Subscribes the calling process to `space`'s chat events (see the moduledoc)."
  @spec subscribe(space()) :: :ok | {:error, term()}
  def subscribe(%{kind: @kind, id: space_id}), do: Chat.PubSub.subscribe(space_id)

  defp clamp(n, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_n, _max), do: @default_messages
end
