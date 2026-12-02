defmodule Platform.Rollup.Feed do
  @moduledoc """
  Builds this install's rollup feed in the documented `burrow-rollup-feed`
  v1 format (ADR 0062, task 01a23287 stage 1; the contract is
  `docs/federation/rollup-feed-v1.md`).

  The feed is free and open: `mix platform.rollup.export_feed` writes it on
  any install, with no licence and no network. A location linked to a
  headquarters install pushes the same bytes (stage 3). This module only
  READS the Repo; it sends nothing anywhere.

  ## An allow-list, not a deny-list

  The feed queries exactly three sources and nothing else:

    * `org_wiki_pages` whose `file_key` `Platform.Org.Wiki.Routing`
      classifies as a Historian-written page (`kind: :page`,
      `write_role: :historian`) in the `org`, `project/<id>` or
      `space/<id>` namespace, the last only for a space the feed may carry.
      `space/<id>/private/...` notes (`:private`), product `burrow/` pages
      (`:product`) and anything unknown drop. So does any page carrying a
      `readers:` frontmatter key (`Platform.Org.Wiki.Readers`) and any
      `org/page/people/<slug>/private.md`, whatever its frontmatter.
    * `org_wiki_journal_entries`, under the same namespace rule.
    * `chat_messages` through `Platform.Chat.rollup_eligible_messages_query/1`,
      which owns the channel allow-list (kind channel, not direct, not
      archived, not mail-bound, not external).

  A table that is not named above is not in the feed: meeting transcripts,
  the vault, attachments and file bytes, mail and calendar, users and their
  emails. A new table is excluded until someone adds it here on purpose. The
  header's `never_sent` names these classes for whoever reads the feed.

  ## Limits

  Active `Platform.Rollup.Limits` are applied IN THE QUERY, so a limited
  item is never loaded, and travel in the header as category, target id,
  setter display name and time. A limited space appears only as its id.

  ## Cursor, tombstones and resends

  `build(cursor_from, opts)` carries items created, edited or deleted in
  `(cursor_from, cursor_to]`, where `cursor_to` is the build's own clock.
  `nil` means the whole history. Then:

    * a message deleted in the window becomes a `tombstone`;
    * every item under a limit SET in the window becomes a `tombstone`, so
      headquarters deletes what it already holds. Without a ledger the
      feed cannot know what was sent, so it retracts every matching item;
      pass `sent_item_ids:` (stage 3's ledger) to narrow that to items that
      were actually sent;
    * every item a limit CLEARED in the window had withheld is sent again,
      whatever its age, unless another active limit still covers it.

  Tombstones carry an id, the kind they retract and a space id. Never a
  title, a body, a path or a name.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Org.Wiki.Routing
  alias Platform.Org.WikiJournalEntry
  alias Platform.Org.WikiPage
  alias Platform.Repo
  alias Platform.Rollup.Limits
  alias Platform.Tenancy

  @format "burrow-rollup-feed"
  @version 1

  @never_sent ~w(
    direct_messages
    group_messages
    execution_spaces
    system_spaces
    meeting_spaces
    meeting_transcripts
    vault_and_credentials
    private_agent_notes
    people_private_pages
    product_docs
    attachments_and_files
    mail_and_calendar
    user_emails_and_accounts
  )

  @header_keys ~w(format version install_id install_name base_url generated_at cursor_from
                  cursor_to limits never_sent)
  @item_keys ~w(kind id source_path space title body author created_at updated_at url)

  @people_private_re ~r{\Aorg/page/people/[^/]+/private\.md\z}

  @type t :: %{header: map(), items: [map()]}

  @doc "The header keys, in documented order (`docs/federation/rollup-feed-v1.md`)."
  @spec header_keys() :: [String.t()]
  def header_keys, do: @header_keys

  @doc "The item keys, in documented order."
  @spec item_keys() :: [String.t()]
  def item_keys, do: @item_keys

  @doc "The `never_sent` classes the header lists."
  @spec never_sent() :: [String.t()]
  def never_sent, do: @never_sent

  @doc """
  Build the feed for `(cursor_from, now]`. `cursor_from` is a `DateTime` or
  `nil` (the whole history).

  Options:

    * `:now` — the upper cursor (default `DateTime.utc_now/0`);
    * `:install_id` / `:install_name` — default the root org's id and name;
    * `:base_url` — default `PlatformWeb.Endpoint.url/0`;
    * `:sent_item_ids` — a set of item ids already sent (stage 3's ledger);
      when given, limit tombstones are emitted only for those.
  """
  @spec build(DateTime.t() | nil, keyword()) :: t()
  def build(cursor_from, opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    {install_id, install_name} = install_identity(opts)
    base_url = Keyword.get(opts, :base_url) || PlatformWeb.Endpoint.url()

    active = Limits.active()
    limits = limit_filter(active)
    eligible_spaces = eligible_space_ids()
    ctx = %{base_url: base_url, eligible: eligible_spaces, now: now}

    window = %{since: cursor_from, until: now, space: nil, limits: limits}

    items =
      fetch(:page, window, ctx) ++
        fetch(:journal_entry, window, ctx) ++ fetch(:message, window, ctx)

    %{newly_set: newly_set, newly_cleared: newly_cleared} =
      Limits.changed_since(cursor_from, now)

    resent =
      Enum.flat_map(newly_cleared, fn limit ->
        scope_fetch(limit, %{since: nil, until: now, limits: limits}, ctx)
      end)

    deleted = deleted_message_tombstones(cursor_from, now, limits)

    limit_tombstones =
      newly_set
      |> Enum.flat_map(fn limit ->
        limit
        |> scope_fetch(%{since: nil, until: now, limits: limit_filter([])}, ctx)
        |> Enum.map(&tombstone(&1, limit.set_at))
      end)
      |> narrow_to_sent(Keyword.get(opts, :sent_item_ids))

    items =
      (items ++ resent)
      |> Enum.uniq_by(& &1["id"])
      |> then(&(&1 ++ deleted ++ limit_tombstones))
      |> Enum.uniq_by(&{&1["kind"], &1["id"]})
      |> Enum.sort_by(&{&1["updated_at"], &1["id"]})

    header = %{
      "format" => @format,
      "version" => @version,
      "install_id" => install_id,
      "install_name" => install_name,
      "base_url" => base_url,
      "generated_at" => DateTime.to_iso8601(now),
      "cursor_from" => cursor_from && DateTime.to_iso8601(cursor_from),
      "cursor_to" => DateTime.to_iso8601(now),
      "limits" => Limits.header_entries(),
      "never_sent" => @never_sent
    }

    %{header: header, items: items}
  end

  @doc """
  Encode a built feed as JSON Lines: the header on line 1, one item per line
  after it, each line ending in `\\n`. Keys are written in documented order.
  """
  @spec encode(t()) :: iodata()
  def encode(%{header: header, items: items}) do
    [encode_line(header, @header_keys) | Enum.map(items, &encode_line(&1, item_keys_for(&1)))]
  end

  # A tombstone also names the kind it retracts (`of`), after the item keys.
  defp item_keys_for(%{"kind" => "tombstone"}), do: @item_keys ++ ["of"]
  defp item_keys_for(_item), do: @item_keys

  defp encode_line(map, keys) do
    ordered = Jason.OrderedObject.new(Enum.map(keys, &{&1, Map.get(map, &1)}))
    [Jason.encode_to_iodata!(ordered), ?\n]
  end

  ## ── Sources ──────────────────────────────────────────────────────────

  # A limit's scope: what it withholds, across sources.
  defp scope_fetch(%{category: "space", target_id: id}, window, ctx) do
    window = Map.put(window, :space, id)

    fetch(:page, window, ctx) ++
      fetch(:journal_entry, window, ctx) ++ fetch(:message, window, ctx)
  end

  defp scope_fetch(%{category: "pages"}, window, ctx),
    do: fetch(:page, Map.put(window, :space, nil), ctx)

  defp scope_fetch(%{category: "journal"}, window, ctx),
    do: fetch(:journal_entry, Map.put(window, :space, nil), ctx)

  defp scope_fetch(%{category: "messages"}, window, ctx),
    do: fetch(:message, Map.put(window, :space, nil), ctx)

  defp fetch(:page, %{limits: %{pages?: true}}, _ctx), do: []

  defp fetch(:page, window, ctx) do
    from(p in WikiPage,
      where: is_nil(fragment("? -> 'readers'", p.frontmatter)),
      order_by: [asc: p.updated_at, asc: p.id]
    )
    |> time_window(:updated_at, window)
    |> page_space_filter(window)
    |> Repo.all()
    |> Enum.filter(&carried_page?(&1.file_key, ctx.eligible))
    |> render_pages(ctx)
  end

  defp fetch(:journal_entry, %{limits: %{journal?: true}}, _ctx), do: []

  defp fetch(:journal_entry, window, ctx) do
    from(j in WikiJournalEntry, order_by: [asc: j.inserted_at, asc: j.id])
    |> time_window(:inserted_at, window)
    |> journal_space_filter(window)
    |> Repo.all()
    |> Enum.filter(&carried_journal?(&1, ctx.eligible))
    |> render_journal(ctx)
  end

  defp fetch(:message, %{limits: %{messages?: true}}, _ctx), do: []

  defp fetch(:message, window, ctx) do
    Chat.rollup_eligible_messages_query()
    |> message_window(window)
    |> message_space_filter(window)
    |> select([m, s], {m, s.slug})
    |> order_by([m, _s], asc: m.inserted_at, asc: m.id)
    |> Repo.all()
    |> Enum.map(fn {m, slug} -> render_message(m, slug, ctx) end)
  end

  defp deleted_message_tombstones(nil, _now, _limits), do: []
  defp deleted_message_tombstones(_from, _now, %{messages?: true}), do: []

  defp deleted_message_tombstones(from, now, limits) do
    Chat.rollup_eligible_messages_query(include_deleted: true)
    |> where([m, _s], not is_nil(m.deleted_at) and m.deleted_at > ^from and m.deleted_at <= ^now)
    |> message_space_filter(%{space: nil, limits: limits})
    |> Repo.all()
    |> Enum.map(fn m ->
      tombstone(
        %{"kind" => "message", "id" => m.id, "space" => %{"id" => m.space_id}},
        m.deleted_at
      )
    end)
  end

  ## ── Query filters ────────────────────────────────────────────────────

  defp time_window(query, field, %{since: since, until: until}) do
    query = where(query, [r], field(r, ^field) <= ^until)
    if since, do: where(query, [r], field(r, ^field) > ^since), else: query
  end

  defp message_window(query, %{since: since, until: until}) do
    query = where(query, [m, _s], coalesce(m.edited_at, m.inserted_at) <= ^until)

    if since,
      do: where(query, [m, _s], coalesce(m.edited_at, m.inserted_at) > ^since),
      else: query
  end

  defp page_space_filter(query, %{space: space_id, limits: %{spaces: limited}}) do
    query =
      case limited do
        [] ->
          query

        ids ->
          where(
            query,
            [p],
            not (like(p.file_key, "space/%") and
                   fragment("split_part(?, '/', 2)", p.file_key) in type(^ids, {:array, :string}))
          )
      end

    case space_id do
      nil -> query
      id -> where(query, [p], like(p.file_key, ^"space/#{id}/page/%"))
    end
  end

  defp journal_space_filter(query, %{space: space_id, limits: %{spaces: limited}}) do
    query =
      case limited do
        [] ->
          query

        ids ->
          namespaces = Enum.map(ids, &"space/#{&1}")

          where(
            query,
            [j],
            fragment("coalesce(? ->> 'namespace', 'org')", j.metadata) not in type(
              ^namespaces,
              {:array, :string}
            )
          )
      end

    case space_id do
      nil ->
        query

      id ->
        where(query, [j], fragment("? ->> 'namespace'", j.metadata) == ^"space/#{id}")
    end
  end

  defp message_space_filter(query, %{space: space_id, limits: %{spaces: limited}}) do
    query =
      case limited do
        [] -> query
        ids -> where(query, [m, _s], m.space_id not in ^ids)
      end

    case space_id do
      nil -> query
      id -> where(query, [m, _s], m.space_id == ^id)
    end
  end

  defp limit_filter(limits) do
    categories = MapSet.new(limits, & &1.category)

    %{
      pages?: MapSet.member?(categories, "pages"),
      journal?: MapSet.member?(categories, "journal"),
      messages?: MapSet.member?(categories, "messages"),
      spaces: for(%{category: "space", target_id: id} <- limits, do: id)
    }
  end

  defp eligible_space_ids do
    Chat.rollup_eligible_spaces_query()
    |> select([s], s.id)
    |> Repo.all()
    |> MapSet.new()
  end

  ## ── Routing classification ───────────────────────────────────────────

  defp carried_page?(file_key, eligible) do
    case Routing.classify(file_key) do
      %{kind: :page, write_role: :historian, namespace: ns} ->
        not Regex.match?(@people_private_re, file_key) and carried_namespace?(ns, eligible)

      _ ->
        false
    end
  end

  defp carried_journal?(entry, eligible) do
    case Routing.classify(journal_path(entry)) do
      %{kind: :journal, namespace: ns} -> carried_namespace?(ns, eligible)
      _ -> false
    end
  end

  defp carried_namespace?("org", _eligible), do: true
  defp carried_namespace?("project/" <> _, _eligible), do: true
  defp carried_namespace?("space/" <> id, eligible), do: MapSet.member?(eligible, id)
  defp carried_namespace?(_, _), do: false

  defp journal_namespace(%WikiJournalEntry{metadata: %{"namespace" => ns}}) when is_binary(ns),
    do: ns

  defp journal_namespace(_), do: "org"

  defp journal_path(entry),
    do: "#{journal_namespace(entry)}/journal/#{Date.to_iso8601(entry.date)}.md"

  ## ── Rendering ────────────────────────────────────────────────────────

  defp render_pages(pages, ctx) do
    names = display_names(Enum.map(pages, & &1.updated_by))

    Enum.map(pages, fn p ->
      %{
        "kind" => "page",
        "id" => p.id,
        "source_path" => p.file_key,
        "space" => namespace_space(p.file_key),
        "title" => page_title(p),
        "body" => p.content || "",
        "author" => %{"display_name" => Map.get(names, p.updated_by)},
        "created_at" => iso(p.inserted_at),
        "updated_at" => iso(p.updated_at),
        "url" => ctx.base_url <> "/org_memory/" <> p.file_key
      }
    end)
  end

  defp render_journal(entries, ctx) do
    names = display_names(Enum.map(entries, & &1.authored_by))

    Enum.map(entries, fn j ->
      path = journal_path(j)

      %{
        "kind" => "journal_entry",
        "id" => j.id,
        "source_path" => path,
        "space" => namespace_space(path),
        "title" => "Journal, #{Date.to_iso8601(j.date)}",
        "body" => j.content || "",
        "author" => %{"display_name" => Map.get(names, j.authored_by)},
        "created_at" => iso(j.inserted_at),
        "updated_at" => iso(j.inserted_at),
        "url" => ctx.base_url <> "/org_memory/" <> path
      }
    end)
  end

  defp render_message(m, slug, ctx) do
    %{
      "kind" => "message",
      "id" => m.id,
      "source_path" => "chat/#{m.space_id}/#{m.id}",
      "space" => %{"id" => m.space_id},
      "title" => nil,
      "body" => m.content || "",
      "author" => %{"display_name" => m.author_display_name},
      "created_at" => iso(m.inserted_at),
      "updated_at" => iso(m.edited_at || m.inserted_at),
      "url" => ctx.base_url <> "/chat/" <> to_string(slug || m.space_id)
    }
  end

  defp tombstone(%{"kind" => of, "id" => id} = item, at) do
    %{
      "kind" => "tombstone",
      "of" => of,
      "id" => id,
      "source_path" => nil,
      "space" => tombstone_space(item),
      "title" => nil,
      "body" => nil,
      "author" => nil,
      "created_at" => nil,
      "updated_at" => iso(at),
      "url" => nil
    }
  end

  defp tombstone_space(%{"space" => %{"id" => id}}), do: %{"id" => id}
  defp tombstone_space(_), do: nil

  defp narrow_to_sent(tombstones, nil), do: tombstones

  defp narrow_to_sent(tombstones, sent) do
    sent = MapSet.new(sent)
    Enum.filter(tombstones, &MapSet.member?(sent, &1["id"]))
  end

  defp namespace_space("space/" <> rest) do
    [id | _] = String.split(rest, "/", parts: 2)
    %{"id" => id}
  end

  defp namespace_space(_), do: nil

  defp page_title(%WikiPage{frontmatter: %{"title" => title}})
       when is_binary(title) and title != "",
       do: title

  defp page_title(%WikiPage{file_key: key}) do
    key |> Path.basename() |> Path.rootname()
  end

  # Display names only: never an email or account field.
  defp display_names(ids) do
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    case ids do
      [] ->
        %{}

      ids ->
        users = from(u in User, where: u.id in ^ids, select: {u.id, u.name}) |> Repo.all()
        agents = from(a in Agent, where: a.id in ^ids, select: {a.id, a.name}) |> Repo.all()
        Map.new(agents ++ users)
    end
  end

  defp install_identity(opts) do
    root = Tenancy.get_root_org()

    {Keyword.get(opts, :install_id) || (root && root.id),
     Keyword.get(opts, :install_name) || (root && root.name)}
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt) <> "Z"
end
