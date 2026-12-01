defmodule PlatformWeb.SocialClipRevisionDisclosureTest do
  @moduledoc "The existing AI disclosure sheet on the editing-request form."
  use PlatformWeb.ConnCase, async: false
  import Ecto.Query
  import Phoenix.LiveViewTest
  import Platform.SocialFixtures
  alias Platform.Repo
  alias Platform.Chat.{AiDisclosure, Message}
  alias Platform.Social.{AgentDrafts, ClipEditRequest, ClipRender, ClipRevisions}

  setup do
    w = render_world!(ai_disclosure: :unacknowledged)
    file = stored_file!(w.project, "first cut #{unique()}", "first.mp4", "video/mp4")

    {:ok, clip} =
      AgentDrafts.submit_clip(
        w.scope,
        w.profile.id,
        %{
          "file_id" => file.id,
          "title" => "Working title",
          "caption" => "Working caption",
          "duration_s" => 30.0,
          "width" => 1080,
          "height" => 1920
        },
        w.agent.id
      )

    join!(w.profile.space_id, :agent, w.agent.id)

    runtime =
      Repo.insert!(%Platform.Agents.AgentRuntime{
        runtime_id: "revision-disc-#{unique()}",
        agent_id: w.agent.id,
        owner_user_id: w.approver.id,
        status: "active"
      })

    {:ok, _} =
      Platform.Access.RuntimeProfiles.create_for_runtime(runtime, ["social", "files"], nil)

    base = Repo.get_by!(ClipRender, clip_id: clip.id, rev: clip.rev)
    %{w: w, clip: clip, base: base}
  end

  defp open(conn, ctx) do
    {:ok, view, _} =
      live_isolated(conn, PlatformWeb.SocialClipRevisionHost,
        session: %{
          "scope" => ctx.w.scope,
          "profile_id" => ctx.w.profile.id,
          "clip_id" => ctx.clip.id,
          "user_id" => ctx.w.approver.id
        }
      )

    view
  end

  defp form_id(ctx), do: "#revision-#{ctx.clip.id}-request-form"
  defp component(view, ctx), do: with_target(view, "#revision-#{ctx.clip.id}")
  @sheet "[data-role='ai-disclosure-sheet']"

  defp agent_value(ctx), do: "agent:#{ctx.w.agent.id}"

  defp submit_to_agent(view, ctx, note \\ "Cut the pause") do
    view
    |> form(form_id(ctx), request: %{note: note, assignee: agent_value(ctx)})
    |> render_submit()
  end

  defp writes(ctx) do
    {Repo.aggregate(ClipEditRequest, :count),
     Repo.aggregate(from(m in Message, where: m.space_id == ^ctx.w.profile.space_id), :count)}
  end

  test "an unacknowledged person choosing an agent sees the sheet and nothing is written",
       %{conn: conn} = ctx do
    view = open(conn, ctx)
    before = writes(ctx)
    submit_to_agent(view, ctx)

    assert has_element?(view, @sheet)
    assert has_element?(view, "[data-role='ai-disclosure-copy']", "AI providers")
    assert writes(ctx) == before
    assert {0, _} = before
    assert ClipRevisions.latest(ctx.clip.id) == nil
    refute AiDisclosure.acknowledged?(ctx.w.approver.id)
  end

  test "a second submit while the sheet is open still writes nothing", %{conn: conn} = ctx do
    view = open(conn, ctx)
    submit_to_agent(view, ctx)
    submit_to_agent(view, ctx)

    assert has_element?(view, @sheet)
    assert {0, _} = writes(ctx)
  end

  test "Cancel closes the sheet, keeps the note and editor, and writes nothing",
       %{conn: conn} = ctx do
    view = open(conn, ctx)
    before = writes(ctx)
    submit_to_agent(view, ctx, "Keep this note")

    view |> element("#{@sheet} [data-role='ai-disclosure-cancel']") |> render_click()

    refute has_element?(view, @sheet)
    assert writes(ctx) == before
    assert has_element?(view, "#{form_id(ctx)} textarea", "Keep this note")
    assert has_element?(view, "#{form_id(ctx)} option[value='#{agent_value(ctx)}'][selected]")
    refute AiDisclosure.acknowledged?(ctx.w.approver.id)

    # The same form still sends once acknowledged.
    {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)
    view |> form(form_id(ctx)) |> render_submit()
    assert ClipRevisions.latest(ctx.clip.id).note == "Keep this note"
  end

  test "Continue records the acknowledgement and sends exactly one request, even replayed",
       %{conn: conn} = ctx do
    view = open(conn, ctx)
    submit_to_agent(view, ctx)

    view |> element("#{@sheet} [data-role='ai-disclosure-continue']") |> render_click()

    assert AiDisclosure.acknowledged?(ctx.w.approver.id)
    refute has_element?(view, @sheet)
    latest = ClipRevisions.latest(ctx.clip.id)
    assert latest.assigned_agent_id == ctx.w.agent.id
    assert latest.note == "Cut the pause"
    assert {1, _} = writes(ctx)
    messages = elem(writes(ctx), 1)

    # A replayed Continue (double click, retried event) has nothing held.
    component(view, ctx) |> render_click("ai_disclosure_continue", %{})
    component(view, ctx) |> render_click("ai_disclosure_continue", %{})
    assert writes(ctx) == {1, messages}
  end

  test "an acknowledged person sees no sheet and the request is sent", %{conn: conn} = ctx do
    {:ok, _} = AiDisclosure.acknowledge(ctx.w.approver.id)
    view = open(conn, ctx)
    submit_to_agent(view, ctx)

    refute has_element?(view, @sheet)
    assert ClipRevisions.latest(ctx.clip.id).assigned_agent_id == ctx.w.agent.id
    assert {1, _} = writes(ctx)
  end

  test "a self edit needs no sheet for an unacknowledged person", %{conn: conn} = ctx do
    view = open(conn, ctx)

    view
    |> form(form_id(ctx), request: %{note: "Mine", assignee: "self"})
    |> render_submit()

    refute has_element?(view, @sheet)
    assert ClipRevisions.latest(ctx.clip.id).assigned_user_id == ctx.w.approver.id
    refute AiDisclosure.acknowledged?(ctx.w.approver.id)
  end
end
