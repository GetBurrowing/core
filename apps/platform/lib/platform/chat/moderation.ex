defmodule Platform.Chat.Moderation do
  @moduledoc """
  Report and block for chat (task 01a1934d stage 3, App Store guideline 1.2).

  ## Block

  Per person, no admin involved. A block hides the blocked person's messages
  from the blocker on this install, in every space, and stops their DMs and
  pushes reaching the blocker. The blocked person is not told and still sees
  their own messages; everyone else still sees them. It is undone from
  Settings > Blocked people.

  Only a USER can be blocked. Agents are org-owned, so an agent is MUTED
  instead (`mute_agent/2`): its messages are hidden and its pushes stop for
  that one person, exactly like a block, under a different word. Which kind a
  message's author is comes from the author's PARTICIPANT row
  (`participant_type`), never from a user row: an agent may act with a
  person's credentials, but its messages are still agent messages
  (`block_author/2`).

  ## What a reader does not see

  `exclude_hidden/2` is the one query filter, used by
  `Platform.Chat.messages_query/2` under `:hide_blocked_for`, so
  `Chat.list_messages/2` and `Chat.count_messages/2` share it. It drops
  messages by a blocked user, by a muted agent, and the messages the reader
  has reported. `hidden_for/1` and `hidden?/2` are the same rule for a
  message already in hand (the live stream).

  ## Report

  `report_message/3` records a `ContentReport` and gives every install admin
  (`Platform.Accounts.install_admins/0`) a `content_report` Inbox row, which
  is also a push (`Platform.Inbox.push_kinds/0`). The row links to
  `/admin/reports`, where `resolve_report/3` deletes the message, removes the
  person from the space or from the install, or dismisses the report. The
  reported message is hidden for the reporter from then on.
  """

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Message
  alias Platform.Chat.Moderation.ContentReport
  alias Platform.Chat.Moderation.UserBlock
  alias Platform.Chat.Participant
  alias Platform.Inbox
  alias Platform.Repo

  @report_kind "content_report"

  @typedoc "What one reader does not see: blocked users, muted agents, reported messages."
  @type hidden :: %{users: MapSet.t(), agents: MapSet.t(), messages: MapSet.t()}

  # ── Block and mute ──────────────────────────────────────────────────────

  @doc """
  Block the user `blocked_user_id` for `blocker_user_id`. Idempotent: a second
  block returns the existing row.

  Refused with `{:error, :self}` for a self-block, `{:error, :agent}` when the
  id names an agent (mute it instead), and `{:error, :not_found}` for any id
  that names no user.
  """
  @spec block(binary(), binary()) ::
          {:ok, UserBlock.t()} | {:error, :self | :agent | :not_found | Ecto.Changeset.t()}
  def block(blocker_user_id, blocked_user_id) do
    cond do
      not (Platform.UUID.valid?(blocker_user_id) and Platform.UUID.valid?(blocked_user_id)) ->
        {:error, :not_found}

      blocker_user_id == blocked_user_id ->
        {:error, :self}

      not user_exists?(blocked_user_id) ->
        if agent_exists?(blocked_user_id), do: {:error, :agent}, else: {:error, :not_found}

      true ->
        insert_once(
          %{blocker_user_id: blocker_user_id, blocked_user_id: blocked_user_id},
          from(b in UserBlock,
            where: b.blocker_user_id == ^blocker_user_id and b.blocked_user_id == ^blocked_user_id
          )
        )
    end
  end

  @doc "Undo `block/2`. Always `:ok`, whether or not a block existed."
  @spec unblock(binary(), binary()) :: :ok
  def unblock(blocker_user_id, blocked_user_id) do
    if Platform.UUID.valid?(blocker_user_id) and Platform.UUID.valid?(blocked_user_id) do
      Repo.delete_all(
        from(b in UserBlock,
          where: b.blocker_user_id == ^blocker_user_id and b.blocked_user_id == ^blocked_user_id
        )
      )
    end

    :ok
  end

  @doc """
  Mute the agent `agent_id` for `user_id`: the agent's messages are hidden and
  its pushes stop for that person only. Idempotent. `{:error, :not_found}` when
  the id names no agent.
  """
  @spec mute_agent(binary(), binary()) :: {:ok, UserBlock.t()} | {:error, :not_found | term()}
  def mute_agent(user_id, agent_id) do
    if Platform.UUID.valid?(user_id) and Platform.UUID.valid?(agent_id) and
         agent_exists?(agent_id) do
      insert_once(
        %{blocker_user_id: user_id, blocked_agent_id: agent_id},
        from(b in UserBlock,
          where: b.blocker_user_id == ^user_id and b.blocked_agent_id == ^agent_id
        )
      )
    else
      {:error, :not_found}
    end
  end

  @doc "Undo `mute_agent/2`. Always `:ok`."
  @spec unmute_agent(binary(), binary()) :: :ok
  def unmute_agent(user_id, agent_id) do
    if Platform.UUID.valid?(user_id) and Platform.UUID.valid?(agent_id) do
      Repo.delete_all(
        from(b in UserBlock,
          where: b.blocker_user_id == ^user_id and b.blocked_agent_id == ^agent_id
        )
      )
    end

    :ok
  end

  @doc """
  Block (a user) or mute (an agent) whoever wrote `message`, decided by the
  author's participant row. `{:error, :agent}` for an agent's message: the
  message actions offer no Block there, so a forged event gets nothing.
  `{:error, :not_found}` when the author can't be resolved.
  """
  @spec block_author(binary(), Message.t()) :: {:ok, UserBlock.t()} | {:error, term()}
  def block_author(blocker_user_id, %Message{} = message) do
    case author(message) do
      {:user, user_id} -> block(blocker_user_id, user_id)
      {:agent, _agent_id} -> {:error, :agent}
      nil -> {:error, :not_found}
    end
  end

  @doc "The ids of the users `user_id` has blocked."
  @spec blocked_user_ids(binary() | nil) :: [binary()]
  def blocked_user_ids(user_id) do
    if Platform.UUID.valid?(user_id) do
      Repo.all(blocked_users_query(user_id))
    else
      []
    end
  end

  @doc "The ids of the agents `user_id` has muted."
  @spec muted_agent_ids(binary() | nil) :: [binary()]
  def muted_agent_ids(user_id) do
    if Platform.UUID.valid?(user_id) do
      Repo.all(muted_agents_query(user_id))
    else
      []
    end
  end

  @doc """
  The people and agents `user_id` has blocked or muted, newest first, for
  Settings > Blocked people: `%{kind: :user | :agent, id, name}`.
  """
  @spec list_blocks(binary() | nil) :: [%{kind: :user | :agent, id: binary(), name: String.t()}]
  def list_blocks(user_id) do
    if Platform.UUID.valid?(user_id) do
      users =
        Repo.all(
          from(b in UserBlock,
            join: u in User,
            on: u.id == b.blocked_user_id,
            where: b.blocker_user_id == ^user_id,
            select: %{kind: :user, id: u.id, name: u.name, at: b.inserted_at}
          )
        )

      agents =
        Repo.all(
          from(b in UserBlock,
            join: a in Agent,
            on: a.id == b.blocked_agent_id,
            where: b.blocker_user_id == ^user_id,
            select: %{kind: :agent, id: a.id, name: coalesce(a.name, a.slug), at: b.inserted_at}
          )
        )

      (users ++ agents)
      |> Enum.sort_by(& &1.at, {:desc, DateTime})
      |> Enum.map(&%{kind: &1.kind, id: &1.id, name: &1.name || "Someone"})
    else
      []
    end
  end

  # ── What a reader does not see ──────────────────────────────────────────

  @doc """
  Narrow a `Platform.Chat.Message` query (binding `m`) to what `user_id` may
  see: no message by a user they blocked, by an agent they muted, or that they
  reported. A nil or malformed id leaves the query unchanged.
  """
  @spec exclude_hidden(Ecto.Queryable.t(), binary() | nil) :: Ecto.Query.t()
  def exclude_hidden(query, user_id) do
    if Platform.UUID.valid?(user_id) do
      blocked = blocked_users_query(user_id)
      muted = muted_agents_query(user_id)
      reported = reported_messages_query(user_id)

      from(m in query,
        where: is_nil(m.author_user_id) or m.author_user_id not in subquery(blocked),
        where: is_nil(m.author_agent_id) or m.author_agent_id not in subquery(muted),
        where: m.id not in subquery(reported)
      )
    else
      from(m in query)
    end
  end

  @doc "What `user_id` does not see, for filtering messages already in hand."
  @spec hidden_for(binary() | nil) :: hidden()
  def hidden_for(user_id) do
    if Platform.UUID.valid?(user_id) do
      %{
        users: MapSet.new(blocked_user_ids(user_id)),
        agents: MapSet.new(muted_agent_ids(user_id)),
        messages: MapSet.new(Repo.all(reported_messages_query(user_id)))
      }
    else
      empty_hidden()
    end
  end

  @doc "Nothing hidden."
  @spec empty_hidden() :: hidden()
  def empty_hidden, do: %{users: MapSet.new(), agents: MapSet.new(), messages: MapSet.new()}

  @doc """
  Whether `message` is hidden under `hidden` (from `hidden_for/1`). The same
  rule as `exclude_hidden/2`, for a message that arrived live.
  """
  @spec hidden?(hidden() | nil, map()) :: boolean()
  def hidden?(nil, _message), do: false

  def hidden?(%{users: users, agents: agents, messages: messages}, message) do
    id = Map.get(message, :id)
    user_id = Map.get(message, :author_user_id)
    agent_id = Map.get(message, :author_agent_id)

    (is_binary(id) and MapSet.member?(messages, id)) or
      (is_binary(user_id) and MapSet.member?(users, user_id)) or
      (is_binary(agent_id) and MapSet.member?(agents, agent_id))
  end

  @doc """
  The user ids that hide messages by `author` (a `%Participant{}`): everyone
  who blocked that user, or muted that agent. Used by the push fan-out and the
  mention Inbox, so a blocked author's message never notifies the blocker.
  """
  @spec user_ids_hiding(Participant.t() | nil) :: MapSet.t()
  def user_ids_hiding(%Participant{participant_type: "user", participant_id: user_id})
      when is_binary(user_id) do
    MapSet.new(
      Repo.all(
        from(b in UserBlock, where: b.blocked_user_id == ^user_id, select: b.blocker_user_id)
      )
    )
  end

  def user_ids_hiding(%Participant{participant_type: "agent", participant_id: agent_id})
      when is_binary(agent_id) do
    MapSet.new(
      Repo.all(
        from(b in UserBlock, where: b.blocked_agent_id == ^agent_id, select: b.blocker_user_id)
      )
    )
  end

  def user_ids_hiding(_author), do: MapSet.new()

  # ── Report ──────────────────────────────────────────────────────────────

  @doc """
  Report `message` (a `%Message{}` or its id) as `reporter`. `attrs` carries
  `reason` (`ContentReport.reasons/0`) and an optional `note`.

  Writes the report, gives every install admin a `content_report` Inbox row
  (and push), and hides the message for the reporter. Returns
  `{:ok, %{report: report, admins_notified: n}}`.

  Refused: `{:error, :not_found}` for a missing, deleted or unreadable
  message; `{:error, :own_message}` for the reporter's own message;
  `{:error, changeset}` for a bad reason.
  """
  @spec report_message(User.t(), Message.t() | binary(), map()) ::
          {:ok, %{report: ContentReport.t(), admins_notified: non_neg_integer()}}
          | {:error, term()}
  def report_message(%User{} = reporter, message_or_id, attrs) do
    with %Message{deleted_at: nil} = message <- resolve_message(message_or_id),
         true <- may_read?(reporter, message.space_id) || :not_found,
         {_kind, _id} = author <- author(message) || :not_found,
         :ok <- if(author == {:user, reporter.id}, do: :own_message, else: :ok),
         {:ok, report} <- insert_report(reporter, message, author, attrs) do
      notified = notify_admins(report, message)
      {:ok, %{report: report, admins_notified: notified}}
    else
      {:error, _} = error -> error
      reason when reason in [:not_found, :own_message] -> {:error, reason}
      _ -> {:error, :not_found}
    end
  end

  @doc "The Inbox kind a report gives each admin."
  @spec report_kind() :: String.t()
  def report_kind, do: @report_kind

  @doc """
  Reports for `/admin/reports`, newest first. `status` `"open"` (default) or
  `"resolved"`. Each row carries the names and the message link:
  `%{report, reporter_name, reported_name, message_url}`.
  """
  @spec list_reports(String.t()) :: [map()]
  def list_reports(status \\ "open") when status in ["open", "resolved"] do
    reports =
      Repo.all(
        from(r in ContentReport,
          where: r.status == ^status,
          order_by: [desc: r.inserted_at, desc: r.id],
          limit: 200
        )
      )

    user_ids =
      reports
      |> Enum.flat_map(&[&1.reporter_user_id, &1.reported_user_id])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    agent_ids = reports |> Enum.map(& &1.reported_agent_id) |> Enum.reject(&is_nil/1)

    user_names =
      Map.new(Repo.all(from(u in User, where: u.id in ^user_ids, select: {u.id, u.name})))

    agent_names =
      Map.new(
        Repo.all(
          from(a in Agent, where: a.id in ^agent_ids, select: {a.id, coalesce(a.name, a.slug)})
        )
      )

    Enum.map(reports, fn r ->
      %{
        report: r,
        reporter_name: Map.get(user_names, r.reporter_user_id) || "Someone",
        reported_name:
          Map.get(user_names, r.reported_user_id) || Map.get(agent_names, r.reported_agent_id) ||
            "Someone",
        reported_kind: if(r.reported_agent_id, do: :agent, else: :user),
        message_url: message_url(r.space_id, r.message_id)
      }
    end)
  end

  @doc """
  Resolve an open report as the install admin `actor` with `action`:

    * `"delete_message"` deletes the reported message;
    * `"remove_from_space"` removes the reported person (or agent) from the
      message's space;
    * `"remove_from_install"` archives the reported person
      (`Accounts.archive_user/2`), which signs them out of the install;
    * `"dismiss"` closes the report with no action.

  Every admin's Inbox row for the report is dismissed. Refused with
  `{:error, :unauthorized}` when `actor` is not an install admin,
  `{:error, :not_found}`, `{:error, :already_resolved}`, `{:error, :self}`
  (an admin removing themselves), `{:error, :not_a_person}` (removing an
  agent from the install) or `{:error, :unknown_action}`.
  """
  @spec resolve_report(User.t(), binary(), String.t()) ::
          {:ok, ContentReport.t()} | {:error, term()}
  def resolve_report(%User{} = actor, report_id, action) do
    with true <- admin?(actor) || :unauthorized,
         %ContentReport{} = report <- get_report(report_id) || :not_found,
         "open" <- report.status || :already_resolved,
         {:ok, resolution} <- apply_action(actor, report, action),
         {:ok, resolved} <-
           report
           |> ContentReport.resolve_changeset(%{
             status: "resolved",
             resolution: resolution,
             resolved_by_user_id: actor.id,
             resolved_at: DateTime.utc_now()
           })
           |> Repo.update() do
      dismiss_report_rows(resolved.id)
      {:ok, resolved}
    else
      "resolved" -> {:error, :already_resolved}
      {:error, _} = error -> error
      reason when is_atom(reason) -> {:error, reason}
    end
  end

  @doc "A report by id, or nil."
  @spec get_report(binary() | nil) :: ContentReport.t() | nil
  def get_report(id) do
    if Platform.UUID.valid?(id), do: Repo.get(ContentReport, id)
  end

  # ── Private ─────────────────────────────────────────────────────────────

  defp blocked_users_query(user_id) do
    from(b in UserBlock,
      where: b.blocker_user_id == ^user_id and not is_nil(b.blocked_user_id),
      select: b.blocked_user_id
    )
  end

  defp muted_agents_query(user_id) do
    from(b in UserBlock,
      where: b.blocker_user_id == ^user_id and not is_nil(b.blocked_agent_id),
      select: b.blocked_agent_id
    )
  end

  defp reported_messages_query(user_id) do
    from(r in ContentReport,
      where: r.reporter_user_id == ^user_id and not is_nil(r.message_id),
      select: r.message_id
    )
  end

  defp insert_once(attrs, existing_query) do
    case Repo.one(existing_query) do
      %UserBlock{} = existing ->
        {:ok, existing}

      nil ->
        case %UserBlock{} |> UserBlock.changeset(attrs) |> Repo.insert() do
          {:ok, block} ->
            {:ok, block}

          # A concurrent block of the same pair won the unique index.
          {:error, %Ecto.Changeset{} = changeset} ->
            case Repo.one(existing_query) do
              %UserBlock{} = existing -> {:ok, existing}
              nil -> {:error, changeset}
            end
        end
    end
  end

  defp user_exists?(id), do: Repo.exists?(from(u in User, where: u.id == ^id))
  defp agent_exists?(id), do: Repo.exists?(from(a in Agent, where: a.id == ^id))

  # The author of `message` as `{:user, id}` / `{:agent, id}`, from its
  # participant row (the kind is the participant's, never a user row's), with
  # the message's snapshot columns as the fallback once the row is gone.
  defp author(%Message{participant_id: participant_id} = message) do
    participant =
      if Platform.UUID.valid?(participant_id), do: Repo.get(Participant, participant_id)

    case participant do
      %Participant{participant_type: "user", participant_id: id} when is_binary(id) ->
        {:user, id}

      %Participant{participant_type: "agent", participant_id: id} when is_binary(id) ->
        {:agent, id}

      _ ->
        cond do
          is_binary(message.author_agent_id) -> {:agent, message.author_agent_id}
          is_binary(message.author_user_id) -> {:user, message.author_user_id}
          true -> nil
        end
    end
  end

  defp resolve_message(%Message{id: id}), do: Chat.get_message(id)
  defp resolve_message(id) when is_binary(id), do: Chat.get_message(id)
  defp resolve_message(_), do: nil

  defp may_read?(%User{} = user, space_id) do
    Platform.Access.check(Platform.Access.Scope.for_user(user), "chat.read", {:space, space_id}) ==
      :ok
  end

  defp insert_report(reporter, message, author, attrs) do
    {reported_user_id, reported_agent_id} =
      case author do
        {:user, id} -> {id, nil}
        {:agent, id} -> {nil, id}
      end

    %ContentReport{}
    |> ContentReport.create_changeset(%{
      reporter_user_id: reporter.id,
      reported_user_id: reported_user_id,
      reported_agent_id: reported_agent_id,
      message_id: message.id,
      space_id: message.space_id,
      reason: attr(attrs, :reason),
      note: blank_to_nil(attr(attrs, :note)),
      message_excerpt: String.slice(Chat.human_content(message) || "", 0, 2000)
    })
    |> Repo.insert()
  end

  defp attr(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  # One Inbox row per install admin. The reporter is never notified of their
  # own report even when they are an admin: the confirmation they see is the
  # sheet that told them the admins were told.
  defp notify_admins(%ContentReport{} = report, %Message{} = message) do
    title = "Message reported: " <> reason_label(report.reason)
    author_name = message.author_display_name || "Someone"
    body = String.slice("From #{author_name}: " <> (report.message_excerpt || ""), 0, 200)

    Accounts.install_admins()
    |> Enum.reject(&(&1.id == report.reporter_user_id))
    |> Enum.count(fn %{id: admin_id} ->
      match?(
        {:ok, _},
        Inbox.emit(%{
          user_id: admin_id,
          kind: @report_kind,
          source_type: @report_kind,
          source_id: report.id,
          title: title,
          body: body,
          url: "/admin/reports"
        })
      )
    end)
  end

  @doc "The words for a report reason."
  @spec reason_label(String.t()) :: String.t()
  def reason_label("spam"), do: "Spam"
  def reason_label("harassment"), do: "Harassment or bullying"
  def reason_label("objectionable"), do: "Offensive or objectionable"
  def reason_label(_), do: "Something else"

  defp admin?(%User{id: id}), do: Enum.any?(Accounts.install_admins(), &(&1.id == id))

  defp apply_action(_actor, _report, "dismiss"), do: {:ok, "dismissed"}

  defp apply_action(_actor, %ContentReport{} = report, "delete_message") do
    case Chat.get_message(report.message_id) do
      %Message{deleted_at: nil} = message ->
        case Chat.delete_message(message) do
          {:ok, _} -> {:ok, "message_deleted"}
          {:error, _} = error -> error
        end

      # Already gone: the outcome the admin asked for holds.
      _ ->
        {:ok, "message_deleted"}
    end
  end

  defp apply_action(_actor, %ContentReport{} = report, "remove_from_space") do
    {type, id} =
      if report.reported_agent_id,
        do: {"agent", report.reported_agent_id},
        else: {"user", report.reported_user_id}

    participant =
      if is_binary(report.space_id) and is_binary(id) do
        Repo.one(
          from(p in Participant,
            where:
              p.space_id == ^report.space_id and p.participant_type == ^type and
                p.participant_id == ^id
          )
        )
      end

    case participant do
      %Participant{} = p ->
        case Chat.remove_participant(p) do
          {:ok, _} -> {:ok, "removed_from_space"}
          {:error, _} = error -> error
        end

      nil ->
        {:ok, "removed_from_space"}
    end
  end

  defp apply_action(%User{} = actor, %ContentReport{} = report, "remove_from_install") do
    cond do
      is_nil(report.reported_user_id) ->
        {:error, :not_a_person}

      report.reported_user_id == actor.id ->
        {:error, :self}

      true ->
        case Accounts.get_user(report.reported_user_id) do
          %User{archived_at: nil} = user ->
            case Accounts.archive_user(user,
                   actor: actor,
                   reason: "removed after a content report"
                 ) do
              {:ok, _} -> {:ok, "removed_from_install"}
              {:error, _} = error -> error
            end

          %User{} ->
            {:ok, "removed_from_install"}

          nil ->
            {:error, :not_found}
        end
    end
  end

  defp apply_action(_actor, _report, _action), do: {:error, :unknown_action}

  defp dismiss_report_rows(report_id) do
    now = DateTime.utc_now()

    Repo.update_all(
      from(i in Inbox.Item,
        where:
          i.source_type == @report_kind and i.source_id == ^report_id and is_nil(i.dismissed_at)
      ),
      set: [dismissed_at: now]
    )

    :ok
  end

  defp message_url(space_id, message_id)
       when is_binary(space_id) and is_binary(message_id) do
    case Chat.get_space(space_id) do
      nil -> nil
      space -> "/chat/#{Chat.space_path_segment(space)}?message=#{message_id}"
    end
  end

  defp message_url(_space_id, _message_id), do: nil
end
