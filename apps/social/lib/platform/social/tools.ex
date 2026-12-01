defmodule Platform.Social.Tools do
  @moduledoc """
  Behaviour of the `social` bundle's tools (task 01a140a9-4c70, Social 4/7);
  definitions in `Platform.Social.ToolDefinitions`. Core dispatches here
  through the extension fallback in `ToolSurface.execute/3`, which puts the
  calling agent's home org in the context (`:agent_home_org`).

  ## Scope comes from the agent

  A call with no agent (no `agent_id` that loads an `agents` row) is refused
  with `no_agent`; it never falls through to `:root`. The scope is the
  context's `:agent_home_org` (core's rule), and every decision on it is
  `Platform.Social.visible_orgs/1`, the `RBAC SWAP POINT`. A client `org_id`
  only narrows `social_profile_list`, and only within that scope.

  ## No publish, no approve

  Writes go through `Platform.Social.AgentDrafts`, whose ceiling is
  `needs_approval`. The six `social_clip_job_*` tools
  work the job list in `Platform.Social.ClipJobs`; the claimer is always
  the calling agent, never an argument. `social_clip_submit` lands a clip as
  review pending; no tool records a human review decision, and the submitting agent
  comes from the context, never from arguments. `social_task_request`
  (Social 6/7) files a task through
  `Platform.Social.TaskBridge`, assigned to the calling agent; the agent
  and space come from the context, never from arguments. Refusals are Play-style envelopes
  `%{error, code, recoverable, suggestion}`; each status or lock refusal
  repeats that a human approves and the platform publishes.

  Assigned clip-edit request reads and returned-version appends go through
  `ClipRevisions` with the actual context runtime. Their explicit receipts
  contain no storage keys, media URLs, raw source or transcripts; append
  preserves the clip's working copy and creates no post or job.
  """

  import Ecto.Query

  alias Platform.Federation.ResultBound
  alias Platform.Social

  alias Platform.Social.{
    Account,
    AgentDrafts,
    Clip,
    ClipJob,
    ClipJobs,
    ClipReviewFeed,
    ClipRevisions,
    Idea,
    IdeaNote,
    IdeaNotes,
    IdeaVotes,
    Ideas,
    Post,
    PostEvent,
    PostEvents,
    Profile,
    Results,
    Studio,
    TaskBridge,
    ToolDefinitions
  }

  @human ToolDefinitions.human_approves()

  # Clip Studio 1/9: the clip job tools.
  @job_tools ~w(social_clip_job_list social_clip_job_claim social_clip_job_progress
                social_clip_job_complete social_clip_job_fail social_clip_job_source)

  # Social authoring 2/11: the tools that need the calling agent (the idea
  # creator, and the change log's actor on a draft write).
  @revision_tools ~w(social_clip_edit_request_list social_clip_edit_request_get social_clip_version_append)

  @agent_tools ~w(social_draft_create social_draft_update social_weekly_note_submit social_studio_draft_create
                  social_clip_update_copy)

  @spec execute(String.t(), map(), map()) :: {:ok, map()} | {:error, map()}
  def execute(tool, args, context) do
    args = if is_map(args), do: args, else: %{}
    context = if is_map(context), do: context, else: %{}

    cond do
      tool == "social_task_request" ->
        with {:ok, scope} <- scope(context), do: task_request(args, scope, context)

      tool == "social_clip_submit" ->
        with {:ok, scope} <- scope(context), do: clip_submit(args, scope, agent(context))

      tool in @job_tools ->
        with {:ok, scope} <- scope(context), do: job_tool(tool, args, scope, agent(context))

      tool == "social_idea_list" ->
        with {:ok, scope} <- scope(context),
             do: idea_list(args, scope, agent(context), context)

      tool == "social_idea_create" ->
        with {:ok, scope} <- scope(context),
             do: idea_create(args, scope, agent(context), context)

      tool == "social_idea_note_add" ->
        with {:ok, scope} <- scope(context),
             do: idea_note_add(args, scope, agent(context), context)

      tool in ~w(social_idea_vote social_idea_unvote social_idea_archive) ->
        with {:ok, scope} <- scope(context),
             do: idea_vote_tool(tool, args, scope, agent(context), context)

      tool in @revision_tools ->
        with {:ok, scope} <- scope(context),
             {:ok, actor} <- revision_actor(context),
             do: revision_tool(tool, args, scope, actor)

      tool in @agent_tools ->
        with {:ok, scope} <- scope(context), do: agent_tool(tool, args, scope, agent(context))

      tool in ToolDefinitions.names() ->
        with {:ok, scope} <- scope(context), do: run(tool, args, scope)

      true ->
        {:error, unknown_tool(tool)}
    end
  end

  # These tools require the execution context's actual runtime. Client actor,
  # runtime and org arguments cannot select the maker or widen its admission.
  defp revision_actor(%{runtime_id: runtime_id} = context) when is_binary(runtime_id) do
    case agent(context) do
      %Platform.Agents.Agent{id: id} -> {:ok, {:agent, id, runtime_id}}
      _ -> {:error, revision_error({:error, :unauthorized})}
    end
  end

  defp revision_actor(_), do: {:error, revision_error({:error, :unauthorized})}

  defp revision_tool("social_clip_edit_request_list", args, scope, actor) do
    case ClipRevisions.list_assigned(scope, actor) do
      {:ok, requests} ->
        {limit, offset} = ResultBound.page(args)

        page =
          requests |> Enum.drop(offset) |> Enum.take(limit) |> Enum.map(&revision_request_json/1)

        {:ok,
         ResultBound.paged(:requests, page, length(requests), offset, %{
           limit: limit,
           offset: offset
         })}

      error ->
        {:error, revision_error(error)}
    end
  end

  defp revision_tool("social_clip_edit_request_get", args, scope, actor) do
    case ClipRevisions.get_request(scope, args["request_id"], actor) do
      {:ok, request} -> {:ok, %{request: revision_request_json(request)}}
      error -> {:error, revision_error(error)}
    end
  end

  defp revision_tool("social_clip_version_append", args, scope, actor) do
    # The core contract rejects unsupported fields; never silently discard a
    # caption, role, transcript or unknown provenance key before validation.
    case ClipRevisions.append_version(scope, args["clip_id"], actor, Map.delete(args, "clip_id")) do
      {:ok, %{render: render, duplicate?: duplicate?}} ->
        {:ok, %{render: revision_render_json(render), duplicate?: duplicate?}}

      error ->
        {:error, revision_error(error)}
    end
  end

  defp revision_request_json(%{
         request: request,
         current_render_id: current_id,
         awaiting?: awaiting?
       }) do
    request
    |> Map.take([
      :id,
      :clip_id,
      :base_render_id,
      :requested_by_user_id,
      :assigned_user_id,
      :assigned_agent_id,
      :note,
      :notification_status,
      :notification_message_id,
      :notification_attempted_at,
      :returned_render_id,
      :returned_at,
      :inserted_at
    ])
    |> Map.put(:current_render_id, current_id)
    |> Map.put(:awaiting?, awaiting?)
  end

  defp revision_render_json(render) do
    Map.take(render, [
      :id,
      :clip_id,
      :rev,
      :file_id,
      :duration_s,
      :width,
      :height,
      :byte_size,
      :submitted_by_agent_id,
      :inserted_at
    ])
  end

  defp revision_error({:error, :probe_lifecycle}),
    do:
      err(
        :probe_lifecycle,
        "Video inspection could not finish safely; nothing was returned.",
        false,
        "Ask an operator to resolve the retained inspection before trying again."
      )

  defp revision_error({:error, reason}) when is_atom(reason) do
    err(
      reason,
      "Clip editing request refused (#{reason}).",
      true,
      "Use your current assigned request and an active admitted runtime; nothing was changed."
    )
  end

  defp revision_error(_),
    do:
      err(
        :invalid_argument,
        "Clip editing request refused.",
        true,
        "Check the request and version arguments; nothing was changed."
      )

  # ── Social 6/7: social_task_request ──────────────────────────────────

  @ref_keys ~w(meeting_id segment_ids episode_url start_s end_s)

  # The agent comes from the context and a client org_id is ignored (the
  # scope is the agent's home org). Core's context takes `space_id` from the
  # call's arguments (`Platform.Federation.ToolCall.build_context/2`), so it
  # is recorded only when the calling agent is a participant of that space.
  defp task_request(args, scope, context) do
    agent = agent(context)
    agent_ctx = %{agent_id: agent.id, space_id: heard_in(context, agent)}

    attrs = %{
      "profile_id" => args["profile_id"],
      "platforms" => args["platforms"],
      "ask" => args["ask"],
      "refs" => Map.take(args, @ref_keys)
    }

    case TaskBridge.request(scope, agent_ctx, attrs) do
      {:ok, %{task: task, created: created}} ->
        {:ok,
         %{
           task_id: task.id,
           created: created,
           status: task.status,
           profile_id: attrs["profile_id"],
           platforms: task.metadata["social"]["platforms"],
           hint:
             "Draft the posts with social_draft_create task_id=#{task.id} profile_id=#{attrs["profile_id"]}. " <>
               @human
         }}

      error ->
        {:error, task_error(error)}
    end
  end

  defp heard_in(%{agent_participant_id: id, space_id: space_id}, _agent)
       when is_binary(id) and is_binary(space_id),
       do: space_id

  defp heard_in(%{space_id: space_id}, agent) when is_binary(space_id) do
    if Platform.UUID.valid?(space_id) and Platform.Chat.get_agent_participant(space_id, agent.id),
      do: space_id
  end

  defp heard_in(_context, _agent), do: nil

  defp task_error({:error, :invalid_refs}) do
    err(
      :invalid_refs,
      "invalid refs: cite EITHER meeting_id with 1 to 50 segment_ids OR episode_url (http/https) with 0 <= start_s < end_s",
      true,
      "Pass exactly one kind of source."
    )
  end

  defp task_error({:error, :invalid_ask}) do
    err(
      :invalid_argument,
      "ask must be non-blank and at most #{TaskBridge.max_ask()} characters",
      true,
      "Pass the human's request in their words."
    )
  end

  defp task_error({:error, :invalid_platforms}) do
    err(
      :invalid_argument,
      "platforms must be a non-empty list of platform names",
      true,
      "Call social_profile_get for the profile's account platforms."
    )
  end

  defp task_error({:error, :not_found}), do: not_found("profile")

  defp task_error({:error, :profile_has_no_project}) do
    err(
      :profile_has_no_project,
      "the profile has no project, so there is nowhere to file the task",
      false,
      "Ask a human to set the profile's project."
    )
  end

  defp task_error({:error, :no_account_for_platform, platforms}) do
    err(
      :no_account_for_platform,
      "no live account on the profile for: #{Enum.join(platforms, ", ")}",
      true,
      "Call social_profile_get for the profile's account platforms."
    )
  end

  defp task_error({:error, :meeting_not_found}) do
    err(
      :meeting_not_found,
      "meeting not found in the profile's project",
      false,
      "Cite a meeting in the profile's project, or the episode by URL and time."
    )
  end

  defp task_error({:error, :segment_unclassified, ids}) do
    err(
      :segment_unclassified,
      "not classified yet: #{Enum.join(ids, ", ")}",
      true,
      "Retry shortly, or cite the episode by URL and time."
    )
  end

  defp task_error({:error, :segment_off_topic, ids}) do
    err(
      :segment_off_topic,
      "these segments were classed off-topic, so no social task is filed: #{Enum.join(ids, ", ")}",
      false,
      "Drop them; a social ask needs an on-topic segment."
    )
  end

  defp task_error({:error, :segment_retracted, ids}) do
    err(
      :segment_retracted,
      "these segments were retracted or stopped by a human, so no social task is filed: #{Enum.join(ids, ", ")}",
      false,
      "Do not file it; the human took the ask back."
    )
  end

  defp task_error({:error, :segment_being_filed}) do
    err(
      :segment_being_filed,
      "the meeting pipeline is filing a task for these segments right now",
      true,
      "Retry shortly: the filed task will be adopted."
    )
  end

  defp task_error({:error, :assignee_cannot_read}) do
    err(
      :assignee_cannot_read,
      "you cannot read the profile's project, so the task cannot be assigned to you",
      false,
      "Ask a human to file it, or to give your agent access to the project."
    )
  end

  defp task_error({:error, :no_agent}), do: no_agent()
  defp task_error(other), do: error_envelope(other)

  defp no_agent do
    err(
      :no_agent,
      "no agent: social tools act only for an agent",
      false,
      "Call through an agent runtime's MCP token or channel."
    )
  end

  # ── Clip Studio 1/9: social_clip_submit ──────────────────────────────

  # Only these argument keys reach AgentDrafts: never a review field, rev,
  # origin or an agent id. The submitting agent is the CALLER (context).
  @submit_keys ~w(file_id title caption speaker episode_code source_label platforms
                  duration_s width height)

  defp clip_submit(args, scope, agent) do
    attrs = Map.take(args, @submit_keys)

    case AgentDrafts.submit_clip(scope, args["profile_id"], attrs, agent.id) do
      {:ok, clip} -> {:ok, %{clip: clip_json(clip)}}
      error -> {:error, error_envelope(error)}
    end
  end

  # ── Clip Studio 1/9: the clip job tools ──────────────────────────────

  # The acting agent is ALWAYS the caller (context), never an argument; a
  # complete reads only the submit argument keys (ClipJobs.result_keys/0).
  defp job_tool("social_clip_job_list", args, scope, _agent) do
    filters = [status: blank_to_nil(args["status"]), kind: blank_to_nil(args["kind"])]

    case ClipJobs.list_jobs(scope, args["profile_id"], filters) do
      {:ok, jobs} ->
        {limit, offset} = ResultBound.page(args)
        page = jobs |> Enum.drop(offset) |> Enum.take(limit) |> Enum.map(&job_json/1)

        {:ok,
         ResultBound.paged(:jobs, page, length(jobs), offset, %{limit: limit, offset: offset})}

      error ->
        {:error, error_envelope(error)}
    end
  end

  defp job_tool("social_clip_job_claim", args, scope, agent) do
    opts =
      if Map.has_key?(args, "runner_profiles"),
        do: [runner_profiles: args["runner_profiles"]],
        else: []

    scope |> ClipJobs.claim(args["job_id"], agent.id, opts) |> job_reply()
  end

  defp job_tool("social_clip_job_source", args, scope, agent) do
    if Enum.any?(~w(file_id path url), &Map.has_key?(args, &1)) or
         (args["asset"] == "closing_video" and Map.has_key?(args, "source_file_id")) do
      {:error, error_envelope({:error, :invalid_asset})}
    else
      case ClipJobs.source_download(scope, args["job_id"], agent.id, args["asset"] || "episode") do
        {:ok, source} -> {:ok, source}
        error -> {:error, error_envelope(error)}
      end
    end
  end

  defp job_tool(
         "social_clip_job_progress",
         %{"picks" => picks, "progress" => progress} = args,
         scope,
         agent
       )
       when is_number(progress) and progress >= 0 and progress <= 1 do
    case ClipJobs.plan_episode(scope, args["job_id"], agent.id, picks) do
      {:ok, jobs} -> {:ok, %{jobs: Enum.map(jobs, &job_json/1)}}
      error -> {:error, error_envelope(error)}
    end
  end

  defp job_tool("social_clip_job_progress", args, scope, agent) do
    scope
    |> ClipJobs.progress(args["job_id"], agent.id, args["progress"], args["eta_s"])
    |> job_reply()
  end

  defp job_tool("social_clip_job_complete", args, scope, agent) do
    result = Map.take(args, ["closing_video" | ClipJobs.result_keys()])

    case ClipJobs.complete(scope, args["job_id"], agent.id, result) do
      {:ok, %{job: job, clip: clip}} ->
        {:ok, %{job: job_json(job), clip: clip && clip_json(clip)}}

      error ->
        {:error, error_envelope(error)}
    end
  end

  defp job_tool("social_clip_job_fail", args, scope, agent) do
    scope |> ClipJobs.fail(args["job_id"], agent.id, args["error"], args["code"]) |> job_reply()
  end

  defp job_reply({:ok, %ClipJob{} = job}), do: {:ok, %{job: job_json(job)}}
  defp job_reply(error), do: {:error, error_envelope(error)}

  # ── Social authoring 2/11: ideas, and drafts that name one ────────────

  @idea_keys ~w(title brief source_kind clip_id task_id meeting_id message_id source_url)

  # The agent is ALWAYS the caller (context): it is the idea's creator and
  # the change log's actor, never an argument.
  defp agent_tool("social_weekly_note_submit", args, scope, agent) do
    case Platform.Social.WeeklyNotes.submit(
           scope,
           args["profile_id"],
           args["week_start"],
           args["summary"],
           args["items"],
           {:agent, agent.id}
         ) do
      {:ok, note} ->
        {:ok, weekly_note_json(note)}

      {:error, reason} ->
        message = if is_atom(reason), do: Atom.to_string(reason), else: "invalid_note"

        {:error,
         err(
           :invalid_argument,
           message,
           true,
           "Check the assigned drafting agent, Monday delivery week and item payloads; humans decide separately."
         )}
    end
  end

  defp agent_tool("social_draft_create", args, scope, agent) do
    attrs = Map.drop(args, ["profile_id", "org_id"])

    case AgentDrafts.create_agent_drafts(scope, args["profile_id"], attrs, agent_id: agent.id) do
      {:ok, posts} -> {:ok, %{posts: Enum.map(posts, &post_json/1), count: length(posts)}}
      error -> {:error, error_envelope(error)}
    end
  end

  # The Studio draft tool: the profile comes from the account, never from an
  # argument. The agent id is the authenticated caller's.
  defp agent_tool("social_studio_draft_create", args, scope, agent) do
    attrs = Map.drop(args, ["account_id", "org_id"])

    case Studio.create_agent_draft(scope, args["account_id"], agent.id, attrs) do
      {:ok, post, how} ->
        {:ok, %{post: post_json(post), replayed: how == :replayed}}

      error ->
        {:error, studio_draft_error(error)}
    end
  end

  # Only the clip's title and caption. The keys come from the arguments; the
  # CALLER is the context's agent, who must be the profile's drafting agent
  # (decided under the lock in `AgentDrafts`), and `expected_copy_rev` is the
  # token from the caller's own read.
  defp agent_tool("social_clip_update_copy", args, scope, agent) do
    case AgentDrafts.update_clip_copy(
           scope,
           args["clip_id"],
           Map.take(args, ~w(title caption)),
           agent_id: agent.id,
           expected_copy_rev: args["expected_copy_rev"]
         ) do
      {:ok, clip} ->
        {:ok,
         %{
           clip: %{
             id: clip.id,
             title: clip.title,
             caption: clip.caption,
             copy_rev: ClipReviewFeed.copy_rev(clip),
             updated_at: DateTime.to_iso8601(clip.updated_at)
           }
         }}

      error ->
        {:error, error_envelope(error)}
    end
  end

  defp agent_tool("social_draft_update", args, scope, agent) do
    attrs = Map.drop(args, ["post_id", "org_id"])

    case AgentDrafts.update_agent_draft(scope, args["post_id"], attrs, agent_id: agent.id) do
      {:ok, post} -> {:ok, %{post: post_json(post)}}
      error -> {:error, error_envelope(error)}
    end
  end

  defp idea_create(args, scope, agent, context) do
    result =
      Platform.Repo.transaction(fn ->
        with %Profile{} = profile <- Social.lock_profile(scope, args["profile_id"], :share),
             {:ok, project_id} <- Platform.Social.Studio.require_studio_project(profile),
             {:ok, projection} <- board_authority(context, agent, profile, project_id),
             true <- valid_idea_create?(projection, args) || {:error, :invalid_board_argument},
             {:ok, idea} <-
               Ideas.create(scope, profile.id, Map.take(args, @idea_keys), {:agent, agent.id},
                 broadcast: false
               ) do
          {idea, projection}
        else
          {:error, reason} -> Platform.Repo.rollback(reason)
          _ -> Platform.Repo.rollback(:not_found)
        end
      end)

    case result do
      {:ok, {idea, projection}} ->
        Ideas.broadcast_changed(idea.profile_id)
        votes = %{vote_count: 0, voted: false}

        row =
          if projection == :narrow,
            do: narrow_idea_json(idea, [], votes, agent.id),
            else: idea_json(idea, [], votes)

        {:ok, %{idea: row}}

      {:error, :forbidden} ->
        {:error, not_found("profile")}

      {:error, :not_found} ->
        {:error, not_found("profile")}

      {:error, :studio_needs_project} ->
        {:error, not_found("profile")}

      {:error, :invalid_board_argument} ->
        {:error, invalid_board_argument()}

      {:error, reason} ->
        {:error, error_envelope({:error, reason})}
    end
  end

  defp valid_idea_create?(:full, _), do: true

  defp valid_idea_create?(:narrow, args) do
    Enum.all?(~w(clip_id task_id meeting_id message_id), &(not Map.has_key?(args, &1))) and
      args["source_kind"] in [nil, "agent", "url"]
  end

  defp idea_note_add(args, scope, agent, context) do
    result =
      with %Idea{} = initial <- Ideas.get(scope, args["idea_id"]) do
        Platform.Repo.transaction(fn ->
          with %Profile{} = profile <- Social.lock_profile(scope, initial.profile_id, :share),
               %Idea{} = idea <-
                 Platform.Repo.one(
                   from(i in Idea, where: i.id == ^initial.id, lock: "FOR UPDATE")
                 ),
               true <- idea.profile_id == profile.id and idea.org_id == profile.org_id,
               {:ok, projection} <- board_project_authority(context, agent, profile),
               true <- projection == :full or is_nil(idea.archived_at),
               {:ok, note} <-
                 IdeaNotes.add(scope, idea.id, {:agent, agent.id}, args["body"], broadcast: false) do
            {note, projection, profile.id}
          else
            {:error, reason} -> Platform.Repo.rollback(reason)
            _ -> Platform.Repo.rollback(:not_found)
          end
        end)
      else
        _ -> {:error, :not_found}
      end

    case result do
      {:ok, {note, projection, profile_id}} ->
        Ideas.broadcast_changed(profile_id)

        data =
          if projection == :narrow, do: narrow_note_json(note, agent.id), else: note_json(note)

        {:ok, %{note: data}}

      {:error, reason} when reason in [:forbidden, :not_found, :studio_needs_project] ->
        {:error, not_found("idea")}

      {:error, reason} when reason in [:body_required, :body_too_long] ->
        {:error,
         err(
           :invalid_argument,
           "body must be 1 to #{IdeaNote.max_body()} characters; nothing was written",
           true,
           "Send a shorter, non-blank note."
         )}

      {:error, reason} ->
        {:error, error_envelope({:error, reason})}
    end
  end

  defp idea_vote_tool(tool, args, scope, agent, context) do
    operation =
      %{
        "social_idea_vote" => :vote,
        "social_idea_unvote" => :unvote,
        "social_idea_archive" => :archive
      }[tool]

    authorize = fn profile ->
      case board_project_authority(context, agent, profile) do
        {:ok, _} -> :ok
        _ -> {:error, :not_found}
      end
    end

    case apply(IdeaVotes, operation, [
           scope,
           args["idea_id"],
           {:agent, agent.id},
           [authorize: authorize]
         ]) do
      {:ok, data} ->
        {:ok, data}

      {:error, :not_found} ->
        {:error, not_found("idea")}

      {:error, reason}
      when reason in [:own_idea, :idea_archived, :not_idea_author, :idea_has_posts] ->
        {:error,
         err(
           reason,
           "Idea action refused: #{reason}",
           false,
           "Refresh the visible idea and check its author and posts."
         )}

      error ->
        {:error, error_envelope(error)}
    end
  end

  defp board_project_authority(context, agent, profile) do
    with {:ok, project_id} <- Platform.Social.Studio.require_studio_project(profile),
         do: board_authority(context, agent, profile, project_id)
  end

  defp idea_list(args, scope, agent, context) do
    with %Profile{} = profile <- Social.get_profile(scope, args["profile_id"]),
         {:ok, project_id} <- Platform.Social.Studio.require_studio_project(profile),
         {:ok, projection} <- board_authority(context, agent, profile, project_id),
         true <-
           (valid_board_filter?(projection, args) and valid_selected_filter?(args)) ||
             {:error, :invalid_board_argument} do
      {limit, offset} = ResultBound.page(args)
      stage = blank_to_nil(args["stage"])
      selected = args["selected"]

      ideas =
        if IdeaVotes.allowed?(profile, {:agent, agent.id}),
          do: Ideas.list(scope, profile.id, archived: args["archived"] == true),
          else: []

      votes = IdeaVotes.summaries(ideas, {:agent, agent.id})
      posts = ideas |> Enum.map(& &1.id) |> Ideas.posts_by_idea()

      rows =
        ideas
        |> Enum.map(&{&1, Map.get(posts, &1.id, [])})
        |> Enum.filter(fn {idea, ps} ->
          current = IdeaVotes.stage(ps, votes[idea.id].vote_count)
          current = if projection == :narrow, do: narrow_stage(current), else: current
          (stage == nil or current == stage) and (selected == nil or selected == selected?(idea))
        end)

      page =
        rows
        |> Enum.sort_by(fn {idea, ps} ->
          vote = Map.fetch!(votes, idea.id)

          if IdeaVotes.stage(ps, vote.vote_count) in ~w(inbox shortlisted),
            do: {0, IdeaVotes.order_key(idea, vote.vote_count)},
            else: {1, {-DateTime.to_unix(idea.inserted_at, :microsecond), idea.id}}
        end)
        |> Enum.drop(offset)
        |> Enum.take(limit)
        |> Enum.map(fn {idea, ps} ->
          vote = Map.fetch!(votes, idea.id)

          if projection == :narrow,
            do: narrow_idea_json(idea, ps, vote, agent.id),
            else: idea_json(idea, ps, vote)
        end)

      {:ok,
       ResultBound.paged(:ideas, page, length(rows), offset, %{limit: limit, offset: offset})}
    else
      {:error, :invalid_board_argument} ->
        {:error, invalid_board_argument()}

      _ ->
        {:error, not_found("profile")}
    end
  end

  defp invalid_board_argument do
    err(
      :invalid_argument,
      "Unsupported idea-board argument; nothing was written.",
      true,
      "Use the arguments available to your board permission."
    )
  end

  defp board_authority(
         %{runtime_id: runtime_id},
         %{id: agent_id, status: status},
         profile,
         project_id
       )
       when is_binary(runtime_id) and status != "archived" do
    alias Platform.Access
    alias Platform.Access.Scope
    alias Platform.Agents.AgentRuntime

    with true <- Platform.UUID.valid?(agent_id),
         %Platform.Agents.Agent{status: current_status} when current_status != "archived" <-
           Platform.Repo.get(Platform.Agents.Agent, agent_id),
         true <- IdeaVotes.allowed?(profile, {:agent, agent_id}),
         %AgentRuntime{agent_id: ^agent_id, status: "active"} = runtime <-
           Platform.Repo.get_by(AgentRuntime, runtime_id: runtime_id),
         %Scope{own_cap: %Scope{} = own, owner_cap: %Scope{} = owner} = access <-
           Scope.for_runtime(runtime),
         resource = {:project, project_id},
         false <- Access.locked?(access, "social.use"),
         :ok <- Access.check(access, "social.use", resource),
         :ok <- Access.check(access, "social.ideas", resource) do
      cond do
        Access.can?(own, "social.use", resource) and Access.can?(owner, "social.use", resource) ->
          {:ok, :full}

        not Scope.guest?(owner) and Access.can?(own, "social.ideas", resource) and
            (Access.can?(owner, "social.ideas", resource) or
               Access.can?(owner, "social.use", resource)) ->
          {:ok, :narrow}

        true ->
          {:error, :forbidden}
      end
    else
      _ -> {:error, :forbidden}
    end
  end

  defp board_authority(_, _, _, _), do: {:error, :forbidden}

  defp valid_board_filter?(:full, _args), do: true

  defp valid_board_filter?(:narrow, args) do
    args["archived"] != true and
      blank_to_nil(args["stage"]) in [nil, "inbox", "shortlisted", "in_production"]
  end

  # The research selection, read from the idea row only. Never a vote count,
  # and never a time the agent can order by.
  defp selected?(%Idea{selected_at: at}), do: not is_nil(at)

  # A boolean or absent; anything else is invalid_argument. Runs after authority.
  defp valid_selected_filter?(args), do: Map.get(args, "selected") in [nil, true, false]

  defp narrow_stage(stage) when stage in ~w(inbox shortlisted), do: stage
  defp narrow_stage(_stage), do: "in_production"

  defp narrow_idea_json(idea, posts, votes, agent_id) do
    idea
    |> Map.take([:id, :profile_id, :title, :brief, :source_kind, :source_url, :inserted_at])
    |> Map.merge(%{
      board_stage: narrow_stage(IdeaVotes.stage(posts, votes.vote_count)),
      vote_count: votes.vote_count,
      voted: votes.voted,
      selected: selected?(idea),
      is_mine: idea.created_by_agent_id == agent_id,
      notes:
        idea.id
        |> IdeaNotes.list()
        |> Enum.map(&narrow_note_json(&1, agent_id))
    })
  end

  defp narrow_note_json(note, agent_id) do
    note
    |> Map.take([:id, :idea_id, :author_kind, :body, :inserted_at])
    |> Map.put(:is_mine, note.author_kind == "agent" and note.author_id == agent_id)
  end

  defp idea_json(%Idea{} = idea, posts, votes) do
    events = posts |> Enum.map(& &1.id) |> PostEvents.list_for_posts()

    revisions =
      for post <- posts,
          %PostEvent{} = e <- [PostEvents.open_revision(Map.get(events, post.id, []))] do
        %{
          post_id: post.id,
          note: e.note,
          requested_by_user_id: e.actor_id,
          requested_at: e.inserted_at
        }
      end

    idea
    |> Map.take([
      :id,
      :profile_id,
      :title,
      :brief,
      :source_kind,
      :clip_id,
      :task_id,
      :meeting_id,
      :message_id,
      :source_url,
      :created_by_user_id,
      :created_by_agent_id,
      :archived_at,
      :inserted_at
    ])
    |> Map.merge(%{
      stage: IdeaVotes.stage(posts, votes.vote_count),
      vote_count: votes.vote_count,
      voted: votes.voted,
      selected: selected?(idea),
      selected_at: idea.selected_at,
      posts: Enum.map(posts, &Map.put(post_json(&1), :events, events_json(events, &1.id))),
      open_revisions: revisions,
      notes: idea.id |> IdeaNotes.list() |> Enum.map(&note_json/1)
    })
  end

  defp note_json(%IdeaNote{} = note),
    do: Map.take(note, [:id, :idea_id, :author_kind, :author_id, :body, :inserted_at])

  defp posts_with_events(posts) do
    events = posts |> Enum.map(& &1.id) |> PostEvents.list_for_posts()
    Enum.map(posts, &Map.put(post_json(&1), :events, events_json(events, &1.id)))
  end

  defp events_json(events, post_id) do
    events
    |> Map.get(post_id, [])
    |> Enum.map(
      &Map.take(&1, [
        :id,
        :action,
        :actor_kind,
        :actor_id,
        :body_before,
        :body_after,
        :note,
        :inserted_at
      ])
    )
  end

  # ── Scope ────────────────────────────────────────────────────────────

  defp scope(context) do
    case agent(context) do
      nil ->
        {:error, no_agent()}

      agent ->
        {:ok, home_org(context, agent)}
    end
  end

  defp weekly_note_json(note) do
    %{
      id: note.id,
      profile_id: note.profile_id,
      week_start: Date.to_iso8601(note.week_start),
      author_kind: note.author_kind,
      author_id: note.author_id,
      summary: note.summary,
      inserted_at: DateTime.to_iso8601(note.inserted_at),
      items:
        Enum.map(note.items, fn item ->
          %{
            id: item.id,
            kind: item.kind,
            text: item.text,
            payload: item.payload,
            decision: item.decision,
            decided_by_user_id: item.decided_by_user_id,
            decided_at: if(item.decided_at, do: DateTime.to_iso8601(item.decided_at))
          }
        end)
    }
  end

  defp agent(%{agent: %Platform.Agents.Agent{} = agent}), do: agent

  defp agent(%{agent_id: id}) when is_binary(id) do
    if Platform.UUID.valid?(id), do: Platform.Repo.get(Platform.Agents.Agent, id)
  end

  defp agent(_), do: nil

  # Core's seam always sets this from the agent; the fallback (core's public
  # twin of the same rule) covers a direct call.
  defp home_org(%{agent_home_org: :root}, _agent), do: :root
  defp home_org(%{agent_home_org: {:tenant, id} = home}, _agent) when is_binary(id), do: home
  defp home_org(_context, agent), do: Platform.Experiments.Tools.home_org(agent)

  # ── Tools ────────────────────────────────────────────────────────────

  defp run("social_profile_list", args, scope) do
    org_id =
      case blank_to_nil(args["org_id"]) && Ecto.UUID.cast(args["org_id"]) do
        {:ok, id} -> id
        _ -> blank_to_nil(args["org_id"])
      end

    if org_id && not Social.org_visible?(scope, org_id) do
      {:error,
       err(
         :unauthorized,
         "unauthorized: not a member of org #{org_id}",
         false,
         "Drop org_id, or pass your own org. Your org comes from your agent."
       )}
    else
      profiles =
        scope
        |> Social.list_profiles()
        |> Enum.filter(&(org_id == nil or &1.org_id == org_id))
        |> Enum.map(&profile_json(&1, scope, false))

      {:ok, ResultBound.whole(:profiles, profiles)}
    end
  end

  defp run("social_profile_get", args, scope) do
    case Social.get_profile(scope, args["profile_id"]) do
      %Profile{} = profile -> {:ok, profile_json(profile, scope, true)}
      nil -> {:error, not_found("profile")}
    end
  end

  defp run("social_weekly_note_list", args, scope) do
    case Social.get_profile(scope, args["profile_id"]) do
      %Profile{} ->
        notes = Platform.Social.WeeklyNotes.list(scope, args["profile_id"])
        {limit, offset} = ResultBound.page(args)
        page = notes |> Enum.drop(offset) |> Enum.take(limit) |> Enum.map(&weekly_note_json/1)
        {:ok, ResultBound.paged(:notes, page, length(notes), offset)}

      nil ->
        {:error, not_found("profile")}
    end
  end

  defp run("social_results_get", args, scope) do
    with %Profile{} = profile <- Social.get_profile(scope, args["profile_id"]),
         {:ok, period} <- results_period(Map.get(args, "period", 30)) do
      {limit, offset} = ResultBound.page(args)
      rows = Results.by_idea([profile], period)
      page = rows |> Enum.drop(offset) |> Enum.take(limit) |> Enum.map(&results_json/1)

      accounts =
        Social.list_accounts(scope, profile_id: profile.id, include_archived: true)
        |> Enum.map(fn account ->
          %{
            account_id: account.id,
            platform: account.platform,
            count: Results.best_times_count(account),
            best_times: Results.best_times(account)
          }
        end)

      {:ok,
       ResultBound.paged(:by_idea, page, length(rows), offset, %{
         profile_id: profile.id,
         period: period,
         limit: limit,
         offset: offset,
         best_times: ResultBound.whole(:accounts, accounts)
       })}
    else
      nil ->
        {:error, not_found("profile")}

      _ ->
        {:error,
         err(
           :invalid_argument,
           "period must be 7, 30 or 90",
           true,
           "Pass an integer period of 7, 30 or 90 days."
         )}
    end
  end

  defp run("social_post_list", args, scope) do
    case Social.get_profile(scope, args["profile_id"]) do
      %Profile{} = profile ->
        {limit, offset} = ResultBound.page(args)

        filters = [
          profile_id: profile.id,
          status: blank_to_nil(args["status"]),
          refused: args["refused"] == true
        ]

        posts = Social.list_posts(scope, filters)
        page = posts |> Enum.drop(offset) |> Enum.take(limit) |> posts_with_events()

        {:ok,
         ResultBound.paged(:posts, page, length(posts), offset, %{limit: limit, offset: offset})}

      nil ->
        {:error, not_found("profile")}
    end
  end

  defp run("social_clip_propose", args, scope) do
    attrs =
      Map.take(
        args,
        ~w(source_url source_file_id transcript_file_id start_s end_s caption speaker crop_x platforms)
      )

    case AgentDrafts.propose_clip(scope, args["profile_id"], attrs) do
      {:ok, clip} -> {:ok, %{clip: clip_json(clip)}}
      error -> {:error, error_envelope(error)}
    end
  end

  # Social 5/7. Enqueues and returns: the render runs in Social's queue,
  # never in this tool-call process.
  defp run("social_clip_render", args, scope) do
    opts = %{"platforms" => args["platforms"], "force" => args["force"] == true}

    case Social.render_clip(scope, args["clip_id"], opts) do
      {:ok, clip} -> {:ok, %{clip: clip_json(clip)}}
      error -> {:error, error_envelope(error)}
    end
  end

  defp run("social_clip_list", args, scope) do
    with {:ok, review_status} <- review_filter(args["review_status"]),
         %Profile{} = profile <- Social.get_profile(scope, args["profile_id"]) do
      {limit, offset} = ResultBound.page(args)

      # Clip Studio 1/9: the review filter is applied here, over
      # Social.list_clips/2's result (social.ex is not edited).
      clips =
        scope
        |> Social.list_clips(profile_id: profile.id, status: blank_to_nil(args["status"]))
        |> Enum.filter(&(review_status == nil or &1.review_status == review_status))

      page =
        clips
        |> Enum.drop(offset)
        |> Enum.take(limit)
        |> Enum.map(fn clip ->
          {:ok, versions} = Platform.Social.ClipVersions.recent(scope, profile.id, clip.id)

          Map.put(
            clip_json(clip),
            :versions,
            Enum.map(versions, &Platform.Social.ClipVersions.metadata/1)
          )
        end)

      {:ok,
       ResultBound.paged(:clips, page, length(clips), offset, %{limit: limit, offset: offset})}
    else
      {:error, :invalid_review_status} ->
        {:error, error_envelope({:error, :invalid_review_status})}

      nil ->
        {:error, not_found("profile")}
    end
  end

  defp results_period(period) when period in [7, 30, 90], do: {:ok, period}
  defp results_period(_), do: {:error, :invalid_period}

  defp results_json(row) do
    row
    |> ResultBound.snippet(:title)
    |> Map.update!(:versions, fn versions ->
      Enum.map(
        versions,
        &Map.update!(&1, :published_at, fn value -> DateTime.to_iso8601(value) end)
      )
    end)
  end

  defp review_filter(value) do
    case blank_to_nil(value) do
      nil ->
        {:ok, nil}

      status ->
        if status in Clip.review_statuses(),
          do: {:ok, status},
          else: {:error, :invalid_review_status}
    end
  end

  # ── Envelopes ────────────────────────────────────────────────────────

  defp error_envelope({:error, {:incomplete_post, lines}}) do
    err(
      "incomplete_post",
      Enum.join(lines, "\n"),
      true,
      "Complete these fields before requesting publishing review."
    )
  end

  defp error_envelope({:error, :post_discarded}) do
    err(
      :post_discarded,
      "A person discarded this draft; nothing was changed.",
      false,
      "Do not recreate it without direction from a person."
    )
  end

  defp error_envelope({:error, :already_rendering}) do
    err(
      :already_rendering,
      "already rendering: this clip is in the render queue",
      true,
      "Poll social_clip_list until its status is rendered or failed."
    )
  end

  defp error_envelope({:error, :already_rendered}) do
    err(
      :already_rendered,
      "already rendered: pass force true to render it again",
      true,
      "Use its render_file_id, or call again with force true."
    )
  end

  defp error_envelope({:error, :profile_needs_project}) do
    err(
      :profile_needs_project,
      Social.profile_needs_project(),
      false,
      "Relay the error to a human in these words: an approver sets it in Social › Settings › Project for renders."
    )
  end

  defp error_envelope({:error, :invalid_source}) do
    err(
      :invalid_source,
      "give EITHER source_url OR source_file_id with transcript_file_id",
      true,
      "Pass one source kind; a file source needs both file ids."
    )
  end

  defp error_envelope({:error, :source_not_in_project}) do
    err(
      :source_not_in_project,
      "the source video and transcript must be files in the profile's project",
      true,
      "Upload them to the profile's project in Burrow Files and pass those ids."
    )
  end

  defp error_envelope({:error, :file_not_in_project}) do
    err(
      :file_not_in_project,
      "the file must be a video in Burrow Files in the profile's project",
      true,
      "Upload it with file_add using project_id = the profile's project, and pass that file_id."
    )
  end

  defp error_envelope({:error, :music_unavailable}) do
    err(
      :music_unavailable,
      "the selected music is not available in the job's project",
      false,
      "Fail this job safely. A human can select or upload project audio and rerender."
    )
  end

  defp error_envelope({:error, :closing_video_unavailable}) do
    err(
      :closing_video_unavailable,
      "the pinned closing video is unavailable or no longer matches this job",
      false,
      "Fail this job safely. A human can choose an available closing video and request a new render."
    )
  end

  defp error_envelope({:error, :invalid_asset}) do
    err(
      :invalid_asset,
      "choose episode, music or closing_video; asset identity comes from the job",
      false,
      "Pass only job_id and asset; never supply a file id, path or URL."
    )
  end

  defp error_envelope({:error, :closing_video_override}) do
    err(
      :closing_video_override,
      "a completion cannot change the pinned closing contract",
      false,
      "Omit closing_video; the job's immutable selection is used."
    )
  end

  defp error_envelope({:error, :output_measurements_unavailable}) do
    err(
      :output_measurements_unavailable,
      "the completed output could not be measured",
      false,
      "Fail this job safely; do not substitute source duration for total output duration."
    )
  end

  defp error_envelope({:error, :source_unavailable}) do
    err(
      :source_unavailable,
      "the episode source is not a storage-ready video in the job's current project",
      false,
      "Fail the episode job with social_clip_job_fail; do not copy files manually or use another project's file."
    )
  end

  defp error_envelope({:error, :not_a_video}) do
    err(
      :not_a_video,
      "the file is not a video (its content type must be video/*)",
      true,
      "Upload the rendered MP4 and pass its file_id."
    )
  end

  defp error_envelope({:error, :invalid_title}) do
    err(
      :invalid_title,
      "title must be non-blank and at most 200 characters",
      true,
      "Pass a shorter title, or omit it."
    )
  end

  defp error_envelope({:error, :clip_not_editable}) do
    err(
      :clip_not_editable,
      "this clip's copy can only be changed while it waits in review (rendered, review pending); nothing was changed. " <>
        @human,
      false,
      "Leave it to the reviewer, or submit a new clip with social_clip_submit."
    )
  end

  defp error_envelope({:error, :not_drafting_agent}) do
    err(
      :not_drafting_agent,
      "only this profile's configured drafting agent may change a clip's copy; nothing was changed. " <>
        @human,
      false,
      "Ask a profile approver to set you as the drafting agent in Settings, or leave the copy to the reviewer."
    )
  end

  defp error_envelope({:error, :stale_copy}) do
    err(
      :stale_copy,
      "the clip's title or caption changed since you read it (a person or another agent edited it); nothing was changed",
      true,
      "Read the clip again with social_clip_list, look at its current copy, and send its copy_rev if your edit still applies."
    )
  end

  defp error_envelope({:error, :copy_rev_required}) do
    err(
      :invalid_argument,
      "expected_copy_rev is required: the copy_rev of the clip as you last read it; nothing was changed",
      true,
      "Read the clip with social_clip_list and pass its copy_rev as expected_copy_rev."
    )
  end

  defp error_envelope({:error, :nothing_to_update}) do
    err(
      :invalid_argument,
      "pass title, caption or both; nothing was changed",
      true,
      "Pass the field you want to change."
    )
  end

  defp error_envelope({:error, {:invalid, field}}) do
    err(
      :invalid_argument,
      "#{field} must be text (a caption may also be null to clear it); nothing was changed",
      true,
      "Pass #{field} as a string."
    )
  end

  defp error_envelope({:error, :invalid_review_status}) do
    err(
      :invalid_review_status,
      "review_status must be one of pending, approved, rejected",
      true,
      "Omit review_status, or pass one of pending, approved, rejected."
    )
  end

  defp error_envelope({:error, :already_claimed}) do
    err(
      :already_claimed,
      "already claimed: another runner (or you) claimed this job first",
      false,
      "Call social_clip_job_list for another queued job."
    )
  end

  defp error_envelope({:error, {:base_profile_unknown, name}}) do
    err(
      :base_profile_unknown,
      "base profile #{inspect(name)} is not in your profile list (clip profile list); " <>
        "the job is now failed with BASE_PROFILE_UNKNOWN and nothing was rendered",
      false,
      "Do not run clip for this job. Relay to a human: set SOCIAL_CLIP_BASE_PROFILE to a profile " <>
        "the runner lists, or add #{inspect(name)} on the runner host, then re-queue."
    )
  end

  defp error_envelope({:error, :invalid_runner_profiles}) do
    err(
      :invalid_runner_profiles,
      "runner_profiles must be a list of profile names (strings)",
      true,
      "Pass the first column of `clip profile list`, one name per entry."
    )
  end

  defp error_envelope({:error, :not_claimer}) do
    err(
      :not_claimer,
      "not the claimer: only the agent that claimed this job may report on it",
      false,
      "Claim a queued job with social_clip_job_claim first."
    )
  end

  defp error_envelope({:error, :job_closed}) do
    err(
      :job_closed,
      "job closed: it is already done or failed",
      false,
      "Call social_clip_job_list for open jobs."
    )
  end

  defp error_envelope({:error, :invalid_progress}) do
    err(
      :invalid_progress,
      "progress must be a number from 0 to 1, and eta_s a number >= 0",
      true,
      "Pass progress as a fraction, e.g. 0.5."
    )
  end

  defp error_envelope({:error, :job_in_flight}) do
    err(
      :job_in_flight,
      "this clip already has an open job",
      true,
      "Wait for it to finish."
    )
  end

  defp error_envelope({:error, :invalid_error}) do
    err(
      :invalid_error,
      "error must be a non-blank string",
      true,
      "Say what went wrong, and pass the clip error code as code."
    )
  end

  defp error_envelope({:error, :invalid_crop_x}) do
    err(:invalid_argument, "crop_x must be a number from 0 to 1", true, "Omit it for the centre.")
  end

  defp error_envelope({:error, {:invalid_platforms, bad}}) do
    err(
      :invalid_argument,
      "platforms must be among the profile's accounts; not available: #{Enum.join(bad, ", ")}",
      true,
      "Call social_profile_get for the profile's account platforms."
    )
  end

  defp error_envelope({:error, :status_not_allowed}) do
    err(
      :status_not_allowed,
      "status not allowed: an agent may set draft or needs_approval, or quality_review on a brand with quality reviewers. " <>
        @human,
      true,
      "Omit status to request review (quality_review on a brand with quality reviewers, otherwise needs_approval), or pass draft."
    )
  end

  defp error_envelope({:error, :field_not_allowed, fields}) do
    err(
      :field_not_allowed,
      "field not allowed: #{Enum.join(fields, ", ")}. Approval, publishing and rejection fields are written by Burrow, never by an agent. " <>
        @human,
      true,
      "Drop #{Enum.join(fields, ", ")} and retry."
    )
  end

  defp error_envelope({:error, :banned_phrase, phrase}) do
    err(
      :banned_phrase,
      "banned phrase: the body contains \"#{phrase}\", which this brand never says; nothing was written",
      true,
      "Rewrite the body without \"#{phrase}\". social_profile_get lists the profile's voice.banned phrases."
    )
  end

  defp error_envelope({:error, :human_retime_required}) do
    err(
      :human_retime_required,
      "This post's time passed without approval; only a person can choose a new time.",
      false,
      "Keep the original missed time. Ask an authorized person to choose a new future time."
    )
  end

  defp error_envelope({:error, :post_locked}) do
    err(
      :post_locked,
      "post locked: it is past review and can no longer be edited by an agent. " <>
        @human,
      false,
      "Draft a new post with social_draft_create if a change is needed."
    )
  end

  defp error_envelope({:error, :not_found}), do: not_found("profile, account, post or clip")

  defp error_envelope({:error, :task_profile_mismatch}) do
    err(
      :task_profile_mismatch,
      "that task is a social task for another profile; nothing was written",
      false,
      "Draft for the task's own profile (task_get shows it), or drop task_id."
    )
  end

  defp error_envelope({:error, :idea_profile_mismatch}) do
    err(
      :idea_profile_mismatch,
      "that idea belongs to another profile; nothing was written",
      false,
      "Draft under the idea's own profile (social_idea_list shows it), or create an idea for this profile."
    )
  end

  defp error_envelope({:error, :idea_archived}) do
    err(
      :idea_archived,
      "that idea is archived and takes no new posts; nothing was written",
      false,
      "Create a new idea with social_idea_create, or drop idea_id."
    )
  end

  defp error_envelope({:error, :invalid_range}) do
    err(
      :invalid_range,
      "invalid range: start_s and end_s must be numbers with 0 <= start_s < end_s",
      true,
      "Pass start_s and end_s in seconds, end after start."
    )
  end

  defp error_envelope({:error, :invalid_source_url}) do
    err(
      :invalid_argument,
      "source_url must be an http or https URL",
      true,
      "Pass the episode's full URL."
    )
  end

  defp error_envelope({:error, :no_accounts}) do
    err(
      :invalid_argument,
      "account_ids must name at least one of the profile's accounts",
      true,
      "Call social_profile_get for the profile's account ids."
    )
  end

  defp error_envelope({:error, :account_archived}) do
    err(
      :account_archived,
      "an account is archived and takes no new posts; nothing was created",
      true,
      "Drop the archived account from account_ids."
    )
  end

  defp error_envelope({:error, :profile_has_no_channel}) do
    err(
      :profile_has_no_channel,
      "the profile has no channel for approval cards, so a post cannot wait for approval; nothing was written",
      true,
      "Save it as status draft, or ask a human to set the profile's channel."
    )
  end

  defp error_envelope({:error, %Ecto.Changeset{} = changeset}) do
    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
        Regex.replace(~r"%{(\w+)}", message, fn _, key ->
          opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
        end)
      end)

    :invalid_argument
    |> err(
      "invalid: " <> Enum.map_join(errors, "; ", fn {k, v} -> "#{k} #{Enum.join(v, ", ")}" end),
      true,
      "Fix the named fields and retry."
    )
    |> Map.put(:errors, errors)
  end

  defp error_envelope(other),
    do: err(:failed, "social tool failed: #{inspect(other)}", false, "Report this.")

  defp studio_draft_error({:error, :status_not_allowed}) do
    err(
      :status_not_allowed,
      "this tool creates a draft and nothing else; the status was not changed and nothing was created",
      false,
      "Omit status or pass draft. A person submits the draft from Today."
    )
  end

  defp studio_draft_error({:error, :request_id_required}) do
    err(
      :request_id_required,
      "request_id is required: 1 to 200 characters, chosen by you and reused on a retry",
      true,
      "Pass a request_id you generate once per draft and repeat it if you retry."
    )
  end

  defp studio_draft_error({:error, :request_id_conflict}) do
    err(
      :request_id_conflict,
      "that request_id was already used for a draft with different content; nothing was changed",
      false,
      "Use a new request_id for different content, or repeat the original content to get the original draft."
    )
  end

  defp studio_draft_error({:error, :idea_not_supported}) do
    err(
      :idea_not_supported,
      "linking a draft to an idea is not supported in this version; idea_id was refused and nothing was created",
      false,
      "Drop idea_id. A person can link ideas later."
    )
  end

  defp studio_draft_error({:error, :studio_disabled}) do
    err(
      :studio_disabled,
      "the new Studio flow is not switched on for this profile; nothing was created",
      false,
      "Ask a human approver to switch Studio on, or use social_draft_create."
    )
  end

  defp studio_draft_error({:error, :studio_needs_project}) do
    err(
      :studio_needs_project,
      "the profile has no live project, which Studio needs; nothing was created",
      false,
      "Ask a human approver to set the profile's project."
    )
  end

  defp studio_draft_error({:error, :file_not_in_project}) do
    err(
      :file_not_in_project,
      "every media file must be a Burrow Files file in the profile's org and project; nothing was created",
      true,
      "Upload it with file_add using project_id = the profile's project, and pass that file id."
    )
  end

  defp studio_draft_error({:error, :file_not_ready}) do
    err(
      :file_not_ready,
      "a media file is not ready (its upload is not finished); nothing was created",
      true,
      "Wait for the upload to finish, then retry with the same request_id."
    )
  end

  defp studio_draft_error({:error, :too_many_files}) do
    err(
      :invalid_argument,
      "media_file_ids must be a list of at most 20 file ids; nothing was created",
      true,
      "Pass fewer files."
    )
  end

  defp studio_draft_error({:error, :field_not_allowed, fields}) do
    err(
      :field_not_allowed,
      "this tool takes only account_id, request_id, body, media_file_ids, link_url and status draft; refused: #{Enum.join(fields, ", ")}",
      false,
      "Drop those fields. Scheduling, approval and publishing are a person's."
    )
  end

  defp studio_draft_error(other), do: error_envelope(other)

  defp not_found(what),
    do: err(:not_found, "#{what} not found", false, "Check the id with social_profile_list.")

  defp unknown_tool(tool) do
    err(
      :unknown_tool,
      "Unknown tool: #{tool}. There is no publish or approve tool: a human approves in Burrow and the platform publishes.",
      false,
      "The social tools are #{Enum.join(ToolDefinitions.names(), ", ")}."
    )
  end

  defp err(code, error, recoverable, suggestion),
    do: %{error: error, code: code, recoverable: recoverable, suggestion: suggestion}

  # ── JSON ─────────────────────────────────────────────────────────────

  defp profile_json(%Profile{} = p, scope, full?) do
    accounts =
      scope
      |> Social.list_accounts(profile_id: p.id)
      |> Enum.map(&account_json(&1, full?))

    base = %{
      id: p.id,
      org_id: p.org_id,
      name: p.name,
      home_url: p.home_url,
      default_hashtags: p.default_hashtags,
      accounts: accounts
    }

    if full?,
      do:
        Map.merge(base, %{
          voice_notes: p.voice_notes,
          timezone: p.timezone,
          voice: voice_json(p),
          drafting_agent_id: p.drafting_agent_id
        }),
      else: base
  end

  # Social authoring 4/11: the brand's voice as a drafting agent reads it.
  # banned phrases refuse a draft (`banned_phrase`); learnings are notes a
  # human accepted.
  defp voice_json(%Profile{} = p) do
    voice = Platform.Social.Voice.of(p)

    %{
      samples: voice.samples,
      banned: voice.banned,
      learnings:
        Enum.map(voice.learnings, &%{id: &1.id, text: &1.text, accepted_at: &1.accepted_at})
    }
  end

  defp account_json(%Account{} = a, false), do: account_json(a)

  # Slots are local to the profile's timezone; next_free_slot is UTC.
  defp account_json(%Account{} = a, true) do
    Map.merge(account_json(a), %{
      posting_slots: Enum.map(a.posting_slots || [], &%{weekday: &1.weekday, time: &1.time}),
      weekly_goal: a.weekly_goal,
      next_free_slot: Social.next_free_slot(a, DateTime.utc_now())
    })
  end

  # Never secret_slug, provider refs or anything credential-shaped.
  defp account_json(%Account{} = a),
    do: %{
      id: a.id,
      platform: a.platform,
      handle: a.handle,
      approval_mode: a.approval_mode,
      status: a.status
    }

  defp post_json(%Post{} = p) do
    Map.take(p, [
      :id,
      :account_id,
      :status,
      :body,
      :link_url,
      :media_file_ids,
      :scheduled_at,
      :schedule_reason,
      :error,
      :rejection_reason,
      :rejected_at,
      :refused_reason,
      :refused_at,
      :retry_after,
      :clip_id,
      :idea_id,
      :platform_post_id,
      :metrics,
      :metrics_synced_at,
      :publish_attempts,
      :published_at,
      :approved_at,
      :task_id,
      :meeting_id,
      :segment_ids,
      :episode_url,
      :start_s,
      :end_s,
      :cover_file_id,
      :cover_offset_ms,
      :cover_error,
      :inserted_at,
      :updated_at
    ])
    |> Map.put(:title, (p.platform_options || %{})["title"])
  end

  defp clip_json(%Clip{} = c),
    do:
      Map.take(c, [
        :id,
        :profile_id,
        :status,
        :error,
        :source_url,
        :source_file_id,
        :transcript_file_id,
        :requested_start_s,
        :requested_end_s,
        :start_s,
        :end_s,
        :title,
        :caption,
        :speaker,
        :episode_code,
        :origin,
        :source_label,
        :review_status,
        :review_note,
        :reviewed_at,
        :rev,
        :look,
        :trim_in_s,
        :trim_out_s,
        :crop_x,
        :platforms,
        :render_file_id,
        :duration_s,
        :width,
        :height,
        :byte_size,
        :attempts,
        :rendered_at
      ])
      |> Map.put(:next_rev, Platform.Social.ClipVersions.next_rev(c))
      |> Map.put(:copy_rev, ClipReviewFeed.copy_rev(c))
      |> Map.put(:review_note, if(ClipRevisions.editing_note?(c), do: nil, else: c.review_note))

  defp job_json(%ClipJob{} = j),
    do:
      Map.take(j, [
        :id,
        :profile_id,
        :clip_id,
        :kind,
        :status,
        :progress,
        :eta_s,
        :payload,
        :result,
        :error,
        :claimed_by_agent_id,
        :claimed_at,
        :finished_at,
        :inserted_at
      ])

  defp blank_to_nil(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)
  defp blank_to_nil(_), do: nil
end
