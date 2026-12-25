defmodule PlatformWeb.VoiceLiveFrontDoorTest do
  @moduledoc """
  The Voice tab around the front door (task 01a2239d stage 4), on the
  device path: a fresh user opens on it with the mic enabled; only a
  partner the user picked is remembered; a reply another agent answered
  reads "from <Name>"; and every front-door chunk restarts the answer timer.

  Fixture names are generic.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Repo

  # Built-in agents answer only with model credentials present, and the
  # front door only while it has an agent to relay to; without both
  # `Chat.dm_agent_candidates/3` drops them (task 01a23353).
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    Platform.AgentCapabilityFixtures.put_credentials!(tmp_dir, :present)
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()
    :ok
  end

  setup %{conn: conn} do
    viewer = user!()
    agent = burrow!()
    {:ok, conn: init_test_session(conn, current_user_id: viewer.id), viewer: viewer, agent: agent}
  end

  test "a fresh user mounts on it, on the device, with the mic enabled",
       %{conn: conn, agent: front_door} do
    # The front door answers by relaying (task 01a23353), so it needs an
    # answerable agent to relay to.
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()
    view = ready!(conn)

    assert assigns(view).partner.agent.id == front_door.id
    assert text(doc(view), "#partner-name") == "Burrow"
    refute has_element?(view, "#mic[disabled]")
    refute render(view) =~ "No voice partner"
  end

  test "a stored front-door id is no pick: it stays on the front door and the device forgets it",
       %{conn: conn, viewer: viewer, agent: front_door} do
    key = "burrow-voice-partner:#{viewer.id}"
    {:ok, view, _html} = live(conn, ~p"/voice")

    view |> element("#voice-screen") |> render_hook("voice_restore", %{key => front_door.id})

    assert_push_event(view, "voice_saved", %{key: ^key, id: nil})
    assert assigns(view).partner.agent.id == front_door.id
    refute has_element?(view, "#voice-toast")
  end

  test "picking the front door stores nothing; picking another agent stores it",
       %{conn: conn, viewer: viewer, agent: front_door} do
    other = agent!("helper-#{System.unique_integer([:positive])}", "Helper")
    key = "burrow-voice-partner:#{viewer.id}"
    {:ok, view, _html} = live(conn, ~p"/voice")

    view |> element("#partner-opt-#{other.id}") |> render_click()
    assert_push_event(view, "voice_saved", %{key: ^key, id: picked})
    assert picked == other.id

    view |> element("#partner-opt-#{front_door.id}") |> render_click()
    assert_push_event(view, "voice_saved", %{key: ^key, id: nil})
    assert assigns(view).partner.agent.id == front_door.id
  end

  test "a reply answered by another agent reads from <Name>; its own or an unknown one does not",
       %{conn: conn, agent: front_door} do
    other = agent!("helper-#{System.unique_integer([:positive])}", "Helper")

    for {answered_by, expect} <- [
          {other.id, "from Helper · 9:41 AM"},
          {front_door.id, nil},
          {Ecto.UUID.generate(), nil}
        ] do
      view = ready!(conn)
      c = turn!(view, "ct-#{System.unique_integer([:positive])}", "9:41 AM")
      bubbles = view |> doc() |> q("#voice-turns > .agent") |> Enum.count()

      {:ok, _} =
        Chat.post_message(%{
          space_id: c.space_id,
          participant_id: c.agent_participant_id,
          content_type: "text",
          content: "Asking Helper. From Helper: the answer.",
          metadata: %{"front_door" => %{"answered_by" => answered_by}}
        })

      _ = render(view)
      last = view |> doc() |> q("#voice-turns > .agent") |> Enum.to_list() |> List.last()
      assert LazyHTML.text(last) =~ "Asking Helper. From Helper: the answer."
      meta = last |> LazyHTML.query("[data-reply-from]") |> LazyHTML.text() |> String.trim()

      # The clock is the device's, from the turn it answers.
      assert meta == (expect || "")

      # One bubble: the "Asking" sentence is the reply's first, not its own.
      assert view |> doc() |> q("#voice-turns > .agent") |> Enum.count() == bubbles + 1
    end
  end

  # Moore's audit (task 01a2239d): the front door, named Burrow, fronts the
  # install's Burrow agent, so the sheet shows one Burrow and a reply that
  # Burrow answered reads no "from Burrow"; another agent's still does.
  test "with the install's Burrow present: one Burrow row, and its answers carry no attribution",
       %{conn: conn, agent: front_door} do
    burrow = install_burrow!()
    other = agent!("helper-#{System.unique_integer([:positive])}", "Helper")

    {:ok, view, _html} = live(conn, ~p"/voice")
    view |> element("#partner") |> render_click()
    d = doc(view)
    names = d |> q("#partner-list > .opt b") |> Enum.map(&String.trim(LazyHTML.text(&1)))
    assert Enum.count(names, &(&1 == "Burrow")) == 1
    assert "Helper" in names
    assert d |> q("#partner-opt-#{front_door.id}") |> Enum.count() == 1
    assert d |> q("#partner-opt-#{burrow.id}") |> Enum.count() == 0
    assert d |> q("#partner-opt-#{other.id}") |> Enum.count() == 1

    for {answered_by, content, expect} <- [
          {burrow.id, "It is at nine.", ""},
          {other.id, "Asking Helper. From Helper: the answer.", "from Helper · 9:41 AM"}
        ] do
      view = ready!(conn)
      c = turn!(view, "ct-#{System.unique_integer([:positive])}", "9:41 AM")

      {:ok, _} =
        Chat.post_message(%{
          space_id: c.space_id,
          participant_id: c.agent_participant_id,
          content_type: "text",
          content: content,
          metadata: %{"front_door" => %{"answered_by" => answered_by}}
        })

      _ = render(view)
      last = view |> doc() |> q("#voice-turns > .agent") |> Enum.to_list() |> List.last()
      assert LazyHTML.text(last) =~ content
      meta = last |> LazyHTML.query("[data-reply-from]") |> LazyHTML.text() |> String.trim()
      assert meta == expect
    end
  end

  test "every front-door chunk restarts the answer timer; another partner's does not",
       %{conn: conn} do
    Application.put_env(:platform, :voice_native_answer_timeout_ms, 150)
    on_exit(fn -> Application.delete_env(:platform, :voice_native_answer_timeout_ms) end)

    other = agent!("helper-#{System.unique_integer([:positive])}", "Helper")

    # No whole sentence in any chunk, so only the front-door rule can keep
    # the turn alive past 150 ms.
    view = ready!(conn)
    c = turn!(view)

    for n <- 1..6 do
      chunk(c, "c1", String.duplicate("still going ", n))
      _ = render(view)
      Process.sleep(70)
    end

    assert assigns(view).mic_state == :thinking
    refute has_element?(view, "#voice-failed")

    # Control: the same stream from a picked agent times out.
    view |> element("#partner-opt-#{other.id}") |> render_click()
    c = turn!(view, "ct-other")

    for n <- 1..6 do
      chunk(c, "c2", String.duplicate("still going ", n))
      _ = render(view)
      Process.sleep(70)
    end

    assert has_element?(view, "#voice-failed", "Didn't get an answer.")
  end

  # ── helpers ───────────────────────────────────────────────────────────

  defp ready!(conn) do
    {:ok, view, _html} = live(conn, ~p"/voice")
    hook(view, "voice_native_ready", %{"available" => true, "locale" => "en-US"})
    assert assigns(view).on_device?
    view
  end

  defp turn!(view, id \\ "ct-s", at \\ nil) do
    params = %{"text" => "tell me", "client_turn_id" => id}
    params = if at, do: Map.put(params, "at", at), else: params
    hook(view, "voice_native_turn", params)
    assert_reply(view, %{ok: true})
    assigns(view).native_conn
  end

  defp chunk(conn_state, chunk_id, text) do
    Platform.Chat.PubSub.broadcast(
      conn_state.space_id,
      {:agent_reply_chunk,
       %{
         space_id: conn_state.space_id,
         chunk_id: chunk_id,
         text: text,
         done: false,
         participant_id: conn_state.agent_participant_id
       }}
    )
  end

  defp hook(view, event, params), do: view |> element("#voice-area") |> render_hook(event, params)

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()
  defp q(doc, sel), do: LazyHTML.query(doc, sel)
  defp text(doc, sel), do: doc |> q(sel) |> LazyHTML.text() |> String.trim()

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: "Voice viewer #{n}",
      email: "voice_front_door_tab_#{n}@example.com",
      oidc_sub: "oidc-voice-front-door-tab-#{n}",
      # Past the AI disclosure (task 01a1934d): this file is not about it.
      preferences: %{Platform.Chat.AiDisclosure.preference_key() => "2026-01-01T00:00:00Z"}
    })
  end

  # The front door, with no voice runtime: the device path needs none.
  defp burrow! do
    from(a in Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(
      set: [slug: "meeting-assistant-old-#{System.unique_integer([:positive])}", status: "paused"]
    )

    agent!("meeting-assistant", "Burrow")
  end

  # The install's Burrow as `Platform.Agents.Burrow.get/0` resolves it: slug
  # burrow on an install-managed runtime, named like the front door.
  defp install_burrow! do
    agent = agent!("burrow", "Burrow")

    runtime =
      Repo.insert!(%Platform.Agents.AgentRuntime{
        owner_user_id: user!().id,
        runtime_id: "rt-install-burrow-#{System.unique_integer([:positive])}",
        agent_id: agent.id,
        managed_by: "install",
        harness: "codex"
      })

    agent |> Ecto.Changeset.change(runtime_id: runtime.id) |> Repo.update!()
  end

  defp agent!(slug, name) do
    %Agent{}
    |> Agent.changeset(%{slug: slug, name: name, status: "active", color: "orange"})
    |> Repo.insert!()
  end
end
