defmodule Platform.Plugins.Inbox do
  @moduledoc """
  How a runtime plugin puts items in people's inboxes (task 01a25b38 stage
  3, plugin API 1; `0065-runtime-plugins.md § 16. Publishing to the inbox`). This module is the plugin's one way in: a plugin never
  calls `Platform.Inbox` and never subscribes to its topics.

  Every call takes the plugin's extension module. Core resolves the
  plugin's registered name from the plugins that are on
  (`Platform.Plugins.Registry.active_entries/0`) and refuses a module that is
  not one, so the name an item carries is core's, never the caller's.

  ## Items

  A plugin publishes items of the kinds its own `inbox_kinds/0` declares,
  and no others: a core kind or another plugin's kind is refused with
  `"Not your inbox kind"`. Each item names a string `key` (1 to 200
  characters) the plugin chooses, such as a record id. Core stores the row
  with `source_type` `"plugin:<name>"` and a `source_id` that is the UUIDv5
  of `"plugin:<name>:<kind>:<key>"` (`source_id/3`), so `update/4`,
  `dismiss/4` and `delete/4` find it again by the same key.

  Publishing the same key again inserts a fresh row for each recipient, as
  every inbox producer does (`Platform.Inbox` moduledoc: no dedup, no
  resurrection of a dismissed row). To change an item in place, call
  `update/4`.

  A title over 255 characters is cut by core and ended with "…", never
  refused, so a generated title still publishes.

  ## Recipients

    * `{:user, user_id}` or a list of user ids;
    * `{:role, role_key}` — the people holding that Access role in this
      install's ROOT org when the call runs
      (`Platform.Access.Roles.user_ids_holding/2`), one row each. A child
      org's holders of the same role are not reached: a role is per org.
      Someone who gains the role later does not get the item. (A later
      `{:role, role_key, org_id}`, for an item pushed from headquarters to one
      location, stays possible; it is not built.)

  External users never receive a plugin's item: they are dropped from the
  recipients, whether named directly or reached through a role. Agents are
  not recipients: `{:agent, _}`, and any id that is not a person's, is
  refused. At most 500 recipients per call; more is refused and nothing
  is written.

  ## The plugin's name on its items

  An item a plugin publishes carries the plugin's name in front of people
  (and its push is titled with it), so the name may not pose as core:
  `publish/2` refuses while the plugin's display name
  (`Platform.Plugins.display_name/1`) is over 24 characters or matches one of
  `reserved_names/0` (core's surfaces and this install's own name), ignoring
  case and spaces. This is checked when the
  plugin publishes, not when it loads, so it never switches a plugin off.

  ## Push

  A kind declared with `push: true` also sends a push notification to each
  recipient, titled with the plugin's name, with the item's title as its
  body (`Platform.Inbox.push_kinds/0`). A push failure never fails the
  publish. Mobile's approvals stay core's own.

  ## When the plugin is switched off

  Its items stay in people's inboxes, readable; nothing is deleted.
  """

  alias Platform.Inbox
  alias Platform.Plugins.Registry

  @max_recipients 500
  @key_max 200
  @name_max 24
  # Core's own names. The install's own name is added at publish time from
  # the database (the root org), never written here: an install's identity
  # belongs in its database or config, not in the public tree.
  @reserved ~w(Burrow Inbox Approvals Chat Tasks Goals Social Meetings Admin Updates Plugins Calendar Agents)
  # The UUID namespace a plugin item's source id is derived in.
  @namespace Ecto.UUID.dump!("7d0b4c38-3a4e-5c55-9f2e-4b1f1c2e9a61")

  @typedoc "Who a published item reaches (see the moduledoc)."
  @type recipients :: {:user, binary()} | {:role, String.t()} | [binary()]

  @doc """
  The names a plugin's display name may not match, ignoring case and
  spaces: core's own surfaces, then this install's own name (its root org's
  name) and any names in `config :platform, :plugins_reserved_names`. Read
  per call.
  """
  @spec reserved_names() :: [String.t()]
  def reserved_names do
    install = install_name()

    configured =
      for name <- List.wrap(Application.get_env(:platform, :plugins_reserved_names, [])),
          is_binary(name),
          do: name

    Enum.uniq(@reserved ++ install ++ configured)
  end

  @doc "The most recipients one `publish/2` may reach."
  @spec max_recipients() :: pos_integer()
  def max_recipients, do: @max_recipients

  @doc """
  The `source_id` of plugin `name`'s item `key` of `kind`: the UUIDv5 of
  `"plugin:<name>:<kind>:<key>"`.
  """
  @spec source_id(String.t(), String.t(), String.t()) :: Ecto.UUID.t()
  def source_id(name, kind, key) do
    <<a::48, _v::4, b::12, _r::2, c::62, _rest::binary>> =
      :crypto.hash(:sha, @namespace <> "plugin:#{name}:#{kind}:#{key}")

    Ecto.UUID.cast!(<<a::48, 5::4, b::12, 2::2, c::62>>)
  end

  @doc """
  Publishes one item to each recipient. `attrs`: `:kind`, `:key`, `:to`
  (see `t:recipients/0`), `:title`, and optional `:body` and `:url`.
  Returns `{:ok, %{delivered: n}}`, n being the rows written, or
  `{:error, reason}` with a reason the plugin can show.
  """
  @spec publish(module(), map()) :: {:ok, %{delivered: non_neg_integer()}} | {:error, String.t()}
  def publish(module, attrs) when is_map(attrs) do
    with {:ok, name} <- plugin_name(module),
         :ok <- check_display_name(Platform.Plugins.display_name(name)),
         {:ok, kind} <- own_kind(name, attrs[:kind]),
         {:ok, key} <- key(attrs[:key]),
         {:ok, title} <- title(attrs[:title]),
         {:ok, user_ids} <- recipients(attrs[:to]) do
      row = %{
        kind: kind,
        source_type: source_type(name),
        source_id: source_id(name, kind, key),
        title: title,
        body: attrs[:body],
        url: attrs[:url]
      }

      delivered =
        Enum.count(user_ids, fn user_id ->
          match?({:ok, _}, Inbox.emit(Map.put(row, :user_id, user_id)))
        end)

      {:ok, %{delivered: delivered}}
    end
  end

  def publish(_module, _attrs), do: {:error, "Pass a map of item fields."}

  @doc """
  Changes the `:title`, `:body` and `:url` of every row of item `key` in
  place, for everyone it reached, dismissed or not. Returns
  `{:ok, rows_changed}`.
  """
  @spec update(module(), String.t(), String.t(), map()) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def update(module, kind, key, attrs) when is_map(attrs) do
    with {:ok, name, kind, key} <- resolve(module, kind, key) do
      Inbox.update_by_source(source_type(name), source_id(name, kind, key), attrs)
    end
  end

  @doc """
  Dismisses item `key` for `user_id`, or for everyone it reached with
  `:all`. Returns `{:ok, rows_dismissed}`.
  """
  @spec dismiss(module(), String.t(), String.t(), binary() | :all) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def dismiss(module, kind, key, who) do
    by_source(module, kind, key, who, &Inbox.dismiss_by_source(&1, &2, &3, kind: &4))
  end

  @doc """
  Deletes item `key` for `user_id`, or for everyone it reached with `:all`:
  withdrawn, not dealt with. Returns `{:ok, rows_deleted}`.
  """
  @spec delete(module(), String.t(), String.t(), binary() | :all) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  def delete(module, kind, key, who) do
    by_source(module, kind, key, who, &Inbox.delete_by_source(&1, &2, &3, kind: &4))
  end

  defp by_source(module, kind, key, who, fun) do
    with {:ok, name, kind, key} <- resolve(module, kind, key),
         {:ok, user_ids} <- who(who, name, kind, key) do
      type = source_type(name)
      id = source_id(name, kind, key)

      {:ok,
       Enum.reduce(user_ids, 0, fn user_id, acc ->
         {:ok, n} = fun.(user_id, type, id, kind)
         acc + n
       end)}
    end
  end

  defp who(:all, name, kind, key),
    do: {:ok, Inbox.user_ids_for_source(source_type(name), source_id(name, kind, key))}

  defp who(user_id, _name, _kind, _key) when is_binary(user_id) do
    if Platform.UUID.valid?(user_id),
      do: {:ok, [user_id]},
      else: {:error, "Not a person: #{inspect(user_id)}"}
  end

  defp who(_other, _name, _kind, _key), do: {:error, "Pass a user id or :all."}

  defp resolve(module, kind, key) do
    with {:ok, name} <- plugin_name(module),
         {:ok, kind} <- own_kind(name, kind),
         {:ok, key} <- key(key) do
      {:ok, name, kind, key}
    end
  end

  defp source_type(name), do: "plugin:" <> name

  # ── Checks ───────────────────────────────────────────────────────────

  defp plugin_name(module) when is_atom(module) do
    case Enum.find(Registry.active_entries(), fn {_name, m} -> m == module end) do
      {name, _} -> {:ok, name}
      nil -> {:error, "Not a plugin that is on"}
    end
  end

  defp plugin_name(_module), do: {:error, "Not a plugin that is on"}

  @doc """
  `:ok` when `display_name` may stand on a plugin's items, else
  `{:error, reason}` (see the moduledoc).
  """
  @spec check_display_name(String.t()) :: :ok | {:error, String.t()}
  def check_display_name(display_name) when is_binary(display_name) do
    trimmed = String.trim(display_name)
    folded = fold(display_name)

    cond do
      String.length(trimmed) > @name_max ->
        {:error,
         "The plugin's name #{inspect(trimmed)} is over #{@name_max} characters; " <>
           "shorten its first page's title to publish."}

      reserved = Enum.find(reserved_names(), &(fold(&1) == folded)) ->
        {:error,
         "The plugin's name #{inspect(trimmed)} is reserved for #{reserved} in core; " <>
           "rename its first page to publish."}

      true ->
        :ok
    end
  end

  defp install_name do
    case root_org() do
      %{name: name} when is_binary(name) and name != "" -> [name]
      _ -> []
    end
  end

  # The install's root org: whose roles `{:role, key}` names, and whose name
  # is reserved. A read failure is no root org.
  defp root_org do
    Platform.Tenancy.get_root_org()
  rescue
    _ -> nil
  end

  defp fold(name), do: name |> String.downcase() |> String.replace(~r/\s+/u, "")

  defp own_kind(name, kind) when is_binary(kind) do
    owned? =
      Enum.any?(Platform.Extensions.inbox_kinds(), fn k ->
        k.kind == kind and Map.get(k, :plugin) == name
      end)

    if owned?, do: {:ok, kind}, else: {:error, "Not your inbox kind"}
  end

  defp own_kind(_name, _kind), do: {:error, "Not your inbox kind"}

  defp key(key) when is_binary(key) do
    length = String.length(key)

    if length >= 1 and length <= @key_max,
      do: {:ok, key},
      else: {:error, "The key must be 1 to #{@key_max} characters."}
  end

  defp key(_key), do: {:error, "The key must be 1 to #{@key_max} characters."}

  defp title(title) when is_binary(title) do
    if String.trim(title) == "", do: {:error, "The title is blank."}, else: {:ok, title}
  end

  defp title(_title), do: {:error, "The title must be a string."}

  defp recipients({:user, user_id}), do: recipients([user_id])

  defp recipients({:role, role_key}) when is_binary(role_key) do
    case root_org() do
      %{id: org_id} -> checked(Platform.Access.Roles.user_ids_holding(org_id, role_key), :drop)
      nil -> {:ok, []}
    end
  end

  defp recipients({:agent, _}), do: {:error, "Agents cannot receive a plugin's inbox items."}
  defp recipients(user_ids) when is_list(user_ids), do: checked(user_ids, :refuse)

  defp recipients(_other),
    do: {:error, "Pass to: {:user, id}, {:role, key} or a list of user ids."}

  defp checked(user_ids, unknown) do
    user_ids = Enum.uniq(user_ids)

    cond do
      length(user_ids) > @max_recipients ->
        {:error, "Too many recipients: #{length(user_ids)}; at most #{@max_recipients} per call."}

      bad = Enum.find(user_ids, &(not (is_binary(&1) and Platform.UUID.valid?(&1)))) ->
        {:error, "Not a person: #{inspect(bad)}"}

      true ->
        people(user_ids, unknown)
    end
  end

  # A named id must be a current person's (an agent's id is not, nor an
  # archived user's); a role's holders who are not are skipped. External
  # users are always dropped, so a plugin's item never reaches one.
  defp people([], _unknown), do: {:ok, []}

  defp people(user_ids, unknown) do
    users = Platform.Accounts.get_users_map(user_ids)

    case {Enum.reject(user_ids, &Map.has_key?(users, &1)), unknown} do
      {[missing | _], :refuse} ->
        {:error, "Not a person: #{inspect(missing)}"}

      _ ->
        known = Enum.filter(user_ids, &Map.has_key?(users, &1))
        external = Platform.Tenancy.external_user_ids(known)
        {:ok, Enum.reject(known, &MapSet.member?(external, &1))}
    end
  end
end
