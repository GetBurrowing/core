defmodule PlatformWeb.VoiceLiveDesktopTest do
  @moduledoc """
  The Voice tab inside the Burrow Mac app (task 01a22e19 stage 2, design
  canvas 01a22e1c-2d74-7000-a24a-23522c8ce767): the hook reports the Mac
  bridge's state with `host: "macos"` and the tab draws ONE notice line
  under the partner name, with the mic hidden or aria-disabled per the
  inventory, and never takes the server path (`voice_start` replies
  `%{ok: false}` and `VoiceSession.start/3` is never reached).

  Also here: the `[VoiceLive] server voice start agent=<slug>` evidence line,
  logged for a browser's `voice_start` and never for the Mac's.

  Fixture names are generic.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  require Logger

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Repo
  alias PlatformWeb.Voice.DesktopNotice

  @suffix " You can still type to Burrow."

  # reason => {exact line, mic, button}
  @rows %{
    "mic_permission_denied" =>
      {"Burrow can't use the microphone." <> @suffix, :disabled, "Open System Settings"},
    "prepare_failed" => {"Couldn't get speech ready." <> @suffix, :disabled, "Retry"},
    "mic_restricted" => {"Microphone access is managed on this Mac." <> @suffix, :hidden, nil},
    "no_input_device" => {"No microphone found." <> @suffix, :disabled, nil},
    "os_too_old" => {"Voice needs macOS 26 or later on this Mac." <> @suffix, :hidden, nil},
    "bridge_missing" =>
      {"Voice isn't available in this version of the app." <> @suffix, :hidden, nil},
    # D1: the canvas is silent on these.
    "unavailable" => {"Voice isn't available on this Mac." <> @suffix, :hidden, nil},
    "locale_unsupported" => {"Voice isn't available on this Mac." <> @suffix, :hidden, nil},
    "something-new" => {"Voice isn't available on this Mac." <> @suffix, :hidden, nil}
  }

  # The built-in agents here answer only with model credentials present:
  # without them `Chat.dm_agent_candidates/3` drops them (task 01a23353).
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    Platform.AgentCapabilityFixtures.put_credentials!(tmp_dir, :present)
    # The front door answers by relaying, so it needs an agent to relay to.
    Platform.AgentCapabilityFixtures.ensure_presence!()
    Platform.AgentCapabilityFixtures.external_agent!()
    :ok
  end

  setup %{conn: conn} do
    viewer = user!()
    agent = burrow!()
    {:ok, conn: init_test_session(conn, current_user_id: viewer.id), viewer: viewer, agent: agent}
  end

  # ── the copy ──────────────────────────────────────────────────────────

  describe "DesktopNotice.line/2" do
    test "every down line ends with the typing suffix; the download line has none" do
      for reason <- DesktopNotice.reasons(), reason != :assets_missing do
        assert DesktopNotice.line(reason, "Ada") =~ ~r/\. You can still type to Ada\.$/,
               "#{reason} lacks the typing suffix"

        assert DesktopNotice.tier(reason) == :down
      end

      assert DesktopNotice.line(:assets_missing, "Ada") == "Getting speech ready on this Mac…"

      assert DesktopNotice.line(:assets_missing, "Ada", 42) ==
               "Getting speech ready on this Mac… 42%"

      assert DesktopNotice.tier(:assets_missing) == :progress
    end

    test "verbatim copy, and no suffix without a partner" do
      assert DesktopNotice.line(:mic_permission_denied, "Ada") ==
               "Burrow can't use the microphone. You can still type to Ada."

      assert DesktopNotice.line(:os_too_old, nil) == "Voice needs macOS 26 or later on this Mac."

      assert DesktopNotice.action(:mic_permission_denied) ==
               {:open_settings, "Open System Settings"}

      assert DesktopNotice.action(:prepare_failed) == {:retry, "Retry"}
      assert DesktopNotice.action(:os_too_old) == nil
    end

    test "client strings never become atoms" do
      assert DesktopNotice.reason("os_too_old") == :os_too_old
      assert DesktopNotice.reason("not-a-reason-#{System.unique_integer()}") == :unknown
      assert DesktopNotice.reason(nil) == :unknown
    end
  end

  # ── every row renders ─────────────────────────────────────────────────

  test "each reason renders its verbatim line, mark, button and mic rule", %{conn: conn} do
    for {reason, {line, mic, button}} <- @rows do
      {:ok, view, _html} = live(conn, ~p"/voice")
      ready_down(view, reason, initial: true)
      d = doc(view)

      assert text(d, "#voice-desktop-notice-text") == line, "#{reason}: wrong line"
      assert attr(d, "#voice-desktop-notice", "data-tier") == "down"
      assert count(d, "[data-role=voice-desktop-notice-mark].hero-x-circle.text-error") == 1
      assert count(d, "#voice-desktop-notice .border-l-4.border-error.font-semibold") == 1
      assert attr(d, "#voice-desktop-notice-text", "aria-live") == "polite"

      case button do
        nil ->
          assert count(d, "[data-role=voice-desktop-notice-action]") == 0, "#{reason}: button"

        label ->
          assert text(d, "[data-role=voice-desktop-notice-action]") == label
      end

      case mic do
        :hidden ->
          assert count(d, "#mic") == 0, "#{reason}: mic should be hidden"

        :disabled ->
          assert count(d, "#mic[aria-disabled=true]") == 1, "#{reason}: mic aria-disabled"
      end

      # What still works: the typing route the suffix names is on screen.
      assert count(d, "#voice-type-instead") == 1
      # Never the server path's controls or the listen line.
      assert count(d, "[data-role=voice-devices-caret]") == 0
      assert count(d, "#listen-line") == 0
      # No orange on any notice.
      refute d |> q("#voice-desktop-notice") |> LazyHTML.to_html() =~ "primary"
    end
  end

  test "the Open System Settings and Retry buttons carry the bridge actions", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/voice")
    ready_down(view, "mic_permission_denied")

    assert attr(doc(view), "[data-role=voice-desktop-notice-action]", "data-desktop-action") ==
             "open-settings"

    ready_down(view, "prepare_failed")

    assert attr(doc(view), "[data-role=voice-desktop-notice-action]", "data-desktop-action") ==
             "retry"
  end

  test "the first-use download: no mark, secondary, tabular percent, announced once", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/voice")
    ready_down(view, "assets_missing", initial: true)
    d = doc(view)
    assert attr(d, "#voice-desktop-notice", "data-tier") == "progress"
    assert text(d, "#voice-desktop-notice-text") == "Getting speech ready on this Mac…"
    assert count(d, "[data-role=voice-desktop-notice-mark]") == 0
    assert count(d, "#voice-desktop-notice .text-secondary.font-normal.text-sm") == 1
    assert count(d, "#mic[aria-disabled=true]") == 1

    hook(view, "voice_desktop_progress", %{"percent" => 42})
    d = doc(view)
    assert squish(text(d, "#voice-desktop-notice")) == "Getting speech ready on this Mac… 42%"
    assert attr(d, "[data-role=voice-desktop-notice-percent]", "aria-hidden") == "true"
    assert count(d, "[data-role=voice-desktop-notice-percent].tabular-nums") == 1
    # The live region never carries the percent.
    assert text(d, "#voice-desktop-notice-text") == "Getting speech ready on this Mac…"
  end

  test "a notice present on open is polite; a change while open is assertive", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/voice")
    ready_down(view, "no_input_device", initial: true)
    assert attr(doc(view), "#voice-desktop-notice-text", "aria-live") == "polite"

    ready_down(view, "mic_permission_denied")
    assert attr(doc(view), "#voice-desktop-notice-text", "aria-live") == "assertive"
  end

  test "a grant clears the line; the iPhone's permission card never shows", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/voice")

    hook(view, "voice_native_ready", %{
      "available" => true,
      "host" => "macos",
      "initial" => true,
      "locale" => "en-US"
    })

    hook(view, "voice_native_permission", %{
      "mic" => "denied",
      "host" => "macos",
      "initial" => true
    })

    d = doc(view)
    assert text(d, "#voice-desktop-notice-text") == "Burrow can't use the microphone." <> @suffix
    assert count(d, "#voice-permission") == 0
    assert count(d, "#mic[aria-disabled=true]") == 1

    # The window regains focus after a grant: the hook re-announces ready.
    hook(view, "voice_native_ready", %{"available" => true, "host" => "macos"})
    d = doc(view)
    assert text(d, "#voice-desktop-notice-text") == ""
    assert attr(d, "#voice-desktop-notice", "class") =~ "hidden"
    assert count(d, "#mic") == 1
    assert count(d, "#mic[aria-disabled]") == 0
    assert assigns(view).on_device?
  end

  test "outside the Mac app nothing renders, and iOS's unavailable shape is unchanged",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/voice")
    assert count(doc(view), "#voice-desktop-notice") == 0

    # The iPhone shape (no host): no notice, today's LiveKit tab.
    hook(view, "voice_native_ready", %{"available" => false, "reason" => "os_too_old"})
    d = doc(view)
    assert count(d, "#voice-desktop-notice") == 0
    assert count(d, "#mic") == 1
    assert count(d, "#mic[aria-disabled]") == 0
    assert count(d, "#listen-line") == 1
    refute assigns(view).desktop?
  end

  # ── never the server path ─────────────────────────────────────────────

  describe "voice_start" do
    setup do
      livekit_stub!()
      # The test env logs at :warning; the evidence line is :info. Without
      # this both log assertions would read an empty log.
      Logger.put_module_level(PlatformWeb.VoiceLive, :info)
      on_exit(fn -> Logger.delete_module_level(PlatformWeb.VoiceLive) end)
      :ok
    end

    test "desktop never starts a server session", %{conn: conn} do
      for reason <- Map.keys(@rows) do
        {:ok, view, _html} = live(conn, ~p"/voice")
        ready_down(view, reason)

        log =
          capture_log([level: :info], fn ->
            hook(view, "voice_start")
            assert_reply(view, %{ok: false})
          end)

        refute log =~ "[VoiceLive] server voice start"
        assert assigns(view).session == nil
        assert twirp() == [], "#{reason}: a LiveKit call was made"
      end
    end

    test "a ready Mac (on device) never starts a server session either", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/voice")
      hook(view, "voice_native_ready", %{"available" => true, "host" => "macos"})
      hook(view, "voice_start")
      assert_reply(view, %{ok: false})
      assert assigns(view).session == nil
      assert twirp() == []
    end

    test "a browser's voice_start logs the server voice start line", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/voice")

      log =
        capture_log([level: :info], fn ->
          hook(view, "voice_start")
          assert_reply(view, %{ok: true})
        end)

      assert log =~ "[VoiceLive] server voice start agent=meeting-assistant"
    end
  end

  # ── helpers ───────────────────────────────────────────────────────────

  defp ready_down(view, reason, opts \\ []) do
    params = %{"available" => false, "reason" => reason, "host" => "macos"}
    params = if opts[:initial], do: Map.put(params, "initial", true), else: params
    hook(view, "voice_native_ready", params)
  end

  defp livekit_stub! do
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    {:ok, _} = Application.ensure_all_started(:req)
    Application.put_env(:platform, :livekit_req_client, Req.new(plug: {Req.Test, :voice_desktop}))
    test_pid = self()

    Req.Test.stub(:voice_desktop, fn conn ->
      send(test_pid, {:twirp, conn.request_path})
      Req.Test.json(conn, %{})
    end)

    on_exit(fn ->
      Application.put_env(:platform, :livekit, original)
      Application.delete_env(:platform, :livekit_req_client)
    end)
  end

  defp twirp(acc \\ []) do
    receive do
      {:twirp, path} -> twirp([path | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp hook(view, event, params \\ %{}),
    do: view |> element("#voice-area") |> render_hook(event, params)

  defp socket(view), do: :sys.get_state(view.pid).socket
  defp assigns(view), do: socket(view).assigns

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()
  defp q(doc, sel), do: LazyHTML.query(doc, sel)
  defp count(doc, sel), do: doc |> q(sel) |> Enum.count()
  defp text(doc, sel), do: doc |> q(sel) |> LazyHTML.text() |> String.trim()
  defp attr(doc, sel, name), do: doc |> q(sel) |> LazyHTML.attribute(name) |> List.first()
  defp squish(s), do: s |> String.split() |> Enum.join(" ")

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: "Voice viewer #{n}",
      email: "voice_desktop_#{n}@example.com",
      oidc_sub: "oidc-voice-desktop-#{n}",
      # Past the AI disclosure (task 01a1934d): this file is not about it.
      preferences: %{Platform.Chat.AiDisclosure.preference_key() => "2026-01-01T00:00:00Z"}
    })
  end

  # The default partner, reachable (a voice runtime registered) so the
  # browser's voice_start takes the server path.
  defp burrow! do
    from(a in Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(
      set: [slug: "meeting-assistant-old-#{System.unique_integer([:positive])}", status: "paused"]
    )

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "meeting-assistant",
        name: "Burrow",
        status: "active",
        color: "orange"
      })
      |> Repo.insert!()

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
