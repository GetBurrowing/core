defmodule PlatformWeb.MeetingBarLiveTest do
  @moduledoc """
  The in-call strip (task 01a1e82a stage 1; restyled to direction canvas
  01a2baa1 by task 01a2ba9f stage 2). Renders the LiveComponent directly and reads the markup with
  LazyHTML; the shell-level placement and per-page visibility live in
  `PlatformWeb.ShellLiveTest`.
  """
  use PlatformWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias PlatformWeb.MeetingBarLive

  @meeting_assigns %{
    meeting_active: true,
    meeting_space_id: "space-123",
    meeting_space_name: "Weekly sync",
    meeting_space_slug: "weekly-sync",
    meeting_slug: "weekly-sync-2026-11-17",
    meeting_call_kind: :meeting,
    meeting_started_at: ~U[2026-04-14 08:00:00Z],
    in_call_room: false,
    meeting_roster: [
      %{id: "p1", name: "Riley Park", initials: "RP"},
      %{id: "p2", name: "Sam", initials: "S"}
    ],
    meeting_here_count: 2,
    # A strip whose page has reported the microphone (stage 3: before any
    # report it says "Microphone status unavailable").
    mic_on: true,
    id: "meeting-bar"
  }

  defp doc(assigns),
    do: assigns |> then(&render_component(MeetingBarLive, &1)) |> LazyHTML.from_fragment()

  defp q(doc, selector), do: LazyHTML.query(doc, selector)
  defp present?(doc, selector), do: Enum.count(q(doc, selector)) > 0
  defp text(doc, selector), do: doc |> q(selector) |> LazyHTML.text() |> String.trim()

  defp attr(doc, selector, name) do
    case doc |> q(selector) |> LazyHTML.attribute(name) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp classes(doc, selector), do: (attr(doc, selector, "class") || "") |> String.split()

  describe "visibility" do
    test "renders the bar when a meeting is active outside the call room" do
      assert present?(doc(@meeting_assigns), "#meeting-top-bar")
    end

    test "renders nothing in the call room" do
      d = doc(Map.put(@meeting_assigns, :in_call_room, true))

      refute present?(d, "#meeting-top-bar")
      refute present?(d, "[data-bar-mic]")
    end

    test "renders nothing with no active meeting" do
      refute present?(doc(Map.put(@meeting_assigns, :meeting_active, false)), "#meeting-top-bar")
    end
  end

  describe "the first line follows data-lost (task 01a2ba9f stage 4, Moore)" do
    test "connected: In call shows, its Disconnected twin waits for data-lost" do
      d = doc(@meeting_assigns)

      assert text(d, "[data-role=meeting-title] [data-role=meeting-conn-title]") == "In call"
      assert "group-data-[lost=true]:hidden" in classes(d, "[data-role=meeting-conn-title]")

      assert text(d, "[data-role=meeting-title] [data-role=meeting-lost-title]") ==
               "Disconnected"

      lost = classes(d, "[data-role=meeting-lost-title]")
      assert "hidden" in lost
      assert "group-data-[lost=true]:inline" in lost
      # The switch is the strip's own `group`, the element data-lost lands on.
      assert "group" in classes(d, "#meeting-top-bar")
    end

    test "a strip already reporting a state has one title and no twin" do
      d = doc(Map.put(@meeting_assigns, :conn, "unknown"))

      assert text(d, "[data-role=meeting-conn-title]") == "Call status unavailable"
      refute "group-data-[lost=true]:hidden" in classes(d, "[data-role=meeting-conn-title]")
      refute present?(d, "[data-role=meeting-lost-title]")
    end
  end

  describe "strip markup (task 01a2ba9f stage 2)" do
    test "says the call and the microphone in words, then Return, Mute, Leave" do
      d = doc(@meeting_assigns)
      bar = text(d, "#meeting-top-bar") |> String.replace(~r/\s+/, " ")

      # The reconnecting / lost spans and Rejoin are in the markup but hidden
      # while connected; see "reconnecting and lost" below.
      assert bar =~
               ~r/^In call Disconnected · Weekly sync · Microphone on 0:00 (Reconnecting… 0:00 Disconnected · Reconnection available )?RP S 2 here Return to call Mute Cam off (Reconnect )?Leave$/

      # "Disconnected" is the hidden twin for the reconnect contract's
      # data-lost (stage 4); see "the first line follows data-lost".
      assert text(d, "[data-role=meeting-title]") |> String.replace(~r/\s+/, " ") ==
               "In call Disconnected · Weekly sync"

      assert text(d, "[data-role=meeting-name]") == "Weekly sync"

      assert text(d, "[data-role=meeting-mic-state]") == "Microphone on"
      assert text(d, "[data-role=meeting-return]") == "Return to call"
      assert text(d, "[data-bar-mic]") == "Mute"
      assert text(d, "[data-bar-leave]") == "Leave"
    end

    test "a base-100 surface with base-content text, info dot, primary Return, error Leave" do
      d = doc(@meeting_assigns)
      cls = classes(d, "#meeting-top-bar")

      assert "bg-base-100" in cls
      assert "text-base-content" in cls
      assert "border-edge" in cls
      refute Enum.any?(cls, &String.contains?(&1, "success"))
      assert "bg-info" in classes(d, "[data-role=meeting-status] [aria-hidden=true].rounded-full")
      assert "bg-primary" in classes(d, "[data-role=meeting-return]")
      assert "text-primary-content" in classes(d, "[data-role=meeting-return]")
      assert "bg-error" in classes(d, "[data-bar-leave]")
      assert "text-error-content" in classes(d, "[data-bar-leave]")
      # Field-radius buttons.
      for sel <- ["[data-role=meeting-return]", "[data-bar-mic]", "[data-bar-leave]"],
          do: assert("rounded-field" in classes(d, sel))
    end

    test "is in flow, never fixed over the page" do
      d = doc(@meeting_assigns)
      cls = classes(d, "#meeting-top-bar")

      refute "fixed" in cls
      refute "absolute" in cls
      refute Enum.any?(cls, &String.starts_with?(&1, "bottom-"))
      refute present?(d, "#meeting-mini-bar")
    end

    test "starts connected and protects data-state from server patches" do
      d = doc(@meeting_assigns)

      assert attr(d, "#meeting-top-bar", "data-state") == "connected"
      assert attr(d, "#meeting-top-bar", "phx-mounted") =~ "ignore_attrs"
      assert attr(d, "#meeting-top-bar", "phx-mounted") =~ "data-state"
      assert attr(d, "#meeting-top-bar", "phx-mounted") =~ "data-lost"
    end

    # Task 01a1e82a stage 2: meeting_presence.js sets data-state=reconnecting
    # (and data-lost=true after 30s); these variants and slots are what it
    # repaints. Leave no longer needs a lost-only phone copy: it is always
    # there.
    test "reconnecting and lost: the clock gives way and Reconnect appears" do
      d = doc(@meeting_assigns)

      assert attr(d, "#meeting-top-bar [data-timer]", "class") =~
               "group-data-[state=reconnecting]:hidden"

      status = "#meeting-top-bar [data-role=meeting-conn-status]"
      assert attr(d, status, "class") =~ "group-data-[state=reconnecting]:inline"
      assert text(d, status) |> String.replace(~r/\s+/, " ") =~ "Reconnecting… 0:00"

      assert text(d, status) |> String.replace(~r/\s+/, " ") =~
               "Disconnected · Reconnection available"

      assert present?(d, "#{status} [data-conn-timer]")

      assert text(d, "#meeting-top-bar [data-bar-rejoin]") == "Reconnect"
      assert present?(d, ".group-data-\\[lost\\=true\\]\\:contents > [data-bar-rejoin]")
      refute present?(d, "[data-meeting-leave-sheet]")
      assert attr(d, "#meeting-top-bar", "class") =~ "data-[state=reconnecting]:bg-warning"
    end

    test "keeps the MeetingBar hook, timer and started-at contract" do
      d = doc(@meeting_assigns)

      assert attr(d, "#meeting-top-bar", "phx-hook") == "MeetingBar"
      assert attr(d, "#meeting-top-bar", "data-started-at") == "2026-04-14T08:00:00Z"
      assert Enum.count(q(d, "#meeting-top-bar [data-timer]")) == 1
    end

    test "shows up to the roster's faces at lg, and none with an empty roster" do
      d = doc(@meeting_assigns)
      assert Enum.count(q(d, "[data-role=meeting-faces] > span")) == 2

      empty = doc(%{@meeting_assigns | meeting_roster: [], meeting_here_count: 0})
      refute present?(empty, "[data-role=meeting-faces]")
      refute present?(empty, "[data-role=meeting-here]")
    end
  end

  # The phone strip (below `sm`) is where a person who started a call by
  # accident has to be able to leave it and see the mic is live.
  describe "every width" do
    # A control is phone-visible when neither it nor any ancestor inside the
    # bar carries a bare `hidden` (the `hidden sm:…` pattern).
    defp phone_visible?(d, selector) do
      chain =
        d
        |> q("#meeting-top-bar, #meeting-top-bar *")
        |> Enum.filter(fn node ->
          Enum.count(LazyHTML.query(node, selector)) > 0 or
            Enum.count(LazyHTML.filter(node, selector)) > 0
        end)

      present?(d, selector) and
        Enum.all?(chain, fn node ->
          own = node |> LazyHTML.attribute("class") |> List.first("") |> String.split()
          "hidden" not in own
        end)
    end

    test "Leave, Mute and Return are outside any sm-only wrapper" do
      d = doc(@meeting_assigns)

      for sel <- ["[data-bar-leave]", "[data-bar-mic]", "[data-role=meeting-return]"] do
        assert phone_visible?(d, sel), "#{sel} is hidden below sm"
      end

      # The mic state is words on the phone too.
      assert phone_visible?(d, "[data-role=meeting-mic-state]")
      # Leave is direct: one tap, its own server event, no sheet.
      assert attr(d, "[data-bar-leave]", "phx-click") == "leave_meeting"
      refute present?(d, "[data-bar-leave][data-meeting-leave-sheet]")
    end

    test "the phone strip gets no device control and no camera" do
      d = doc(@meeting_assigns)

      refute phone_visible?(d, "[data-bar-mic-devices]")
      refute phone_visible?(d, "[data-bar-camera]")
      refute present?(d, "[data-role=meeting-strip-link]")
    end

    test "every action is at least 44px tall to tap and never truncates" do
      d = doc(Map.put(@meeting_assigns, :meeting_can_end, true))

      for sel <- [
            "[data-role=meeting-return]",
            "[data-bar-mic]",
            "[data-bar-leave]",
            "[data-bar-end-ask]"
          ] do
        cls = classes(d, sel)
        assert "min-h-11" in cls, "#{sel} is under 44px"
        assert "whitespace-nowrap" in cls
        refute "truncate" in cls
      end

      assert "flex-wrap" in classes(d, "[data-role=meeting-actions]")
    end

    test "a 70-character name clamps to two lines at every width, keeping the full name" do
      name = String.duplicate("Quarterly planning and roadmap ", 3) |> String.slice(0, 70)
      assert String.length(name) == 70
      d = doc(%{@meeting_assigns | meeting_space_name: name})

      assert attr(d, "[data-role=meeting-title]", "title") == name
      assert attr(d, "[data-role=meeting-return]", "aria-label") == "Return to call: " <> name
      assert text(d, "[data-role=meeting-name]") == name
      assert "line-clamp-2" in classes(d, "[data-role=meeting-title]")
      # One line from sm cut the name to "In call ·…" beside the actions at
      # 768 (task 01a2ba9f stage 4 review).
      refute Enum.any?(classes(d, "[data-role=meeting-title]"), &(&1 =~ ~r/^\w+:line-clamp/))
    end

    # At 768 the status took `flex-1`'s zero basis, so the actions kept their
    # row and squeezed the name out. Its content basis (`sm:grow`) sends the
    # actions to their own row first; xl brings the zero basis back so a
    # desktop strip stays one row.
    test "the status wraps the actions below it before it is squeezed" do
      d = doc(@meeting_assigns)
      status = classes(d, "[data-role=meeting-status]")

      assert "sm:grow" in status
      refute "sm:flex-1" in status
      refute "flex-1" in status
      assert "xl:basis-0" in status

      assert "flex-wrap" in classes(d, "#meeting-top-bar") or
               "sm:flex-wrap" in classes(d, "#meeting-top-bar")
    end
  end

  describe "microphone copy" do
    defp mic(assigns), do: assigns |> doc() |> text("[data-role=meeting-mic-state]")

    test "on, off" do
      assert mic(@meeting_assigns) == "Microphone on"
      assert mic(Map.put(@meeting_assigns, :mic_on, false)) == "Microphone off"
    end

    test "a native toggle the call has not confirmed is unavailable, never on" do
      for mic_on <- [true, false] do
        assigns =
          Map.merge(@meeting_assigns, %{
            native: %{mic: true, camera: false, active_speakers: true},
            mic_on: mic_on,
            mic_pending: true
          })

        assert mic(assigns) == "Microphone status unavailable"
        assert attr(doc(assigns), "[data-role=meeting-mic-state]", "data-mic") == "unknown"
      end
    end

    test "a native call the page cannot read has no Mute and claims nothing" do
      assigns =
        Map.merge(@meeting_assigns, %{
          native: %{mic: false, camera: false, active_speakers: true},
          mic_on: false
        })

      assert mic(assigns) == "Microphone status unavailable"
      refute present?(doc(assigns), "[data-bar-mic]")
    end

    test "a confirmed native mic reads as itself" do
      native = %{native: %{mic: true, camera: false, active_speakers: true}}
      assert mic(Map.merge(@meeting_assigns, native)) == "Microphone on"
      assert mic(Map.merge(@meeting_assigns, Map.put(native, :mic_on, false))) == "Microphone off"
    end

    test "the mic line is announced politely" do
      d = doc(@meeting_assigns)
      assert attr(d, "[data-role=meeting-mic-state]", "role") == "status"
      assert attr(d, "[data-role=meeting-mic-state]", "aria-live") == "polite"
    end
  end

  # Task 01a2ba9f stage 1: the target follows the call KIND. Both links (the
  # phone strip and desktop "Return to call") carry the same href.
  # Task 01a2ba9f stage 3 (direction canvas 01a2baa1, node `body`): the
  # strip says only what the page can see. The island's reports and the
  # shell's View call / ended paths are driven end to end in
  # `PlatformWeb.ShellLiveTest`; this pins the markup per state.
  describe "when the call ends or drops (task 01a2ba9f stage 3)" do
    defp squish(doc, selector), do: text(doc, selector) |> String.replace(~r/\s+/, " ")

    test "a fresh strip claims no microphone until one is reported" do
      d = doc(Map.delete(@meeting_assigns, :mic_on))

      assert text(d, "[data-role=meeting-mic-state]") == "Microphone status unavailable"
      assert attr(d, "[data-role=meeting-mic-state]", "data-mic") == "unknown"
      refute squish(d, "#meeting-top-bar") =~ "Microphone on"
      # Mute keeps its place but cannot act on a microphone nobody reported.
      assert present?(d, "[data-bar-mic][disabled]")
      assert text(d, "[data-bar-mic]") == "Mute"
    end

    test "connected is the default, and the strip carries its state" do
      d = doc(@meeting_assigns)

      assert attr(d, "#meeting-top-bar", "data-conn") == "connected"
      assert squish(d, "[data-role=meeting-conn-title]") == "In call"
      assert squish(d, "[data-role=meeting-name]") == "Weekly sync"
      refute present?(d, "[data-role=meeting-view-call]")
      refute present?(d, "[data-role=meeting-close]")
    end

    test "unknown: call and microphone unavailable, View call and Leave, never Microphone on" do
      d = doc(Map.put(@meeting_assigns, :conn, "unknown"))

      assert squish(d, "[data-role=meeting-title]") =~ "Call status unavailable · Weekly sync"
      assert text(d, "[data-role=meeting-mic-state]") == "Microphone status unavailable"
      refute squish(d, "#meeting-top-bar") =~ "Microphone on"
      assert text(d, "[data-role=meeting-view-call]") == "View call"
      assert attr(d, "[data-role=meeting-view-call]", "phx-click") == "view_call"
      assert text(d, "#meeting-top-bar [data-bar-leave]") == "Leave"
      refute present?(d, "[data-role=meeting-return]")
      refute present?(d, "[data-bar-mic]")
      refute present?(d, "[data-bar-end-ask]")
      # Status is the info token; the dot is still (no pulse) here.
      dot = classes(d, "[data-role=meeting-title] ~ span, p > span[aria-hidden=true]")
      assert "bg-info" in dot
      refute "motion-safe:animate-pulse" in dot
    end

    test "lost: Disconnected, Reconnection available, Reconnect and Leave, on warning" do
      d = doc(Map.merge(@meeting_assigns, %{conn: "lost", reconnect: true}))

      assert squish(d, "[data-role=meeting-title]") =~ "Disconnected · Weekly sync"
      assert text(d, "[data-role=meeting-reconnect-state]") == "Reconnection available"
      assert text(d, "[data-role=meeting-reconnect]") == "Reconnect"
      assert present?(d, "[data-role=meeting-reconnect][data-bar-rejoin]")
      assert text(d, "#meeting-top-bar [data-bar-leave]") == "Leave"
      refute present?(d, "[data-role=meeting-return]")
      refute present?(d, "[data-bar-mic]")
      assert text(d, "[data-role=meeting-mic-state]") == "Microphone status unavailable"

      bar = classes(d, "#meeting-top-bar")
      assert "data-[conn=lost]:bg-warning" in bar
      assert "data-[conn=lost]:text-warning-content" in bar
    end

    test "lost while offline says reconnecting is unavailable and offers only Leave" do
      d = doc(Map.merge(@meeting_assigns, %{conn: "lost", reconnect: false}))

      assert text(d, "[data-role=meeting-reconnect-state]") ==
               "Reconnection unavailable while offline"

      refute present?(d, "[data-role=meeting-reconnect]")
      assert present?(d, "#meeting-top-bar [data-bar-leave]")
    end

    test "unavailable: Call unavailable with Close, never a dead end" do
      d = doc(Map.put(@meeting_assigns, :conn, "unavailable"))

      assert squish(d, "[data-role=meeting-title]") =~ "Call unavailable · Weekly sync"
      assert text(d, "[data-role=meeting-close]") == "Close"
      assert attr(d, "[data-role=meeting-close]", "phx-click") == "dismiss_unavailable"
      refute present?(d, "[data-role=meeting-mic-state]")
      refute present?(d, "[data-role=meeting-view-call]")
      refute present?(d, "[data-bar-leave]")
      refute present?(d, "[data-role=meeting-return]")
    end

    test "ended: Call ended with the name, no hook and no actions" do
      d =
        doc(
          Map.merge(@meeting_assigns, %{
            meeting_active: false,
            meeting_ended: %{name: "Weekly sync"}
          })
        )

      refute present?(d, "#meeting-top-bar")
      assert squish(d, "#meeting-ended-strip") |> String.trim() == "Call ended · Weekly sync"
      assert attr(d, "#meeting-ended-strip", "role") == "status"
      refute present?(d, "#meeting-ended-strip [phx-hook], #meeting-ended-strip button")
    end

    test "an ended record never shows over a live strip" do
      d = doc(Map.put(@meeting_assigns, :meeting_ended, %{name: "Old call"}))

      assert present?(d, "#meeting-top-bar")
      refute present?(d, "#meeting-ended-strip")
    end

    test "every new state uses semantic tokens only, never hex" do
      for conn <- ["unknown", "lost", "unavailable"] do
        html = render_component(MeetingBarLive, Map.put(@meeting_assigns, :conn, conn))
        refute html =~ ~r/#[0-9a-fA-F]{3,8}\b/, "hex in the #{conn} strip"
      end

      html =
        render_component(
          MeetingBarLive,
          Map.merge(@meeting_assigns, %{meeting_active: false, meeting_ended: %{name: "X"}})
        )

      refute html =~ ~r/#[0-9a-fA-F]{3,8}\b/
    end
  end

  describe "return to call" do
    defp hrefs(assigns) do
      d = doc(assigns)
      href = attr(d, "[data-role=meeting-return]", "href")
      {href, href}
    end

    @chat_call %{
      meeting_call_kind: :chat_call,
      meeting_slug: nil,
      meeting_space_slug: "general",
      meeting_space_id: "space-123",
      meeting_space_name: "general"
    }

    @dm_call %{
      meeting_call_kind: :dm_call,
      meeting_slug: nil,
      meeting_space_slug: nil,
      meeting_space_id: "0190aaaa-0000-7000-8000-000000000001",
      meeting_space_name: "Sam Rivera"
    }

    test "a meeting deep-links to /meetings/<meeting_slug>" do
      assert hrefs(@meeting_assigns) ==
               {"/meetings/weekly-sync-2026-11-17", "/meetings/weekly-sync-2026-11-17"}
    end

    test "a channel call opens its own chat's call view, never /meetings" do
      assert hrefs(Map.merge(@meeting_assigns, @chat_call)) ==
               {"/chat/general?call=open", "/chat/general?call=open"}
    end

    test "a DM call opens the DM by id with the call view, and names the person" do
      assigns = Map.merge(@meeting_assigns, @dm_call)
      path = "/chat/0190aaaa-0000-7000-8000-000000000001?call=open"

      assert hrefs(assigns) == {path, path}
      d = doc(assigns)
      assert text(d, "[data-role=meeting-name]") == "Sam Rivera"
      assert attr(d, "[data-role=meeting-title]", "title") == "Sam Rivera"

      assert attr(d, "[data-role=meeting-return]", "aria-label") ==
               "Return to call: Sam Rivera"
    end

    # The kind decides, not the presence of a slug: a chat call whose state
    # carries a slug (the old space-slug-as-meeting-slug bug) still goes to
    # its chat.
    test "a chat call with a stray slug still never links to /meetings" do
      assigns = Map.merge(@meeting_assigns, %{@chat_call | meeting_slug: "general"})
      assert hrefs(assigns) == {"/chat/general?call=open", "/chat/general?call=open"}
    end

    test "the banner links navigate; neither joins" do
      d = doc(Map.merge(@meeting_assigns, @chat_call))

      assert attr(d, "[data-role=meeting-return]", "data-phx-link") == "redirect"
      assert attr(d, "[data-role=meeting-return]", "phx-click") == nil
    end

    test "return_to_call_path/1 per kind" do
      f = &MeetingBarLive.return_to_call_path/1

      assert f.(%{kind: :meeting, meeting_slug: "m-1", space_slug: "s", space_id: "id"}) ==
               "/meetings/m-1"

      assert f.(%{kind: :chat_call, meeting_slug: nil, space_slug: "s", space_id: "id"}) ==
               "/chat/s?call=open"

      assert f.(%{kind: :chat_call, meeting_slug: nil, space_slug: nil, space_id: "id"}) ==
               "/chat/id?call=open"

      assert f.(%{kind: :dm_call, meeting_slug: nil, space_slug: nil, space_id: "id"}) ==
               "/chat/id?call=open"

      assert f.(%{}) == "/meetings"
    end

    test "rejoin_path/1 is the call room's bare path (no ?call=open)" do
      assert MeetingBarLive.rejoin_path(%{kind: :chat_call, space_slug: "general"}) ==
               "/chat/general"

      assert MeetingBarLive.rejoin_path(%{kind: :meeting, meeting_slug: "m-1"}) == "/meetings/m-1"
    end
  end

  describe "controls" do
    test "include the data-bar attributes the MeetingBar hook binds" do
      d = doc(@meeting_assigns)

      assert present?(d, "[data-bar-mic]")
      assert present?(d, "[data-bar-camera]")
      assert present?(d, "[data-bar-leave]")
    end

    # Stage 4 (task 019ee06b): the MeetingBar JS hook is the sole click
    # handler for the media toggles; Leave keeps its server path.
    test "mic and camera have no phx-click, Leave does" do
      d = doc(@meeting_assigns)

      assert attr(d, "[data-bar-mic]", "phx-click") == nil
      assert attr(d, "[data-bar-camera]", "phx-click") == nil
      assert attr(d, "[data-bar-leave]", "phx-click") == "leave_meeting"
    end

    test "defaults to Mute (mic on) and Cam off" do
      d = doc(@meeting_assigns)

      assert text(d, "[data-bar-mic]") == "Mute"
      assert attr(d, "[data-bar-mic]", "title") == "Mute mic"
      assert text(d, "[data-bar-camera]") == "Cam off"
    end

    # Task 01a13c62 stage 3: inside the iOS app the bar follows the native
    # call. A pending toggle is shown as pending, never as done.
    test "native mode hides the camera and renders a pending mic as pending" do
      d =
        doc(
          Map.merge(@meeting_assigns, %{
            native: %{mic: true, camera: false, active_speakers: true},
            mic_pending: true
          })
        )

      refute present?(d, "[data-bar-camera]")
      assert present?(d, "[data-bar-mic][disabled]")
      assert attr(d, "[data-bar-mic]", "aria-busy") == "true"
      assert text(d, "[data-bar-mic]") == "Muting…"

      off =
        doc(
          Map.merge(@meeting_assigns, %{
            native: %{mic: true, camera: false, active_speakers: true},
            mic_on: false,
            mic_pending: true
          })
        )

      assert text(off, "[data-bar-mic]") == "Unmuting…"
    end

    test "in a browser the bar keeps mic and camera, enabled" do
      d = doc(@meeting_assigns)

      assert present?(d, "[data-bar-camera]")
      refute present?(d, "[data-bar-mic][disabled]")
      assert attr(d, "[data-bar-mic]", "aria-busy") == nil
    end
  end

  # Stage 3 (task 019ee06b): mic/camera arrive from ShellLive via
  # `send_update/2`; an explicit `false` must win over the default.
  describe "media state override" do
    test "mic_on=false: Mute keeps its place and becomes Unmute" do
      on = doc(@meeting_assigns)
      d = doc(Map.put(@meeting_assigns, :mic_on, false))

      assert text(d, "[data-bar-mic]") == "Unmute"
      assert attr(d, "[data-bar-mic]", "title") == "Unmute mic"
      assert text(d, "[data-role=meeting-mic-state]") == "Microphone off"
      # Same slot: the same classes (a min width so the label swap does not
      # move Leave) and the same position among the actions.
      assert classes(d, "[data-bar-mic]") == classes(on, "[data-bar-mic]")
      assert "min-w-24" in classes(d, "[data-bar-mic]")
      assert present?(d, "[data-role=meeting-return] + [data-role=meeting-mute] [data-bar-mic]")
    end

    test "camera_on=true renders Cam on" do
      d = doc(Map.put(@meeting_assigns, :camera_on, true))
      assert text(d, "[data-bar-camera]") == "Cam on"
    end
  end

  # Moore's condition (task 01a2ba9f): only a calendar meeting's host gets
  # "End call for everyone", and only behind a confirmation. Chat and DM calls
  # have no host. Ordinary Leave is never labelled "End call".
  describe "End call for everyone" do
    @host Map.put(@meeting_assigns, :meeting_can_end, true)

    test "a meeting's host gets it, behind a confirmation" do
      d = doc(@host)

      assert text(d, "[data-bar-end-ask]") == "End call for everyone"
      assert attr(d, "[data-bar-end-ask]", "phx-click") == "ask_end"
      assert attr(d, "[data-bar-end-ask]", "aria-controls") == "meeting-bar-end-confirm"
      # The first tap ends nothing: no end push is on the page yet.
      refute present?(d, "[data-bar-end]")
      refute present?(d, "#meeting-bar-end-confirm")
      refute attr(d, "[data-bar-end-ask]", "phx-click") =~ "meeting_presence_end"
      # The destructive hue sits on the aria-hidden glyph, never on the label.
      assert "text-error" in classes(d, "[data-bar-end-ask] [aria-hidden=\"true\"]")
      refute "text-error" in classes(d, "[data-bar-end-ask]")
      # Leave stays one tap, and is not "End call".
      assert attr(d, "[data-bar-leave]", "phx-click") == "leave_meeting"
      assert text(d, "[data-bar-leave]") == "Leave"
    end

    # The confirmation itself opens on the component's own `ask_end`, so it
    # is driven through the shell in
    # `PlatformWeb.MeetingPresenceEventsTest` ("asks first").

    test "a meeting guest gets none" do
      d = doc(@meeting_assigns)

      refute present?(d, "[data-bar-end-ask]")
      refute present?(d, "[data-bar-end]")
      assert present?(d, "[data-bar-leave]")
    end

    test "a chat or DM call's starter gets none, even flagged can_end" do
      for kind <- [:chat_call, :dm_call, nil] do
        d =
          doc(
            Map.merge(@host, %{
              meeting_call_kind: kind,
              meeting_slug: nil
            })
          )

        refute present?(d, "[data-bar-end-ask]"), "#{inspect(kind)} offers end-for-everyone"
        refute present?(d, "[data-bar-end]")
        refute text(d, "#meeting-top-bar") =~ "End call"
        assert text(d, "[data-bar-leave]") == "Leave"
      end
    end
  end

  # Task 01a1f4c5 stage 4: the Sound and video carets on the bar's Mic and
  # Cam chips, desktop only; the phone strip carries no device control.
  describe "Sound and video" do
    test "mic and camera carets render beside their chips, desktop only" do
      d = doc(@meeting_assigns)

      for {flag, kind, label} <- [
            {"data-bar-mic-devices", "audioinput", "Choose microphone"},
            {"data-bar-camera-devices", "videoinput", "Choose camera"}
          ] do
        sel = "#meeting-top-bar [#{flag}]"
        assert present?(d, sel)
        assert attr(d, sel, "data-devices-for") == "meeting-bar-devices"
        assert attr(d, sel, "data-devices-container") == "popover"
        assert attr(d, sel, "data-devices-section") == kind
        assert attr(d, sel, "data-devices-placement") == "below"
        assert attr(d, sel, "aria-label") == label
        assert attr(d, sel, "aria-haspopup") == "dialog"
        assert attr(d, sel, "aria-expanded") == "false"
        assert attr(d, sel, "aria-controls") == "meeting-bar-devices-popover"
        # Desktop only: hidden below `sm`.
        assert "hidden" in classes(d, sel)
        assert "sm:inline-flex" in classes(d, sel)
        # A full-height hit area beside its control.
        assert "after:-inset-y-2" in classes(d, sel)
        # Never a server event: the panel hook owns the click.
        assert attr(d, sel, "phx-click") == nil
      end

      # The controls keep their hook pathway and copy.
      assert text(d, "[data-bar-mic]") == "Mute"
      assert attr(d, "[data-bar-mic]", "phx-click") == nil
      assert "sm:rounded-r-none" in classes(d, "[data-bar-mic]")
      assert "rounded-r-none" in classes(d, "[data-bar-camera]")

      # The caret sits beside its control: Mute's split is visible at every
      # width (the caret itself is sm-only), the camera's split is sm-only.
      assert present?(d, "[data-role=meeting-mute] > [data-bar-mic] + [data-bar-mic-devices]")
      assert present?(d, "span.sm\\:inline-flex > [data-bar-camera] + [data-bar-camera-devices]")
    end

    test "the panel is a function-component child: popover, sheet and notice under the bar" do
      d = doc(@meeting_assigns)

      root = "#meeting-bar-mount > #meeting-bar-devices"
      assert present?(d, root)
      assert attr(d, root, "phx-hook") == "MeetingDevicePanel"
      assert attr(d, root, "phx-update") == "ignore"
      assert attr(d, root, "data-devices-surface") == "meeting"
      assert attr(d, root, "data-devices-notice") == "when-alone"
      assert attr(d, "#meeting-top-bar", "data-bar-devices") == "meeting-bar-devices"

      # Directly after the bar, so the strap sits under it.
      assert present?(d, "#meeting-top-bar + #meeting-bar-devices")
      notice = "#meeting-bar-devices > [data-role=meeting-bar-device-notice]"
      assert attr(d, notice, "role") == "status"
      assert attr(d, notice, "aria-live") == "polite"

      assert text(d, "#meeting-bar-devices-popover h2") == "Sound and video"
      assert present?(d, "#meeting-bar-devices-sheet[data-container=sheet]")

      for kind <- ~w(audioinput videoinput audiooutput) do
        assert present?(d, "#meeting-bar-devices-popover [data-device-section=#{kind}]")
      end

      # Never success-tinted: the popover keeps the base surface.
      cls = classes(d, "#meeting-bar-devices-popover")
      assert "bg-base-100" in cls
      assert "text-base-content" in cls
      refute Enum.any?(cls, &String.contains?(&1, "success"))

      # No phx-target anywhere in the panel: it pushes no server events.
      assert q(d, "#meeting-bar-devices [phx-target]") |> Enum.count() == 0
      assert q(d, "#meeting-bar-devices [phx-click]") |> Enum.count() == 0
    end

    test "not rendered while the native call owns media" do
      d =
        doc(
          Map.merge(@meeting_assigns, %{
            native: %{mic: true, camera: true, active_speakers: true}
          })
        )

      assert present?(d, "[data-bar-mic]")
      assert present?(d, "[data-bar-camera]")
      refute present?(d, "[data-bar-mic-devices]")
      refute present?(d, "[data-bar-camera-devices]")
      refute present?(d, "#meeting-bar-devices")
      refute "sm:rounded-r-none" in classes(d, "[data-bar-mic]")
    end

    test "not rendered in the call room" do
      d = doc(Map.put(@meeting_assigns, :in_call_room, true))
      refute present?(d, "#meeting-bar-devices")
    end

    # Task 01a1f4c5 v2 stage 1: the shared panel hook names the fallback
    # device on the bar's mic button the way it does on the room's.
    test "the mic button is the panel's mic toggle, with a server aria-label" do
      d = doc(@meeting_assigns)

      assert attr(d, "[data-bar-mic]", "data-devices-toggle") == "meeting-bar-devices"
      assert attr(d, "[data-bar-mic]", "data-on") == "true"
      assert attr(d, "[data-bar-mic]", "aria-label") == "Mute"
      mounted = attr(d, "[data-bar-mic]", "phx-mounted")
      assert mounted =~ "ignore_attrs"
      assert mounted =~ "title"

      off = doc(Map.put(@meeting_assigns, :mic_on, false))
      assert attr(off, "[data-bar-mic]", "data-on") == "false"
      assert attr(off, "[data-bar-mic]", "aria-label") == "Unmute"
    end

    test "native mode leaves the mic button without the toggle wiring" do
      d =
        doc(
          Map.merge(@meeting_assigns, %{
            native: %{mic: true, camera: true, active_speakers: true}
          })
        )

      assert attr(d, "[data-bar-mic]", "data-devices-toggle") == nil
      assert attr(d, "[data-bar-mic]", "data-on") == nil
      assert attr(d, "[data-bar-mic]", "aria-label") == nil
      assert attr(d, "[data-bar-mic]", "phx-mounted") == nil
    end
  end
end
