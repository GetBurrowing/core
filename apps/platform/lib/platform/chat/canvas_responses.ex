defmodule Platform.Chat.CanvasResponses do
  @moduledoc """
  Votes and written feedback on a canvas proposal (task 01a2b8c9).

  A `vote` canvas node (`Platform.Chat.Canvas.Kinds.Vote`) declares a
  `proposal_key` and its `choices`. Readers' answers are stored HERE, in
  `canvas_responses`, never in the canvas document: reader input does not
  bump the revision, so it cannot race an agent's patch, and it carries who
  gave it and when.

  ## Authority comes from the canvas, never from the client

  A write names a canvas id and a NODE id. The proposal key, the allowed
  choices and whether feedback is open are all read from that node in the
  stored document, so a forged event cannot vote on a key the canvas does not
  declare or pick a choice its author did not offer. The same rule the
  built-in action values in `PlatformWeb.ChatLive.CanvasHooks` follow.

  ## Who may respond

  A USER principal who holds read access on the canvas
  (`Platform.Chat.CanvasAccess.fetch_for_viewer/3`: a space member, a task
  reader, an org reader) and who is not an external user
  (`Platform.Tenancy.external_user?/1`). A soft-deleted canvas takes no
  responses. Agents read responses over MCP (`canvas_responses_list`); they do
  not cast them.

  ## Live updates

  Every successful write broadcasts `{:canvas_responses_changed, canvas_id,
  proposal_key}` on the canvas topic (`Platform.Chat.PubSub.broadcast_canvas/2`)
  so every open viewer's tallies refresh.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat.Canvas
  alias Platform.Chat.Canvas.Server, as: CanvasServer
  alias Platform.Chat.CanvasAccess
  alias Platform.Chat.CanvasDocument
  alias Platform.Chat.CanvasResponse
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Repo
  alias Platform.Tenancy

  @type actor :: {:user, binary()} | term()
  @type error ::
          :forbidden
          | :not_found
          | :not_a_vote
          | :invalid_choice
          | :feedback_closed
          | Ecto.Changeset.t()

  @doc """
  May `actor` respond on `canvas_id`? The same gate every write applies, as a
  boolean, so a surface can disable its controls rather than offer a write
  that will be refused.
  """
  @spec can_respond?(actor(), term()) :: boolean()
  def can_respond?(actor, canvas_id), do: match?({:ok, _, _}, authorize(actor, canvas_id))

  @doc """
  Record `actor`'s choice on the `vote` node `node_id`, replacing any earlier
  choice they made on the same proposal.
  """
  @spec cast_vote(actor(), term(), term(), term()) ::
          {:ok, CanvasResponse.t()} | {:error, error()}
  def cast_vote(actor, canvas_id, node_id, choice) do
    with {:ok, canvas, user_id} <- authorize(actor, canvas_id),
         {:ok, props} <- vote_props(canvas, node_id),
         :ok <- offered_choice(props, choice),
         {:ok, response} <- upsert_vote(canvas.id, user_id, props["proposal_key"], choice) do
      broadcast(canvas.id, props["proposal_key"])
      {:ok, response}
    end
  end

  @doc """
  Append a piece of written feedback from `actor` to the `vote` node
  `node_id`. Blank bodies and bodies over `CanvasResponse.max_body/0`
  characters are refused.
  """
  @spec add_feedback(actor(), term(), term(), term()) ::
          {:ok, CanvasResponse.t()} | {:error, error()}
  def add_feedback(actor, canvas_id, node_id, body) do
    with {:ok, canvas, user_id} <- authorize(actor, canvas_id),
         {:ok, props} <- vote_props(canvas, node_id),
         :ok <- feedback_open(props),
         {:ok, response} <-
           %{
             canvas_id: canvas.id,
             user_id: user_id,
             proposal_key: props["proposal_key"],
             body: body
           }
           |> CanvasResponse.feedback_changeset()
           |> Repo.insert() do
      broadcast(canvas.id, props["proposal_key"])
      {:ok, response}
    end
  end

  @doc """
  What a `vote` node shows for one proposal: the tally per choice value, the
  number of votes, `viewer_user_id`'s current choice (nil when they have not
  voted or there is no viewer) and every piece of feedback oldest-first with
  its author.

  This reads; it does not authorize. Its only caller renders inside a canvas
  its host page already resolved for the viewer.
  """
  @spec proposal_summary(binary(), String.t(), binary() | nil) :: map()
  def proposal_summary(canvas_id, proposal_key, viewer_user_id)
      when is_binary(canvas_id) and is_binary(proposal_key) do
    tallies =
      from(r in CanvasResponse,
        where: r.canvas_id == ^canvas_id and r.proposal_key == ^proposal_key and r.kind == "vote",
        group_by: r.choice,
        select: {r.choice, count(r.id)}
      )
      |> Repo.all()
      |> Map.new()

    my_choice =
      if is_binary(viewer_user_id) do
        from(r in CanvasResponse,
          where:
            r.canvas_id == ^canvas_id and r.proposal_key == ^proposal_key and
              r.kind == "vote" and r.user_id == ^viewer_user_id,
          select: r.choice
        )
        |> Repo.one()
      end

    feedback =
      canvas_id
      |> rows_query()
      |> where([r], r.proposal_key == ^proposal_key and r.kind == "feedback")
      |> Repo.all()

    %{
      tallies: tallies,
      total_votes: tallies |> Map.values() |> Enum.sum(),
      my_choice: my_choice,
      feedback: feedback
    }
  end

  def proposal_summary(_canvas_id, _proposal_key, _viewer_user_id),
    do: %{tallies: %{}, total_votes: 0, my_choice: nil, feedback: []}

  @doc """
  Every response on `canvas_id`, oldest-first, each with its author's id and
  display name. Unauthorized: the MCP handler resolves the canvas through
  `Platform.Chat.Canvas.ToolAccess.fetch_for_read/3` before calling this.

  Each row: `%{id, proposal_key, kind, choice, body, author_id, author_name,
  inserted_at, updated_at}`.
  """
  @spec list_for_canvas(binary()) :: [map()]
  def list_for_canvas(canvas_id) when is_binary(canvas_id) do
    canvas_id |> rows_query() |> Repo.all()
  end

  # ── Authorization ────────────────────────────────────────────────────────

  defp authorize({:user, user_id} = actor, canvas_id)
       when is_binary(user_id) and is_binary(canvas_id) do
    # `audit: false`: this resolves a write, and the page that rendered the
    # canvas already recorded the read.
    case CanvasAccess.fetch_for_viewer(canvas_id, actor, audit: false) do
      {:ok, %Canvas{deleted_at: nil} = canvas, _level} ->
        if Tenancy.external_user?(%{id: user_id}),
          do: {:error, :forbidden},
          else: {:ok, canvas, user_id}

      {:ok, %Canvas{}, _level} ->
        {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp authorize(_actor, _canvas_id), do: {:error, :forbidden}

  # The stored row first. Canvas patches persist asynchronously
  # (`Canvas.Server.persist_async/5`), so a node added a moment ago may be in
  # the running server's document and not yet in the row; only then, and only
  # when a server is already running, ask it. A vote never starts a server.
  defp vote_props(%Canvas{id: canvas_id, document: document}, node_id)
       when is_binary(node_id) do
    with :error <- vote_node_props(document, node_id),
         pid when is_pid(pid) <- CanvasServer.whereis(canvas_id),
         {:ok, %{document: live}} <- CanvasServer.describe(canvas_id),
         {:ok, props} <- vote_node_props(live, node_id) do
      {:ok, props}
    else
      {:ok, props} -> {:ok, props}
      _ -> {:error, :not_a_vote}
    end
  end

  defp vote_props(_canvas, _node_id), do: {:error, :not_a_vote}

  defp vote_node_props(document, node_id) do
    case CanvasDocument.get_node(document, node_id) do
      %{"type" => "vote", "props" => %{"proposal_key" => key} = props}
      when is_binary(key) and key != "" ->
        {:ok, props}

      _ ->
        :error
    end
  end

  defp offered_choice(props, choice) when is_binary(choice) do
    if choice in choice_values(props), do: :ok, else: {:error, :invalid_choice}
  end

  defp offered_choice(_props, _choice), do: {:error, :invalid_choice}

  @doc "The choice values a `vote` node's props offer, in order."
  @spec choice_values(map()) :: [String.t()]
  def choice_values(props) when is_map(props) do
    props
    |> Map.get("choices")
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"value" => value} when is_binary(value) -> [value]
      _ -> []
    end)
  end

  @doc "Is written feedback open on a `vote` node? On unless `feedback: false`."
  @spec feedback_open?(map()) :: boolean()
  def feedback_open?(props) when is_map(props), do: Map.get(props, "feedback") != false

  defp feedback_open(props),
    do: if(feedback_open?(props), do: :ok, else: {:error, :feedback_closed})

  # ── Writes ───────────────────────────────────────────────────────────────

  defp upsert_vote(canvas_id, user_id, proposal_key, choice) do
    %{canvas_id: canvas_id, user_id: user_id, proposal_key: proposal_key, choice: choice}
    |> CanvasResponse.vote_changeset()
    |> Repo.insert(
      on_conflict: [set: [choice: choice, updated_at: DateTime.utc_now()]],
      conflict_target:
        {:unsafe_fragment, "(canvas_id, proposal_key, user_id) WHERE kind = 'vote'"},
      returning: true
    )
  end

  defp broadcast(canvas_id, proposal_key) do
    ChatPubSub.broadcast_canvas(canvas_id, {:canvas_responses_changed, canvas_id, proposal_key})
  end

  # ── Reads ────────────────────────────────────────────────────────────────

  defp rows_query(canvas_id) do
    from(r in CanvasResponse,
      left_join: u in User,
      on: u.id == r.user_id,
      where: r.canvas_id == ^canvas_id,
      order_by: [asc: r.inserted_at, asc: r.id],
      select: %{
        id: r.id,
        proposal_key: r.proposal_key,
        kind: r.kind,
        choice: r.choice,
        body: r.body,
        author_id: r.user_id,
        author_name: coalesce(u.name, "Unknown user"),
        inserted_at: r.inserted_at,
        updated_at: r.updated_at
      }
    )
  end
end
