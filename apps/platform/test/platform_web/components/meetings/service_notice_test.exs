defmodule PlatformWeb.Components.Meetings.ServiceNoticeTest do
  @moduledoc """
  The meeting fallback notices (task 01a223a2 stage 4, canvas 01a223a8
  revision 1): every line word for word, the tier treatment, one strap with
  "+N more", Meeting status, the marks and labels, and room-vs-local scope.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PlatformWeb.Components.Meetings.ServiceNotice

  @now ~U[2026-11-28 19:42:00Z]

  test "every line of the canvas table, word for word, and no provider name" do
    assert ServiceNotice.copy() == %{
             transcription_switched_clean:
               "Transcription switched to a backup. Nothing was missed.",
             transcription_switched_gap:
               "Transcription switched to a backup. About 1 minute wasn't transcribed.",
             spoken_system_voice: "Spoken replies are using the system voice.",
             assistant_backup: "Meeting Assistant is answering from a backup.",
             connection_relay: "Your connection is going through a relay. The call continues.",
             transcription_device:
               "Transcription is running on your device. Accuracy may be lower.",
             video_paused: "Your video is paused to keep audio clear. Turn back on",
             connection_weak: "Your connection is weak. Audio only for now.",
             assistant_cant_speak:
               "Meeting Assistant can't speak right now. Replies appear in chat.",
             transcription_back: "Transcription is back.",
             transcription_down: "Transcription stopped. Audio and video continue. Retry",
             transcription_down_recording:
               "Transcription stopped. Audio, video and recording continue. Retry",
             assistant_offline: "Meeting Assistant is offline. Ask it in chat instead.",
             camera_unavailable: "Your camera isn't available. Others still hear you. Retry",
             reconnect_failed: "Can't reconnect. Rejoin"
           }

    for {_id, line} <- ServiceNotice.copy() do
      refute line =~ ~r/openai|whisper|speaches|livekit|captions|\bCC\b/i
    end
  end

  test "scope: shared services are room notices, the viewer's device is local" do
    room =
      ~w(transcription_switched_clean transcription_switched_gap spoken_system_voice assistant_backup assistant_cant_speak transcription_back transcription_down transcription_down_recording assistant_offline)a

    local =
      ~w(connection_relay transcription_device video_paused connection_weak camera_unavailable reconnect_failed)a

    for id <- room, do: assert(ServiceNotice.notice(id).scope == :room)
    for id <- local, do: assert(ServiceNotice.notice(id).scope == :local)
  end

  defp state(t, s \\ %{tier: :normal}, a \\ %{tier: :normal}) do
    %{
      transcription:
        Map.merge(
          %{tier: :normal, since: @now, source: "primary", recovered_at: nil, missed: false},
          t
        ),
      spoken_replies: Map.put_new(s, :since, @now),
      assistant: Map.put_new(a, :since, @now)
    }
  end

  defp ids(notices), do: Enum.map(notices, & &1.id)

  test "each ServiceState tier reads as its notice" do
    assert ids(ServiceNotice.notices(state(%{}))) == []

    assert ids(ServiceNotice.notices(state(%{tier: :switched}))) == [
             :transcription_switched_clean
           ]

    assert ids(ServiceNotice.notices(state(%{tier: :switched, missed: true}))) == [
             :transcription_switched_gap
           ]

    assert ids(ServiceNotice.notices(state(%{tier: :reduced, source: "device"}))) == [
             :transcription_device
           ]

    assert ids(ServiceNotice.notices(state(%{tier: :down}))) == [:transcription_down]

    assert ids(ServiceNotice.notices(state(%{tier: :down}), recording: true)) == [
             :transcription_down_recording
           ]

    assert ids(ServiceNotice.notices(state(%{recovered_at: @now}))) == [:transcription_back]
    assert ids(ServiceNotice.notices(state(%{}, %{tier: :switched}))) == [:spoken_system_voice]
    assert ids(ServiceNotice.notices(state(%{}, %{tier: :reduced}))) == [:assistant_cant_speak]

    assert ids(ServiceNotice.notices(state(%{}, %{tier: :normal}, %{tier: :switched}))) == [
             :assistant_backup
           ]

    assert ids(ServiceNotice.notices(state(%{}, %{tier: :normal}, %{tier: :down}))) == [
             :assistant_offline
           ]

    assert ServiceNotice.notices(nil) == []
  end

  test "severity order: tier first, then area; duplicates collapse" do
    notices =
      ServiceNotice.notices(state(%{tier: :switched}, %{tier: :reduced}, %{tier: :reduced}))

    assert ids(notices) == [:assistant_cant_speak, :transcription_switched_clean]

    ordered =
      ServiceNotice.order(
        Enum.map(
          ~w(assistant_backup transcription_down connection_weak assistant_offline)a,
          &ServiceNotice.notice/1
        )
      )

    assert ids(ordered) == [
             :transcription_down,
             :assistant_offline,
             :connection_weak,
             :assistant_backup
           ]
  end

  test "a dismissed notice hides; the same state recurring later shows again" do
    [notice] = ServiceNotice.notices(state(%{tier: :down}))
    assert ServiceNotice.visible([notice], [notice.key]) == []
    later = ServiceNotice.notice(:transcription_down, DateTime.add(@now, 60))
    assert ServiceNotice.visible([later], [notice.key]) == [later]
  end

  test "one strap: the most severe notice, +N more, aria-live by tier, the tier look" do
    notices = ServiceNotice.notices(state(%{tier: :switched}, %{tier: :reduced}))
    html = render_component(&ServiceNotice.strap/1, id: "s", notices: notices)

    assert html =~ ~s(data-role="meeting-service-notice")
    assert html =~ ~s(data-tier="reduced")
    assert html =~ ~s(aria-live="polite")
    assert html =~ "Meeting Assistant can&#39;t speak right now. Replies appear in chat."
    refute html =~ "Transcription switched"
    assert html =~ "+1 more"
    assert html =~ "border-l-warning"
    assert html =~ "font-semibold"
    assert html =~ "hero-exclamation-triangle text-warning"
    assert html =~ "bg-base-100"
    refute html =~ ~r/\bprimary\b/
    assert html =~ ~s(aria-label="Dismiss")
    assert html =~ "min-h-11"
  end

  test "switched is info at 500; down is error, x-in-disc, a full edge, assertive, Retry" do
    switched =
      render_component(&ServiceNotice.strap/1,
        id: "s",
        notices: ServiceNotice.notices(state(%{tier: :switched}))
      )

    assert switched =~ "border-l-info font-medium"
    assert switched =~ "hero-information-circle text-info"
    refute switched =~ "+0 more"

    down =
      render_component(&ServiceNotice.strap/1,
        id: "s",
        notices: ServiceNotice.notices(state(%{tier: :down}))
      )

    assert down =~ ~s(aria-live="assertive")
    assert down =~ "border border-l-4 border-error font-semibold"
    assert down =~ "hero-x-circle text-error"
    assert down =~ "Transcription stopped. Audio and video continue."
    assert down =~ ~s(phx-value-action="retry")
    assert down =~ "Retry"
    refute down =~ ~r/btn-primary|text-primary|bg-primary/
  end

  test "no notice renders no strap" do
    assert render_component(&ServiceNotice.strap/1, id: "s", notices: []) == ""
  end

  test "Meeting status lists every active notice in severity order, word for word" do
    all = ServiceNotice.notices(state(%{tier: :down}, %{tier: :switched}, %{tier: :switched}))
    html = render_component(&ServiceNotice.status_panel/1, id: "st", notices: all, open: true)
    assert html =~ ~s(data-role="meeting-status")
    assert html =~ "rounded-box"
    assert html =~ "rounded-t-box"
    [first | _] = String.split(html, ~s(data-role="meeting-status-item")) |> tl()
    assert first =~ "Transcription stopped. Audio and video continue."
    assert html =~ "Spoken replies are using the system voice."
    assert html =~ "Meeting Assistant is answering from a backup."

    assert render_component(&ServiceNotice.status_panel/1, id: "st", notices: all, open: false) ==
             ""
  end

  test "marks: triangle for reduced, x-in-disc for down, nothing for switched; labels state the condition" do
    reduced = render_component(&ServiceNotice.tier_mark/1, tier: :reduced)
    assert reduced =~ "hero-exclamation-triangle"
    # A bg-* utility would repaint the masked glyph and hide it.
    refute reduced =~ ~r/\bbg-/

    assert render_component(&ServiceNotice.tier_mark/1, tier: :down) =~ "hero-x-circle"
    assert render_component(&ServiceNotice.tier_mark/1, tier: :switched) == ""
    assert ServiceNotice.mark_tier(%{tier: :switched}) == nil
    assert ServiceNotice.mark_tier(%{tier: :reduced}) == :reduced

    assert ServiceNotice.transcription_label(%{tier: :reduced}) ==
             "Transcription, running on your device, accuracy may be lower"

    assert ServiceNotice.transcription_label(%{tier: :switched}) == nil
    assert ServiceNotice.camera_audio_only_label() == "Camera, audio only for now"
  end

  describe "the install's normal setup is quiet (task 01a23a63)" do
    test "baseline device tier: no notice, no mark, no condition label" do
      t = %{tier: :reduced, source: "device", reason: :stt_not_rendered, baseline: true}
      assert ids(ServiceNotice.notices(state(t))) == []
      assert ServiceNotice.mark_tier(t) == nil
      assert ServiceNotice.transcription_label(t) == nil
    end

    test "a reduced tier that is not the baseline keeps its notice, mark and label" do
      # A fall: the device took over from server transcription.
      t = %{tier: :reduced, source: "device", reason: :no_server_transcription}
      assert ids(ServiceNotice.notices(state(t))) == [:transcription_device]
      assert ServiceNotice.mark_tier(t) == :reduced
      assert ServiceNotice.transcription_label(t) =~ "running on your device"

      # A stray flag on anything but the device tier changes nothing.
      backup = %{tier: :reduced, source: "backup", baseline: true}
      assert ids(ServiceNotice.notices(state(backup))) == [:transcription_device]
      assert ServiceNotice.mark_tier(backup) == :reduced
      assert ServiceNotice.transcription_label(backup) =~ "running on your device"
    end

    test "down is always said, whatever flag it carries" do
      for t <- [
            %{tier: :down, reason: :device_transcription_unavailable},
            %{tier: :down, reason: :device_transcription_unavailable, baseline: true}
          ] do
        assert ids(ServiceNotice.notices(state(t))) == [:transcription_down]
        assert ServiceNotice.mark_tier(t) == :down
        assert ServiceNotice.transcription_label(t) == "Transcription, stopped"
      end
    end

    test "an assistant that was never set up: no notice, no mark, no label" do
      a = %{tier: :down, reason: :no_backup, baseline: true}
      assert ids(ServiceNotice.notices(state(%{}, %{tier: :normal}, a))) == []
      assert ServiceNotice.mark_tier(a) == nil
      assert ServiceNotice.assistant_label(a) == nil
    end

    test "an assistant that was set up and is offline keeps its notice, mark and label" do
      a = %{tier: :down, reason: :no_backup}
      assert ids(ServiceNotice.notices(state(%{}, %{tier: :normal}, a))) == [:assistant_offline]
      assert ServiceNotice.mark_tier(a) == :down
      assert ServiceNotice.assistant_label(a) == "Meeting Assistant, offline"
    end

    test "both baselines together: an empty strap" do
      s =
        state(
          %{tier: :reduced, source: "device", reason: :stt_not_rendered, baseline: true},
          %{tier: :normal},
          %{tier: :down, reason: :no_backup, baseline: true}
        )

      notices = ServiceNotice.notices(s)
      assert notices == []
      assert render_component(&ServiceNotice.strap/1, id: "s", notices: notices) == ""
    end
  end

  test "the server transcriber gone with the device taking over reads as the device line" do
    t = %{tier: :down, reason: :transcriber_absent}
    assert ids(ServiceNotice.notices(state(t))) == [:transcription_device]
    assert ServiceNotice.mark_tier(t) == :reduced
    assert ServiceNotice.transcription_label(t) =~ "running on your device"
    # Any other down is still "stopped".
    assert ids(
             ServiceNotice.notices(
               state(%{tier: :down, reason: :device_transcription_unavailable})
             )
           ) ==
             [:transcription_down]
  end

  test "the admin row states a transcription degradation first, up to two pieces" do
    assert ServiceNotice.admin_line(%{
             status: :missing,
             pieces: %{
               livekit: %{state: :missing},
               media_reach: %{state: :reduced},
               transcription_primary: %{state: :reduced}
             }
           }) == "Meetings: transcription runs on each person's device; calls are not set up"
  end

  test "the Meeting Assistant row carries its mark and label" do
    html =
      render_component(&ServiceNotice.inline_mark/1,
        tier: :down,
        label: ServiceNotice.assistant_label(%{tier: :down})
      )

    assert html =~ "hero-x-circle"
    assert html =~ "Meeting Assistant, offline"
    assert render_component(&ServiceNotice.inline_mark/1, tier: nil, label: nil) == ""
  end

  test "same tier and area: the assistant's backup line comes before the system voice line" do
    notices = ServiceNotice.notices(state(%{}, %{tier: :switched}, %{tier: :switched}))
    assert ids(notices) == [:assistant_backup, :spoken_system_voice]

    html = render_component(&ServiceNotice.status_panel/1, id: "st", notices: notices, open: true)
    {a, _} = :binary.match(html, "Meeting Assistant is answering from a backup.")
    {b, _} = :binary.match(html, "Spoken replies are using the system voice.")
    assert a < b

    strap = render_component(&ServiceNotice.strap/1, id: "s", notices: notices)
    assert strap =~ "Meeting Assistant is answering from a backup."
    refute strap =~ "Spoken replies are using the system voice."
  end

  test "the admin row: a switched-off install says so, other livekit reasons stay not set up" do
    switched_off = %{
      status: :down,
      pieces: %{livekit: %{state: :down, reason: :meetings_switched_off}}
    }

    assert ServiceNotice.admin_line(switched_off) ==
             "Meetings: calls are set up but meetings are switched off on this install"

    for {state, reason} <- [missing: :livekit_not_rendered, down: :livekit_keys_unset] do
      assert ServiceNotice.admin_line(%{
               status: state,
               pieces: %{livekit: %{state: state, reason: reason}}
             }) == "Meetings: calls are not set up"
    end
  end

  test "the admin row names the assistant offline unless a backup is ok" do
    offline = %{
      status: :missing,
      pieces: %{assistant_runtime: %{state: :missing}, assistant_backup: %{state: :missing}}
    }

    backed = %{
      status: :missing,
      pieces: %{assistant_runtime: %{state: :missing}, assistant_backup: %{state: :ok}}
    }

    assert ServiceNotice.admin_line(offline) =~ "Meeting Assistant is offline"
    assert ServiceNotice.admin_line(backed) == "Meetings: Meeting Assistant answers from a backup"
  end

  test "the admin row" do
    assert ServiceNotice.admin_line(%{status: :ok, pieces: %{}}) == "Meetings: all working"

    assert ServiceNotice.admin_line(%{
             status: :reduced,
             pieces: %{livekit: %{state: :ok}, transcription_primary: %{state: :switched}}
           }) == "Meetings: transcription switched to a backup"

    assert ServiceNotice.admin_line(%{
             status: :reduced,
             pieces: %{transcription_primary: %{state: :missing}}
           }) == "Meetings: transcription runs on each person's device"
  end

  test "the Voice tab line renders word for word under the partner, nothing when nil" do
    html =
      render_component(&PlatformWeb.Components.Voice.service_notice/1,
        text: "Spoken replies are using the system voice."
      )

    assert html =~ ~s(data-role="voice-service-notice")
    assert html =~ "Spoken replies are using the system voice."
    assert render_component(&PlatformWeb.Components.Voice.service_notice/1, text: nil) == ""
  end

  describe "usage gateway refusals (task 01a22918 stage 4, canvas 01a22e21 rev 11)" do
    defp refused(code, refusal) do
      %{
        transcription: %{
          tier: :down,
          since: @now,
          source: "primary",
          reason: code,
          refusal: refusal,
          recovered_at: nil
        }
      }
    end

    defp lead(state, role, recording \\ false) do
      [n | _] =
        ServiceNotice.notices(state, role: role, recording: recording, offer_credits: true)

      n
    end

    @c "Audio and video continue."
    @rc "Audio, video and recording continue."

    # {code, refusal, admin {text, action}, member text}. Lines marked
    # PROPOSED are not in canvas and wait on a canvas revision.
    defp rows do
      [
        {:out_of_credits, %{action: "buy_agent_credits"},
         {"Transcription stopped: this install is out of Burrow credits. #{@c}", "Add credits"},
         "Transcription stopped. #{@c} Ask an admin about credits."},
        {:out_of_credits, %{notice: "reload_card_declined"},
         {"Transcription stopped: auto-reload couldn't charge your card. #{@c}", "Update card"},
         "Transcription stopped. #{@c} Ask an admin about credits."},
        {:insufficient_credits_for_estimate, %{action: "buy_agent_credits"},
         {"Transcription stopped: not enough Burrow credits left to continue. #{@c}",
          "Add credits"}, "Transcription stopped. #{@c} Ask an admin about credits."},
        {:monthly_cap_reached,
         %{
           limit: "agent",
           raised_by: "install_admin",
           cap_millicredits: 50_000,
           mode: "postpaid"
         },
         {"Transcription stopped: this install reached its monthly limit of 50 credits. #{@c}",
          "Raise limit"}, "Transcription stopped. #{@c} Ask an admin about the monthly limit."},
        {:monthly_cap_reached,
         %{limit: "agent", raised_by: "owner", cap_millicredits: 50_000, mode: "postpaid"},
         {"Transcription stopped: this install reached its monthly limit of 50 credits. #{@c} " <>
            "Ask the install's owner to raise the ceiling.", nil},
         "Transcription stopped. #{@c} Ask an admin about the monthly limit."},
        {:monthly_cap_reached,
         %{limit: "auto_reload", raised_by: "owner", cap_millicredits: 25_000, mode: "prepaid"},
         {"Transcription stopped: this install reached its monthly limit of 25 credits. #{@c} " <>
            "Ask the install's owner to raise the ceiling.", nil},
         "Transcription stopped. #{@c} Ask an admin about the monthly limit."},
        # PROPOSED: the postpaid dictation cap.
        {:monthly_cap_reached,
         %{limit: "dictation", raised_by: "owner", cap_millicredits: 20_000, mode: "postpaid"},
         {"Transcription stopped: this install reached its monthly transcription limit of 20 credits. #{@c} " <>
            "Ask the install's owner to raise it.", nil},
         "Transcription stopped. #{@c} Ask an admin about the monthly transcription limit."},
        {:ai_usage_suspended, %{},
         {"Transcription stopped: agent usage is off for this install because an invoice is unpaid. #{@c}",
          "Pay invoice"}, "Transcription stopped. #{@c} Ask an admin."},
        {:gateway_provider_unavailable, %{}, {"Transcription stopped. #{@c}", nil},
         "Transcription stopped. #{@c}"},
        {:price_not_configured, %{},
         {"Transcription isn't set up for this install yet. #{@c} " <>
            "Contact #{PlatformWeb.AgentUsageCopy.provider()} to finish setting it up.", nil},
         "Transcription isn't available yet. #{@c}"},
        {:invalid_gateway_token, %{}, {"Transcription stopped. #{@c}", nil},
         "Transcription stopped. #{@c}"}
      ]
    end

    test "every code x role x recording, word for word" do
      for {code, refusal, {admin_text, admin_action}, member_text} <- rows() do
        admin = lead(refused(code, refusal), :admin)
        assert {admin.text, admin.action} == {admin_text, admin_action}, inspect({code, refusal})
        assert admin.tier == :down
        assert admin.id == :transcription_refused
        if admin_action, do: assert(admin.href == "/admin#agent-usage")

        member = lead(refused(code, refusal), :member)
        assert {member.text, member.action} == {member_text, nil}, inspect({code, refusal})

        guest = lead(refused(code, refusal), :guest)
        assert {guest.text, guest.action} == {"Transcription stopped. #{@c}", nil}

        for role <- [:admin, :member, :guest] do
          rec = lead(refused(code, refusal), role, true)
          refute rec.text =~ @c
          assert rec.text =~ @rc, inspect({code, role})
        end
      end
    end

    test "a refusal is never a Retry and never the device line" do
      for {code, refusal, _, _} <- rows(), role <- [:admin, :member, :guest] do
        n = lead(refused(code, refusal), role)
        assert n.action != "Retry"
        assert n.tier == :down
        refute n.text =~ "running on your device"
      end
    end

    test "members never see the billing reason" do
      for {code, refusal, _, _} <- rows(), role <- [:member, :guest] do
        text = lead(refused(code, refusal), role).text
        refute text =~ ~r/[$\d]/, inspect({code, role})
        refute text =~ "out of Burrow credits"
        refute text =~ "not enough Burrow credits"
        refute text =~ "invoice"
        refute text =~ "card"
        refute text =~ "reached its"
      end
    end

    test "the default role is the most reticent" do
      [n | _] = ServiceNotice.notices(refused(:out_of_credits, %{}))
      assert n.text == "Transcription stopped. #{@c}"
    end

    test "the strap renders an admin's action as a new-tab link to the panel" do
      [n] =
        ServiceNotice.notices(refused(:out_of_credits, %{}), role: :admin, offer_credits: true)

      html = render_component(&ServiceNotice.strap/1, id: "s", notices: [n])
      assert html =~ ~s(href="/admin#agent-usage")
      assert html =~ ~s(target="_blank")
      assert html =~ "Add credits"
      refute html =~ ~s(phx-value-action="retry")

      # Where buying isn't offered (a phone app) the line stands alone.
      [bare] = ServiceNotice.notices(refused(:out_of_credits, %{}), role: :admin)
      assert bare.text == n.text
      assert {bare.action, bare.href} == {nil, nil}
      html = render_component(&ServiceNotice.strap/1, id: "s", notices: [bare])
      refute html =~ "Add credits"

      [m] = ServiceNotice.notices(refused(:out_of_credits, %{}), role: :member)
      html = render_component(&ServiceNotice.strap/1, id: "s", notices: [m])
      refute html =~ "href="
      refute html =~ "meeting-service-notice-action"
    end

    test "the admin status row names the refusal" do
      row = fn reason ->
        ServiceNotice.admin_line(%{
          status: :down,
          pieces: %{transcription_primary: %{state: :down, reason: reason}}
        })
      end

      assert row.(:out_of_credits) == "Meetings: transcription stopped, out of Burrow credits"

      assert row.(:insufficient_credits_for_estimate) ==
               "Meetings: transcription stopped, Burrow credits too low"

      assert row.(:monthly_cap_reached) ==
               "Meetings: transcription stopped, monthly limit reached"

      assert row.(:ai_usage_suspended) ==
               "Meetings: transcription stopped, agent usage off (invoice unpaid)"

      assert row.(:price_not_configured) == "Meetings: transcription stopped"
    end
  end
end
