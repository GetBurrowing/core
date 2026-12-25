defmodule PlatformWeb.VoiceLiveCapabilityStatesTest do
  @moduledoc """
  The Voice tab before anyone speaks (task 01a23353 stage 4, design canvas
  01a2616b-a849-7000-b964-34012e473dd1): the tab checks who can answer
  AFTER connect, and only a partner that can answer turns gets a greeting
  and a live mic.

    * V1 checking, V1x check failed or too slow;
    * V2 none can answer, admin; V3 none can answer, member;
    * V4 the chosen partner's runtime is offline;
    * V0 the partner can answer (control).

  This file runs the availability check on its real asynchronous path
  (`:voice_availability_mode` `:async`) and waits for it with
  `render_async/1`. Fixtures come from `Platform.AgentCapabilityFixtures`.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentCapabilityFixtures

  alias Platform.Accounts.User
  alias Platform.Meetings.AgentCapabilities
  alias Platform.Repo
  alias Platform.Tenancy

  @moduletag :tmp_dir

  @greeting "Hold the mic and just talk"

  defmodule FailingCheck do
    def partners(_user), do: raise("check failed")
    def default_partner(_user), do: nil
  end

  defmodule SlowCheck do
    def partners(user) do
      Process.sleep(300)
      Platform.Meetings.VoiceSession.partners(user)
    end

    def default_partner(user), do: Platform.Meetings.VoiceSession.default_partner(user)
  end

  setup %{tmp_dir: tmp_dir} do
    keys = [:voice_availability_mode, :voice_availability_module]
    previous = Map.new(keys, &{&1, Application.fetch_env(:platform, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    Application.put_env(:platform, :voice_availability_mode, :async)
    Application.delete_env(:platform, :voice_availability_module)

    ensure_presence!()
    put_credentials!(tmp_dir, :absent)
    sender_agent!()
    front_door_agent!()
    :ok
  end

  # ── V2 / V3: nobody can answer ─────────────────────────────────────────

  test "none can answer, admin sees Connect your AI and no mic, no greeting", %{conn: conn} do
    admin = user!("admin")
    view = open!(conn, admin)

    assert text(view, "[data-role=voice-state-heading]") == "No agent can talk yet"
    assert text(view, "[data-role=voice-state-body]") == "Connect an AI and Voice will work here."

    assert has_element?(
             view,
             ~s(a[data-role="voice-connect-ai"][href="/setup/connect-ai"]),
             "Connect your AI"
           )

    assert ring(view) == "info"
    no_mic_no_greeting!(view)
    tab_still_there!(view)
  end

  test "none can answer, member sees your-admin copy and no button", %{conn: conn} do
    user!("admin", name: "Ada Admin")
    member = user!("member")
    admin_name = Tenancy.root_admin_name()
    assert is_binary(admin_name)

    view = open!(conn, member)

    assert text(view, "[data-role=voice-state-heading]") == "No agent can talk yet"

    assert text(view, "[data-role=voice-state-body]") ==
             "Your admin, #{admin_name}, can set this up. Voice will work here once they connect an AI."

    refute has_element?(view, "[data-role=voice-connect-ai]")
    refute has_element?(view, "[data-role=voice-try-again]")
    assert ring(view) == "info"
    no_mic_no_greeting!(view)
    tab_still_there!(view)
  end

  test "runtime-less partner is never chosen", %{conn: conn} do
    # Only the sender agent and a front door with nobody to relay to exist:
    # neither may be offered as the one to talk to.
    view = open!(conn, user!("member"))

    refute render(view) =~ @greeting
    assert text(view, "[data-role=voice-state-heading]") == "No agent can talk yet"
    assert :sys.get_state(view.pid).socket.assigns.partner == nil
    no_mic_no_greeting!(view)
  end

  # ── V4: the partner is unreachable ─────────────────────────────────────

  test "unreachable partner shows its own copy and an aria-disabled mic", %{conn: conn} do
    # Ada can answer and her mic works on the web path; the front door
    # ("Burrow") relays to her but has no voice worker, so Ada is the way out.
    external_agent!(name: "Ada")
    away = external_agent!(name: "Bram", online: false)

    view = open!(conn, user!("member"))
    view |> element("#partner-opt-#{away.id}") |> render_click()

    assert text(view, "[data-role=voice-state-heading]") == "Bram isn't reachable right now"

    assert text(view, "[data-role=voice-state-body]") ==
             "Voice will come back here when Bram is reachable."

    assert has_element?(view, ~s(#mic[aria-disabled="true"]))
    refute has_element?(view, "#mic[disabled]")

    assert has_element?(
             view,
             ~s(#mic[aria-label="Microphone, unavailable: Bram isn't reachable"])
           )

    refute has_element?(view, "#mic.bg-primary")
    assert text(view, "[data-role=voice-mic-unavailable-label]") == "Unavailable"
    assert ring(view) == "warning"
    assert has_element?(view, "[data-role=voice-try-again]", "Try again")
    assert has_element?(view, "[data-role=voice-talk-to-other]", "Talk to Ada")
    refute render(view) =~ @greeting
    no_error_colour!(view)
    tab_still_there!(view)

    view |> element("[data-role=voice-talk-to-other]") |> render_click()

    assert :sys.get_state(view.pid).socket.assigns.partner.agent.name == "Ada"
    refute has_element?(view, "[data-role=voice-state-heading]")
    assert has_element?(view, "#mic")
    refute has_element?(view, ~s(#mic[aria-disabled="true"]))
  end

  # ── V1 / V1x ───────────────────────────────────────────────────────────

  test "while checking, a status line shows and there is no mic and no greeting", %{conn: conn} do
    external_agent!(name: "Ada")
    Application.put_env(:platform, :voice_availability_module, SlowCheck)

    {:ok, view, _html} = conn |> login(user!("member")) |> live(~p"/voice")

    assert text(view, "[data-role=voice-status]") == "Checking who can talk…"
    assert ring(view) == "base-content"
    no_mic_no_greeting!(view)

    render_async(view, 2_000)
    refute has_element?(view, "[data-role=voice-status]")
  end

  test "check failure shows Couldn't check who can talk", %{conn: conn} do
    external_agent!(name: "Ada")
    pause_front_door!()
    Application.put_env(:platform, :voice_availability_module, FailingCheck)

    view = open!(conn, user!("member"))

    assert text(view, "[data-role=voice-state-heading]") == "Couldn't check who can talk"

    assert text(view, "[data-role=voice-state-body]") ==
             "Voice can't tell yet whether an agent is available."

    assert has_element?(view, "[data-role=voice-try-again]", "Try again")
    assert ring(view) == "base-content"
    no_mic_no_greeting!(view)

    # Try again goes back to checking, and recovers once the check works.
    Application.delete_env(:platform, :voice_availability_module)
    view |> element("[data-role=voice-try-again]") |> render_click()
    render_async(view, 2_000)

    refute has_element?(view, "[data-role=voice-state-heading]")
    assert render(view) =~ @greeting
  end

  # ── V0: the control ────────────────────────────────────────────────────

  test "talking agent shows the greeting and a live mic", %{conn: conn} do
    external_agent!(name: "Ada")
    pause_front_door!()

    view = open!(conn, user!("member"))

    assert render(view) =~ @greeting
    assert has_element?(view, "#mic")
    refute has_element?(view, ~s(#mic[aria-disabled="true"]))
    refute has_element?(view, "[data-role=voice-state-heading]")
    assert ring(view) == "primary"
    tab_still_there!(view)
  end

  # ── review round 1 (task 01a23353 stage 5) ─────────────────────────────

  test "after Connect your AI, a never-connected Burrow gives member V3 and admin V2",
       %{conn: conn} do
    admin = user!("admin")
    member = user!("member")

    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "test-host-token")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    # What choosing a harness on Connect your AI does: the install's Burrow,
    # with an install-managed runtime that has not started yet.
    {:ok, burrow} = Platform.Agents.Burrow.ensure(admin.id, "codex")
    assert AgentCapabilities.can_answer_turns(burrow) == {:error, :not_connected}

    member_view = open!(conn, member)
    assert text(member_view, "[data-role=voice-state-heading]") == "No agent can talk yet"
    refute has_element?(member_view, "[data-role=voice-connect-ai]")
    assert ring(member_view) == "info"

    admin_view = open!(build_conn(), admin)
    assert text(admin_view, "[data-role=voice-state-heading]") == "No agent can talk yet"
    assert has_element?(admin_view, "[data-role=voice-connect-ai]")
    assert ring(admin_view) == "info"
  end

  test "the front door with no voice worker is never V0 with a disabled mic or a red line",
       %{conn: conn} do
    # The front door relays to Ada (so it can answer TEXT turns), but on the
    # web path its mic would go through Meetings.voice_reachable?/1, which
    # has no runtime for it.
    external_agent!(name: "Ada")
    front_door = front_door_agent!()

    assert {:error, :no_runtime} = Platform.Meetings.voice_reachable?(front_door)

    view = open!(conn, user!("member"))

    refute has_element?(view, "#mic[disabled]")
    refute has_element?(view, "#voice-area .text-error")
    refute render(view) =~ @greeting
    assert text(view, "[data-role=voice-state-heading]") == "Burrow isn't reachable right now"
    assert has_element?(view, "[data-role=voice-talk-to-other]", "Talk to Ada")

    view |> element("[data-role=voice-talk-to-other]") |> render_click()
    assert has_element?(view, "#mic")
    refute has_element?(view, "#mic[disabled]")
    refute has_element?(view, "#voice-area .text-error")
  end

  test "the live region carries the checking text on the first render", %{conn: conn} do
    external_agent!(name: "Ada")
    Application.put_env(:platform, :voice_availability_module, SlowCheck)

    {:ok, view, html} = conn |> login(user!("member")) |> live(~p"/voice")

    live_text =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-role=voice-state-live]")
      |> LazyHTML.text()

    assert live_text =~ "Checking who can talk…"

    render_async(view, 2_000)
  end

  test "the ring does not move: the Unavailable line's space is held in every state",
       %{conn: conn} do
    view = open!(conn, user!("member"))

    assert has_element?(view, "[data-role=voice-mic-unavailable-label].invisible")
  end

  # ── review round 2 (task 01a23353 stage 5) ─────────────────────────────

  test "moving from one unreachable partner to another announces the new one", %{conn: conn} do
    external_agent!(name: "Ada")
    bram = external_agent!(name: "Bram", online: false)

    # The front door has no voice worker on the web path: V4 for Burrow.
    view = open!(conn, user!("member"))
    assert text(view, "[data-role=voice-state-heading]") == "Burrow isn't reachable right now"
    assert text(view, "[data-role=voice-state-live]") =~ "Burrow isn't reachable right now"

    view |> element("#partner-opt-#{bram.id}") |> render_click()

    assert text(view, "[data-role=voice-state-heading]") == "Bram isn't reachable right now"
    live = text(view, "[data-role=voice-state-live]")
    assert live =~ "Bram isn't reachable right now"
    refute live =~ "Burrow"
  end

  test "every state announces its text in one polite live region", %{conn: conn} do
    view = open!(conn, user!("member"))

    assert [_one] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[data-role=voice-state-live][aria-live=polite]")
             |> Enum.to_list()

    assert text(view, "[data-role=voice-state-live]") =~ "No agent can talk yet"
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp open!(conn, user) do
    {:ok, view, _html} = conn |> login(user) |> live(~p"/voice")
    render_async(view, 2_000)
    view
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp pause_front_door! do
    import Ecto.Query, only: [from: 2]

    from(a in Platform.Agents.Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(set: [status: "paused"])
  end

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp ring(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-role=voice-ring]")
    |> LazyHTML.attribute("data-ring")
    |> List.first()
  end

  defp no_mic_no_greeting!(view) do
    refute has_element?(view, "#mic")
    refute render(view) =~ @greeting
    no_error_colour!(view)
  end

  # No `error` colour anywhere in the state area: red stays for a failed turn.
  defp no_error_colour!(view) do
    html =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#voice-area")
      |> LazyHTML.to_html()

    refute html =~ ~r/\b(text|bg|border|ring)-error\b/
  end

  defp tab_still_there!(view), do: assert(has_element?(view, ~s(a[href="/voice"])))

  defp user!(role, opts \\ []) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        name: Keyword.get(opts, :name, "Voice #{role} #{n}"),
        email: "voice-states-#{role}-#{n}@example.com",
        oidc_sub: "oidc-voice-states-#{role}-#{n}",
        preferences: %{Platform.Chat.AiDisclosure.preference_key() => "2026-01-01T00:00:00Z"}
      })

    root = Tenancy.get_org_by_slug!(Tenancy.root_org_slug())

    %Tenancy.OrgMembership{}
    |> Tenancy.OrgMembership.changeset(%{user_id: user.id, org_id: root.id, role: role})
    |> Repo.insert!()

    user
  end
end
