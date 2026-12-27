defmodule Platform.Audit do
  @moduledoc """
  Platform-wide event stream.

  Events are facts stored in an append-only table. The only exception to
  "append-only" is `clear_personal_details/2`, which removes a deleted
  person's email address, name, IP address and session id from existing rows
  and keeps the rows. Nothing else updates or deletes an event.

  This module provides three access patterns:

  - `record/1`  — persist a single event (used by the telemetry handler)
  - `stream/1`  — lazy `Repo.stream` for replay and state derivation
  - `list/1`    — keyset-paginated listing for API consumers

  ## Replay and state derivation

      Repo.transaction(fn ->
        Audit.stream(actor_id: user_id, since: thirty_days_ago)
        |> Enum.reduce(initial_state, &apply_event/2)
      end)

  ## Telemetry emission (preferred entry point)

  Rather than calling `record/1` directly, emit `:telemetry` events
  following the `[:platform, domain, action]` convention. The
  `Audit.TelemetryHandler` bridges telemetry to this module automatically.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Audit.Event
  alias Platform.Repo

  @pubsub Platform.PubSub

  # -- Write --

  @doc """
  Persist an audit event and broadcast to PubSub subscribers.
  Returns `{:ok, event}` or `{:error, changeset}`.

  A row whose actor deleted their account is stored without its IP address and
  session id: a browser that is still signed in elsewhere keeps being refused
  after `clear_personal_details/2` ran, and each refusal writes a row.
  """
  def record(attrs) when is_map(attrs) do
    %Event{}
    |> Event.changeset(attrs)
    |> drop_address_of_deleted_actor()
    |> Repo.insert()
    |> tap(fn
      {:ok, event} -> broadcast(event)
      _ -> :ok
    end)
  end

  defp drop_address_of_deleted_actor(%Ecto.Changeset{valid?: true} = changeset) do
    get = &Ecto.Changeset.get_field(changeset, &1)
    actor_id = get.(:actor_id)

    if get.(:actor_type) == "user" and is_binary(actor_id) and
         (is_binary(get.(:ip_address)) or is_binary(get.(:session_id))) and
         Repo.exists?(from(u in User, where: u.id == ^actor_id and not is_nil(u.deleted_at))) do
      Ecto.Changeset.change(changeset, ip_address: nil, session_id: nil)
    else
      changeset
    end
  end

  defp drop_address_of_deleted_actor(changeset), do: changeset

  # -- The one exception to append-only --

  @removed "[removed]"
  @cleared_event "platform.audit.personal_details_removed"
  @clear_timeout_ms 60_000
  @clear_batch 500
  @address_keys ~w(ip ip_address remote_ip)
  @name_key ~r/name|(^|_)(by|owner|user|person|actor|author|invitee)$/

  @typedoc "What `clear_personal_details/2` changed, or would change."
  @type cleared :: %{
          address_rows: non_neg_integer(),
          detail_rows: non_neg_integer(),
          support_rows_kept: non_neg_integer()
        }

  @doc """
  Remove one person's email address, name, IP address and session id from the
  rows that hold them. The ONLY code that may update `audit_events`; called when
  a person deletes their account (`Platform.Accounts.delete_own_account/2`).

  Rows are never deleted: id, time, event type, action and `actor_id` stay.

    * Rows the person acted in (`actor_id`): IP address and session id become
      NULL, and their email, name and any IP address in `metadata` become
      `"[removed]"`.
    * Every other row whose `metadata` or `resource_id` holds their email (a
      refused sign-in, an invitation): the email, and their name in the same
      row, become `"[removed]"`. Its IP address and session id go only when the
      row has no actor, because with an actor they belong to someone else.

  An address is compared whole and without regard to case, never as a part of a
  longer one. Inside a longer text it counts only when it stands on its own;
  the text of a sign-in error is then removed whole, since it can carry the
  name and photo address too. A name counts only as a whole value under a key
  that holds a person's name.

  Addresses the person had before are read from their own sign-in rows. One
  that belongs to somebody else today is removed from the person's own rows
  only. A live account's own sign-in rows are never touched.

  `support.*` rows keep their `metadata`: `Platform.SupportAccess` chains them
  with a digest, and a changed row would read as tampering. Those naming the
  person are counted in `:support_rows_kept`.

  Runs in one transaction (the caller's, when there is one), raises on failure,
  and records one `#{@cleared_event}` row with the counts and the opaque id.

  Options: `:emails` and `:names`, what is known about the person; `:dry_run`,
  when true only counts.
  """
  @spec clear_personal_details(Ecto.UUID.t(), keyword()) :: {:ok, cleared()}
  def clear_personal_details(user_id, opts \\ []) when is_binary(user_id) do
    user_id = Ecto.UUID.cast!(user_id)
    dry_run? = Keyword.get(opts, :dry_run, false)

    Repo.transaction(
      fn ->
        person = person(user_id, opts)
        address_rows = clear_addresses(user_id, dry_run?)

        counts =
          person
          |> naming_rows()
          |> Repo.stream(max_rows: @clear_batch, timeout: @clear_timeout_ms)
          |> Stream.chunk_every(@clear_batch)
          |> Enum.reduce(
            %{address_rows: address_rows, detail_rows: 0, support_rows_kept: 0},
            &clear_batch(&1, &2, person, dry_run?)
          )

        unless dry_run?, do: record_cleared!(user_id, counts)
        counts
      end,
      timeout: @clear_timeout_ms
    )
  end

  defp person(user_id, opts) do
    given = opts |> Keyword.get(:emails, []) |> normalize()

    earlier =
      from(e in Event,
        where: e.actor_id == ^user_id and like(e.event_type, "platform.auth.%"),
        where: not is_nil(fragment("?->>'email'", e.metadata)),
        distinct: true,
        select: fragment("?->>'email'", e.metadata)
      )
      |> Repo.all(timeout: @clear_timeout_ms)
      |> normalize()
      |> Enum.reject(&(&1 == @removed))

    taken =
      from(u in User,
        where:
          u.id != ^user_id and is_nil(u.deleted_at) and
            fragment("lower(?)", u.email) in ^earlier,
        select: u.email
      )
      |> Repo.all()
      |> normalize()

    %{
      id: user_id,
      own_emails: Enum.uniq(given ++ earlier),
      emails: Enum.uniq(given ++ (earlier -- taken)),
      names: opts |> Keyword.get(:names, []) |> normalize()
    }
  end

  defp normalize(values) do
    for value <- values, is_binary(value), value = fold(value), value != "", uniq: true, do: value
  end

  defp fold(value), do: value |> String.trim() |> String.downcase()

  defp clear_addresses(user_id, dry_run?) do
    rows =
      from(e in Event,
        where: e.actor_id == ^user_id,
        where: not is_nil(e.ip_address) or not is_nil(e.session_id)
      )

    if dry_run? do
      Repo.aggregate(rows, :count, timeout: @clear_timeout_ms)
    else
      {count, _} =
        Repo.update_all(rows, [set: [ip_address: nil, session_id: nil]],
          timeout: @clear_timeout_ms
        )

      count
    end
  end

  # The rows that CAN hold one of the values: a wide net, `redact/2` decides
  # exactly. `metadata` has no index, so this reads the table once; the first
  # condition is the cheap one that drops almost every row. The "C" collation
  # makes `lower/1` twice as fast and leaves non-ASCII letters as they are.
  defp naming_rows(%{id: id} = person) do
    live = from(u in User, where: is_nil(u.deleted_at), select: u.id)
    any = like_patterns(person.own_emails ++ person.names)
    emails = like_patterns(person.emails)

    from(e in Event,
      where:
        (fragment(~S|lower(?::text COLLATE "C") LIKE ANY(?)|, e.metadata, ^any) and
           (e.actor_id == ^id or e.resource_id == ^id or
              fragment(~S|lower(?::text COLLATE "C") LIKE ANY(?)|, e.metadata, ^emails) or
              fragment("?::text LIKE ?", e.metadata, ^"%#{id}%"))) or
          fragment("lower(?)", e.resource_id) in ^person.emails or
          (e.actor_id == ^id and fragment("jsonb_exists_any(?, ?)", e.metadata, ^@address_keys)),
      where:
        is_nil(e.actor_id) or e.actor_id == ^id or
          not like(e.event_type, "platform.auth.%") or e.actor_id not in subquery(live),
      select: map(e, [:id, :event_type, :actor_id, :resource_id, :metadata])
    )
  end

  # A value as it stands inside `metadata::text`: JSON-escaped, with anything
  # for a letter outside ASCII, whose case the query leaves alone.
  defp like_patterns(values) do
    for value <- values do
      json = value |> Jason.encode!() |> String.slice(1..-2//1)
      escaped = String.replace(json, ["\\", "%", "_"], &("\\" <> &1))
      "%" <> String.replace(escaped, ~r/[^\x00-\x7F]+/u, "%") <> "%"
    end
  end

  defp clear_batch(rows, counts, person, dry_run?) do
    changed = for row <- rows, new = redact(row, person), new != row, do: new
    {support, changed} = Enum.split_with(changed, &String.starts_with?(&1.event_type, "support."))

    unless dry_run? or changed == [], do: write_redacted!(changed)

    %{
      counts
      | detail_rows: counts.detail_rows + length(changed),
        support_rows_kept: counts.support_rows_kept + length(support)
    }
  end

  defp write_redacted!(rows) do
    Repo.query!(
      """
      UPDATE audit_events AS e
      SET metadata = v.metadata,
          resource_id = v.resource_id,
          ip_address = CASE WHEN e.actor_id IS NULL THEN NULL ELSE e.ip_address END,
          session_id = CASE WHEN e.actor_id IS NULL THEN NULL ELSE e.session_id END
      FROM unnest($1::bigint[], $2::jsonb[], $3::text[]) AS v(id, metadata, resource_id)
      WHERE e.id = v.id
      """,
      [Enum.map(rows, & &1.id), Enum.map(rows, & &1.metadata), Enum.map(rows, & &1.resource_id)],
      timeout: @clear_timeout_ms
    )
  end

  defp redact(row, person) do
    own? = row.actor_id == person.id
    emails = if own?, do: person.own_emails, else: person.emails
    whole_text? = String.starts_with?(row.event_type, "platform.auth.")

    without_email =
      row
      |> Map.update!(:metadata, &redact_emails(&1, emails, whole_text?))
      |> Map.update!(:resource_id, &redact_emails(&1, emails, false))

    names_person? =
      own? or without_email != row or row.resource_id == person.id or
        mentions?(row.metadata, person.id)

    if names_person? do
      Map.update!(
        without_email,
        :metadata,
        &redact_keys(&1, person.names, own? or is_nil(row.actor_id))
      )
    else
      row
    end
  end

  defp redact_emails(%{} = map, emails, whole_text?) do
    Map.new(map, fn {key, value} ->
      {redact_emails(key, emails, false), redact_emails(value, emails, whole_text?)}
    end)
  end

  defp redact_emails(list, emails, whole_text?) when is_list(list),
    do: Enum.map(list, &redact_emails(&1, emails, whole_text?))

  defp redact_emails(text, emails, whole_text?) when is_binary(text) do
    if fold(text) in emails do
      @removed
    else
      redacted =
        Regex.replace(~r/[^\s"\\<>()\[\]{},;:]+/u, text, fn word ->
          bare = String.trim(String.trim(word, "'"), ".")

          if String.downcase(bare) in emails,
            do: String.replace(word, bare, @removed),
            else: word
        end)

      if whole_text? and redacted != text, do: @removed, else: redacted
    end
  end

  defp redact_emails(value, _emails, _whole_text?), do: value

  defp redact_keys(%{} = map, names, addresses?) do
    Map.new(map, fn
      {key, value} when is_binary(value) ->
        personal? =
          (addresses? and key in @address_keys) or
            (key =~ @name_key and fold(value) in names)

        {key, if(personal?, do: @removed, else: value)}

      {key, value} ->
        {key, redact_keys(value, names, addresses?)}
    end)
  end

  defp redact_keys(list, names, addresses?) when is_list(list),
    do: Enum.map(list, &redact_keys(&1, names, addresses?))

  defp redact_keys(value, _names, _addresses?), do: value

  defp mentions?(%{} = map, id), do: map |> Map.values() |> mentions?(id)
  defp mentions?(list, id) when is_list(list), do: Enum.any?(list, &mentions?(&1, id))
  defp mentions?(value, id), do: value == id

  defp record_cleared!(user_id, counts) do
    {:ok, _event} =
      record(%{
        event_type: @cleared_event,
        actor_type: "system",
        resource_type: "user",
        resource_id: user_id,
        action: "personal details removed",
        metadata: Map.new(counts, fn {key, count} -> {Atom.to_string(key), count} end)
      })

    :ok
  end

  # -- Read (streaming) --

  @doc """
  Returns a lazy stream of events matching `filters`.

  Must be called inside `Repo.transaction/1` — `Repo.stream` requires
  an open transaction for the cursor.

  ## Filters

  - `:actor_id`       — UUID
  - `:event_type`     — exact match or prefix with `*` (e.g. `"platform.auth.*"`)
  - `:resource_type`  — exact match
  - `:resource_id`    — exact match
  - `:session_id`     — exact match
  - `:since`          — `DateTime`, inclusive lower bound
  - `:until`          — `DateTime`, inclusive upper bound
  """
  def stream(filters \\ []) do
    filters
    |> build_query()
    |> Repo.stream()
  end

  # -- Read (paginated) --

  @doc """
  Returns a list of events with keyset pagination.

  ## Options

  All filters from `stream/1` plus:

  - `:limit`  — max results (default 50)
  - `:cursor` — `id` of the last seen event (exclusive lower bound)
  """
  def list(filters \\ []) do
    {limit, filters} = Keyword.pop(filters, :limit, 50)
    {cursor, filters} = Keyword.pop(filters, :cursor)

    filters
    |> build_query()
    |> maybe_cursor(cursor)
    |> limit(^limit)
    |> Repo.all()
  end

  # -- Query builder --

  defp build_query(filters) do
    Enum.reduce(filters, from(e in Event, order_by: [asc: e.id]), fn
      {:actor_id, id}, q ->
        where(q, [e], e.actor_id == ^id)

      {:event_type, type}, q ->
        apply_event_type_filter(q, type)

      {:resource_type, type}, q ->
        where(q, [e], e.resource_type == ^type)

      {:resource_id, id}, q ->
        where(q, [e], e.resource_id == ^id)

      {:session_id, sid}, q ->
        where(q, [e], e.session_id == ^sid)

      {:since, %DateTime{} = dt}, q ->
        where(q, [e], e.inserted_at >= ^dt)

      {:until, %DateTime{} = dt}, q ->
        where(q, [e], e.inserted_at <= ^dt)

      _other, q ->
        q
    end)
  end

  defp apply_event_type_filter(query, type) do
    if String.ends_with?(type, ".*") do
      prefix = String.trim_trailing(type, "*")
      where(query, [e], like(e.event_type, ^"#{prefix}%"))
    else
      where(query, [e], e.event_type == ^type)
    end
  end

  defp maybe_cursor(query, nil), do: query
  defp maybe_cursor(query, cursor), do: where(query, [e], e.id > ^cursor)

  @doc """
  Broadcast an event that was inserted inside a caller's transaction (an
  `Ecto.Multi` step), AFTER that transaction committed: a row that rolled
  back is never announced. `record/1` does both at once for callers with
  no transaction of their own.
  """
  @spec broadcast_committed(Event.t()) :: :ok
  def broadcast_committed(%Event{} = event), do: broadcast(event)

  # -- PubSub --

  @doc "Subscribe to audit events on the given topic."
  def subscribe(topic \\ "audit:all") do
    Phoenix.PubSub.subscribe(@pubsub, topic)
  end

  defp broadcast(%Event{} = event) do
    # PubSub is a runtime process — not started during `mix ecto.migrate` or
    # any other pre-supervisor context. Skip the broadcast if the registry
    # isn't up; the audit row is still persisted, subscribers just don't get
    # the live message. See prod outage 2026-07-14 (task 019f5e7d stage 3).
    if Process.whereis(@pubsub) do
      Phoenix.PubSub.broadcast(@pubsub, "audit:all", {:audit_event, event})
      Phoenix.PubSub.broadcast(@pubsub, "audit:#{event.event_type}", {:audit_event, event})

      if event.resource_type && event.resource_id do
        topic = "audit:#{event.resource_type}:#{event.resource_id}"
        Phoenix.PubSub.broadcast(@pubsub, topic, {:audit_event, event})
      end
    end

    :ok
  end
end
