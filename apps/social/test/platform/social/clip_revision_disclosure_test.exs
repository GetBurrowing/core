defmodule Platform.Social.ClipRevisionDisclosureTest do
  @moduledoc """
  An editing request to an AGENT needs the requester's one-time AI disclosure
  acknowledgement (`Platform.Chat.AiDisclosure`), enforced in
  `ClipRevisions.request_edit/4` itself.
  """
  use Platform.DataCase, async: false
  import Ecto.Query
  import Platform.SocialFixtures
  alias Platform.{Repo, Social}
  alias Platform.Chat.{AiDisclosure, Message}
  alias Platform.Social.{AgentDrafts, Clip, ClipEditRequest, ClipRender, ClipRevisions}

  setup do
    w = render_world!(ai_disclosure: :unacknowledged)
    file = stored_file!(w.project, video_bytes() <> "base #{unique()}", "first.mp4", "video/mp4")

    {:ok, clip} =
      AgentDrafts.submit_clip(
        w.scope,
        w.profile.id,
        %{
          "file_id" => file.id,
          "title" => "Working title",
          "caption" => "Working copy",
          "duration_s" => 30.0,
          "width" => 1080,
          "height" => 1920
        },
        w.agent.id
      )

    base = Repo.get_by!(ClipRender, clip_id: clip.id, rev: clip.rev)
    %{w: w, clip: clip, base: base}
  end

  defp video_bytes,
    do: File.read!(Path.expand("../../support/fixtures/episode_pipeline/one.mp4", __DIR__))

  defp eligible_agent!(w) do
    join!(w.profile.space_id, :agent, w.agent.id)

    runtime =
      Repo.insert!(%Platform.Agents.AgentRuntime{
        runtime_id: "disclosure-#{unique()}",
        agent_id: w.agent.id,
        owner_user_id: w.approver.id,
        status: "active"
      })

    {:ok, _} =
      Platform.Access.RuntimeProfiles.create_for_runtime(runtime, ["social", "files"], nil)

    runtime
  end

  defp attrs(ctx, overrides \\ %{}) do
    Map.merge(
      %{
        base_render_id: ctx.base.id,
        assignee: {:agent, ctx.w.agent.id},
        note: "Trim the intro",
        request_id: Ecto.UUID.generate()
      },
      overrides
    )
  end

  defp request(ctx, attrs), do: request_as(ctx, ctx.w.approver.id, attrs)

  defp request_as(ctx, user_id, attrs),
    do: ClipRevisions.request_edit(ctx.w.scope, ctx.clip.id, user_id, attrs)

  defp forget_acknowledgement!(user_id) do
    from(u in Platform.Accounts.User,
      where: u.id == ^user_id,
      update: [
        set: [preferences: fragment("? - ?", u.preferences, ^AiDisclosure.preference_key())]
      ]
    )
    |> Repo.update_all([])
  end

  # Every write an editing request can make: request rows, Chat messages in the
  # profile's space (the notification), and the clip row itself.
  defp writes(ctx) do
    %{
      requests: Repo.aggregate(ClipEditRequest, :count),
      messages:
        Repo.aggregate(from(m in Message, where: m.space_id == ^ctx.w.profile.space_id), :count),
      clip: Repo.get!(Clip, ctx.clip.id)
    }
  end

  test "an unacknowledged person assigning an agent writes no request and no notification",
       ctx do
    eligible_agent!(ctx.w)
    before = writes(ctx)

    assert {:error, :ai_disclosure_required} = request(ctx, attrs(ctx))

    assert writes(ctx) == before
    assert before.requests == 0
    assert Repo.get!(Clip, ctx.clip.id).review_status == "pending"
    refute AiDisclosure.acknowledged?(ctx.w.approver.id)
  end

  test "the refusal comes after target authorization and before any state check", ctx do
    # The agent is not in the space: the existing recipient refusal wins.
    assert {:error, :maker_unavailable} = request(ctx, attrs(ctx))

    eligible_agent!(ctx.w)
    # A stale base is the existing refusal; disclosure never masks it.
    assert {:error, :stale_version} =
             request(ctx, attrs(ctx, %{base_render_id: Ecto.UUID.generate()}))

    # An outsider is refused as before, not asked for disclosure.
    assert {:error, reason} = request_as(ctx, ctx.w.outsider.id, attrs(ctx))
    refute reason == :ai_disclosure_required
  end

  test "a nil actor opens no creation path and is never inferred to be authorised", ctx do
    eligible_agent!(ctx.w)
    # AiDisclosure.check(nil, ...) is :ok; ClipRevisions must stay human-authorised.
    assert :ok = AiDisclosure.check(nil, ctx.w.agent, "x")
    assert {:error, reason} = request_as(ctx, nil, attrs(ctx))
    refute reason == :ai_disclosure_required
    assert {:error, _} = request_as(ctx, nil, attrs(ctx, %{assignee: :self}))
    assert Repo.aggregate(ClipEditRequest, :count) == 0
  end

  test "replacing an agent request is refused for an unacknowledged person and changes nothing",
       ctx do
    eligible_agent!(ctx.w)
    {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)
    assert {:ok, %{request: old}} = request(ctx, attrs(ctx))
    # A genuinely failed notification is the replaceable state.
    Repo.update_all(from(r in ClipEditRequest, where: r.id == ^old.id),
      set: [notification_status: "failed"]
    )

    old = Repo.get!(ClipEditRequest, old.id)
    forget_acknowledgement!(ctx.w.approver.id)
    before = writes(ctx)

    assert {:error, :ai_disclosure_required} =
             request(ctx, attrs(ctx, %{replaces_request_id: old.id, note: "Second try"}))

    assert writes(ctx) == before
    assert before.requests == 1
    assert Repo.get!(ClipEditRequest, old.id) == old
    assert ClipRevisions.latest(ctx.clip.id).id == old.id
  end

  test "a self edit is not replaceable by an agent request, so no disclosure question arises",
       ctx do
    eligible_agent!(ctx.w)
    assert {:ok, %{request: self_request}} = request(ctx, attrs(ctx, %{assignee: :self}))
    before = writes(ctx)

    assert {:error, :request_not_replaceable} =
             request(ctx, attrs(ctx, %{replaces_request_id: self_request.id}))

    assert writes(ctx) == before
  end

  test "a self edit never needs the acknowledgement", ctx do
    assert {:ok, %{request: req, notification: :not_applicable}} =
             request(ctx, attrs(ctx, %{assignee: :self}))

    assert req.assigned_user_id == ctx.w.approver.id
    refute AiDisclosure.acknowledged?(ctx.w.approver.id)
  end

  test "after acknowledging, the same held request commits exactly once under replay", ctx do
    eligible_agent!(ctx.w)
    held = attrs(ctx)

    assert {:error, :ai_disclosure_required} = request(ctx, held)
    assert Repo.aggregate(ClipEditRequest, :count) == 0

    assert {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)
    assert {:ok, %{request: first, notification: :sent}} = request(ctx, held)
    assert {:ok, %{request: same}} = request(ctx, held)
    assert {:ok, %{request: again}} = request(ctx, held)

    assert first.id == same.id and same.id == again.id
    assert Repo.aggregate(ClipEditRequest, :count) == 1

    assert Repo.aggregate(
             from(m in Message,
               where:
                 m.space_id == ^ctx.w.profile.space_id and
                   fragment("?->>'social_clip_edit_request_id' = ?", m.metadata, ^first.id)
             ),
             :count
           ) == 1
  end

  test "an acknowledged send is unchanged", ctx do
    eligible_agent!(ctx.w)
    {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)

    assert {:ok, %{request: req, notification: :sent}} = request(ctx, attrs(ctx))
    assert req.assigned_agent_id == ctx.w.agent.id
    assert Repo.get!(Clip, ctx.clip.id).review_status == "rejected"
  end

  test "an agent replacement by an acknowledged person is unchanged", ctx do
    eligible_agent!(ctx.w)
    {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)
    assert {:ok, %{request: old}} = request(ctx, attrs(ctx))

    Repo.update_all(from(r in ClipEditRequest, where: r.id == ^old.id),
      set: [notification_status: "failed"]
    )

    assert {:ok, %{request: replaced, notification: :sent}} =
             request(ctx, attrs(ctx, %{replaces_request_id: old.id}))

    assert ClipRevisions.latest(ctx.clip.id).id == replaced.id
  end

  test "an existing request's maker reads and returns it without the requester's acknowledgement",
       ctx do
    runtime = eligible_agent!(ctx.w)
    {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)
    assert {:ok, %{request: req}} = request(ctx, attrs(ctx))

    # Remove the requester's acknowledgement: the maker's read and return must
    # not look at it.
    forget_acknowledgement!(ctx.w.approver.id)
    refute AiDisclosure.acknowledged?(ctx.w.approver.id)
    actor = {:agent, ctx.w.agent.id, runtime.runtime_id}

    assert {:ok, %{request: read, awaiting?: true}} =
             ClipRevisions.get_request(ctx.w.scope, req.id, actor)

    assert read.note == "Trim the intro"
    assert {:ok, [%{request: listed}]} = ClipRevisions.list_assigned(ctx.w.scope, actor)
    assert listed.id == req.id

    output = stored_file!(ctx.w.project, video_bytes(), "new.mp4", "video/mp4")

    {:ok, submission_id} =
      Platform.Social.ClipRevisionContract.submission_id(
        req.id,
        ctx.clip.id,
        ctx.base.id,
        output.content_hash
      )

    assert {:ok, %{duplicate?: false}} =
             ClipRevisions.append_version(ctx.w.scope, ctx.clip.id, actor, %{
               file_id: output.id,
               sha256: output.content_hash,
               byte_size: output.byte_size,
               duration_s: 0.3,
               width: 320,
               height: 180,
               base_render_id: ctx.base.id,
               request_id: req.id,
               submission_id: submission_id
             })

    assert Repo.get!(ClipEditRequest, req.id).returned_render_id
    _ = Social
  end
end
