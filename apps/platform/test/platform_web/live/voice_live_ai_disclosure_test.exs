defmodule PlatformWeb.VoiceLiveAiDisclosureTest do
  @moduledoc """
  The AI disclosure on the Voice tab (task 01a1934d, App Store guideline
  5.1.2(i)). Every Voice turn goes to an agent, so a person who has not
  pressed Continue on this install sees ChatLive's sheet, "Before you
  message an agent", and NOTHING is posted until they do. The gate is
  `Platform.Chat.AiDisclosure.check/3`, the one ChatLive and the app API
  call.

  Driven through `/voice` as the VoiceTab hook drives it (`render_hook/3`).
  Fixture names are generic.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AiDisclosure
  alias Platform.Chat.Message
  alias Platform.Repo

  # The front door (slug meeting-assistant) answers by relaying, so it is
  # listed only while another agent can answer (task 01a23353).
  setup do
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()
    :ok
  end

  setup %{conn: conn} do
    viewer = user!()
    agent = burrow!()
    {:ok, conn: init_test_session(conn, current_user_id: viewer.id), viewer: viewer, agent: agent}
  end

  test "an on-device turn without consent shows the disclosure and posts nothing; Continue posts it",
       %{conn: conn, viewer: viewer, agent: agent} do
    view = ready!(conn)
    before = message_count()

    hook(view, "voice_native_turn", %{
      "text" => "what is on today",
      "client_turn_id" => "ct-gate",
      "at" => "9:41 AM"
    })

    assert_reply(view, %{ok: false, error: "ai_disclosure_required"})
    assert message_count() == before
    assert dm_rows(viewer, agent) == []
    assert has_element?(view, "[data-role=ai-disclosure-sheet]")
    assert render(view) =~ "Before you message an agent"

    view |> element("[data-role=ai-disclosure-continue]") |> render_click()

    assert AiDisclosure.acknowledged?(viewer.id)
    refute has_element?(view, "[data-role=ai-disclosure-sheet]")
    assert [turn] = dm_rows(viewer, agent)
    assert turn.content == "what is on today"
    assert turn.metadata["client_turn_id"] == "ct-gate"
    assert message_count() == before + 1

    # The phone's Retry of the same turn finds it; nothing posts twice.
    hook(view, "voice_native_turn", %{"text" => "what is on today", "client_turn_id" => "ct-gate"})

    assert_reply(view, %{ok: true})
    assert message_count() == before + 1

    # Once acknowledged, the next turn posts straight away.
    hook(view, "voice_native_turn", %{"text" => "and tomorrow", "client_turn_id" => "ct-next"})
    assert_reply(view, %{ok: true})
    assert length(dm_rows(viewer, agent)) == 2
  end

  test "a typed turn without consent is held; Not now drops it; Continue sends it",
       %{conn: conn, viewer: viewer, agent: agent} do
    {:ok, view, _html} = live(conn, ~p"/voice")
    before = message_count()

    {:ok, dm} = Chat.find_or_create_dm(viewer.id, "agent", agent.id)
    hook(view, "voice_type", %{"type" => %{"text" => "hello there"}})
    assert has_element?(view, "[data-role=ai-disclosure-sheet]")
    assert message_count() == before

    view |> element("[data-role=ai-disclosure-cancel]") |> render_click()
    refute has_element?(view, "[data-role=ai-disclosure-sheet]")
    refute AiDisclosure.acknowledged?(viewer.id)
    assert message_count() == before

    hook(view, "voice_type", %{"type" => %{"text" => "hello again"}})
    view |> element("[data-role=ai-disclosure-continue]") |> render_click()
    assert AiDisclosure.acknowledged?(viewer.id)
    assert render(view) =~ "hello again"
    refute render(view) =~ "hello there"
    # With no session and no context a typed turn only shows in the tab.
    assert Repo.aggregate(from(m in Message, where: m.space_id == ^dm.id), :count) == 0
  end

  test "a server voice session does not start without consent", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/voice")

    hook(view, "voice_start", %{})
    assert_reply(view, %{ok: false, error: "ai_disclosure_required"})
    assert has_element?(view, "[data-role=ai-disclosure-sheet]")
    assert assigns(view).session == nil
  end

  test "with only the old consent a Voice turn is held and the notice shown", %{conn: conn} do
    viewer = Platform.ExternalUserFixtures.old_consent_user!()
    view = conn |> init_test_session(current_user_id: viewer.id) |> ready!()
    before = message_count()

    hook(view, "voice_native_turn", %{"text" => "hi", "client_turn_id" => "ct-old"})
    assert_reply(view, %{ok: false, error: "ai_disclosure_required"})
    assert has_element?(view, "[data-role=ai-disclosure-sheet]")
    assert message_count() == before
  end

  test "a person who already pressed Continue is not asked", %{
    conn: conn,
    viewer: viewer,
    agent: agent
  } do
    {:ok, _} = AiDisclosure.acknowledge(viewer.id)
    view = ready!(conn)

    hook(view, "voice_native_turn", %{"text" => "hi", "client_turn_id" => "ct-ok"})
    assert_reply(view, %{ok: true})
    refute has_element?(view, "[data-role=ai-disclosure-sheet]")
    assert [_] = dm_rows(viewer, agent)
  end

  # ── helpers ───────────────────────────────────────────────────────────

  defp ready!(conn) do
    {:ok, view, _html} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true, "locale" => "en-US"})
    assert assigns(view).on_device?
    view
  end

  defp hook(view, event, params), do: view |> element("#voice-area") |> render_hook(event, params)

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp message_count, do: Repo.aggregate(Message, :count)

  defp dm_rows(user, agent) do
    {:ok, dm} = Chat.find_or_create_dm(user.id, "agent", agent.id)
    from(m in Message, where: m.space_id == ^dm.id, order_by: [asc: m.id]) |> Repo.all()
  end

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: "Voice viewer #{n}",
      email: "voice_disclosure_#{n}@example.com",
      oidc_sub: "oidc-voice-disclosure-#{n}"
    })
  end

  defp burrow! do
    from(a in Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(
      set: [slug: "meeting-assistant-old-#{System.unique_integer([:positive])}", status: "paused"]
    )

    %Agent{}
    |> Agent.changeset(%{
      slug: "meeting-assistant",
      name: "Burrow",
      status: "active",
      color: "orange"
    })
    |> Repo.insert!()
    |> with_voice_runtime()
  end

  # So the server path's `talkable?/1` passes and the gate is what refuses.
  defp with_voice_runtime(agent) do
    {:ok, _runtime, _raw} =
      Platform.Federation.register_voice_runtime(user!().id, agent, %{
        metadata: %{
          "client_info" => %{
            "features" => ["meeting_voice"],
            "livekit_agent_name" => "meeting-voice-agent"
          }
        }
      })

    Repo.reload(agent)
  end
end
