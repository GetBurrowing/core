defmodule PlatformWeb.VoiceLive.ClientStateTest do
  use ExUnit.Case, async: true

  alias PlatformWeb.VoiceLive.ClientState

  defp assigns do
    %{
      on_device?: true,
      desktop?: false,
      desktop_notice: nil,
      desktop_percent: nil,
      desktop_live: "polite",
      native_test_build?: false,
      native_route: nil,
      on_device_caption: nil,
      native_mic: :ready,
      mic_state: :idle,
      mic_permission: nil,
      native_voices: [],
      native_voice: nil,
      native_voice_missing?: false,
      native_pocket_missing?: false,
      native_chosen_voice: nil,
      native_speaking_voice: nil,
      native_fallback_reason: nil,
      native_ready_announced: MapSet.new(),
      native_announce: nil,
      service_notice: nil,
      partner: %{agent: %{name: "Burrow"}},
      speaking_id: nil,
      native_replies: %{},
      native_stream: nil
    }
  end

  defp apply_event(a, event, params), do: Map.merge(a, ClientState.updates(event, params, a))

  test "ready accepts only literal true and generic routes" do
    a = %{assigns() | on_device?: false}

    assert ClientState.updates(
             "voice_native_ready",
             %{"available" => true, "test_build" => true, "route" => "Bluetooth"},
             a
           ) ==
             %{
               on_device?: true,
               native_test_build?: true,
               native_route: "Bluetooth",
               on_device_caption: "On device · Bluetooth"
             }

    assert ClientState.updates("voice_native_ready", %{"available" => "true"}, a) == %{}

    b =
      apply_event(a, "voice_native_ready", %{
        "available" => true,
        "test_build" => true,
        "route" => "My private device"
      })

    assert b.native_route == nil
    assert b.on_device_caption == "On device"
  end

  test "unavailable resets exactly the prior native readiness fields" do
    a = %{
      assigns()
      | native_test_build?: true,
        on_device_caption: "On device",
        native_mic: :preparing,
        mic_permission: :denied,
        native_voices: [%{id: "a"}],
        native_voice: "a",
        native_voice_missing?: true,
        native_pocket_missing?: true
    }

    assert ClientState.updates("voice_native_ready", %{}, a) == %{
             on_device?: false,
             native_test_build?: false,
             on_device_caption: nil,
             native_mic: :ready,
             mic_permission: nil,
             native_voices: [],
             native_voice: nil,
             native_voice_missing?: false
           }

    assert apply_event(a, "voice_native_ready", %{}).native_pocket_missing? == true
  end

  test "Mac notices distinguish initial probes, changes and repeated reasons" do
    a =
      apply_event(assigns(), "voice_native_ready", %{
        "available" => false,
        "host" => "macos",
        "reason" => "assets_missing",
        "initial" => true
      })

    assert {a.desktop?, a.desktop_notice, a.desktop_live} == {true, :assets_missing, "polite"}
    a = apply_event(a, "voice_desktop_progress", %{"percent" => 34})

    assert ClientState.updates(
             "voice_native_ready",
             %{"available" => false, "host" => "macos", "reason" => "assets_missing"},
             a
           ) == %{}

    b =
      apply_event(a, "voice_native_ready", %{
        "available" => false,
        "host" => "macos",
        "reason" => "bogus"
      })

    assert {b.desktop_notice, b.desktop_percent, b.desktop_live} == {:unknown, nil, "assertive"}
    c = apply_event(b, "voice_native_ready", %{"available" => true, "host" => "macos"})
    assert {c.desktop_notice, c.desktop_live, c.on_device?} == {nil, "assertive", true}
  end

  test "desktop progress clamps integer bounds and ignores wrong paths and shapes" do
    a = %{assigns() | desktop?: true, desktop_notice: :assets_missing}

    assert ClientState.updates("voice_desktop_progress", %{"percent" => -1}, a) == %{
             desktop_percent: 0
           }

    assert ClientState.updates("voice_desktop_progress", %{"percent" => 101}, a) == %{
             desktop_percent: 100
           }

    for p <- [1.5, "42", nil] do
      assert ClientState.updates("voice_desktop_progress", %{"percent" => p}, a) == %{}
    end

    assert ClientState.updates("voice_desktop_progress", %{"percent" => 40}, assigns()) == %{}

    assert ClientState.updates("voice_desktop_progress", %{"percent" => 40}, %{
             a
             | desktop_notice: :prepare_failed
           }) == %{}
  end

  test "desktop permission has priority and only clears its own notice" do
    a = %{assigns() | desktop?: true, desktop_notice: :assets_missing}
    b = apply_event(a, "voice_native_permission", %{"mic" => "denied"})

    assert {b.desktop_notice, b.desktop_live, b.mic_permission} ==
             {:mic_permission_denied, "assertive", nil}

    assert ClientState.updates("voice_native_permission", %{"mic" => "granted"}, b) == %{
             desktop_notice: nil
           }

    assert ClientState.updates("voice_native_permission", %{"mic" => "granted"}, a) == %{}

    assert ClientState.updates("voice_native_permission", %{"mic" => "denied"}, assigns()) == %{
             mic_permission: :denied
           }
  end

  test "route caption respects the test-build flag" do
    for label <- ["Bluetooth", "Headphones", "Car"] do
      assert ClientState.updates("voice_native_route", %{"label" => label}, assigns()) == %{
               native_route: label
             }

      a = %{assigns() | native_test_build?: true}

      assert ClientState.updates("voice_native_route", %{"label" => label}, a) == %{
               native_route: label,
               on_device_caption: "On device · #{label}"
             }
    end
  end

  test "voice normalization rejects malformed ids, caps names and preserves quality ordering" do
    voices = [
      nil,
      %{},
      %{"id" => "", "name" => "bad"},
      %{"id" => String.duplicate("x", 201), "name" => "bad"},
      %{"id" => "system", "name" => "System", "quality" => "untrusted", "size" => 3},
      %{
        "id" => "pocket",
        "name" => String.duplicate("é", 61),
        "quality" => "neural",
        "size" => 0,
        "refused" => false,
        "model" => %{"state" => "downloading", "received" => 1.6, "total" => -1}
      }
    ]

    a =
      apply_event(assigns(), "voice_native_voices", %{
        "voices" => voices,
        "selected" => "missing",
        "missing" => true,
        "missing_pocket" => "true"
      })

    assert a.native_voices == [
             %{
               id: "pocket",
               name: String.duplicate("é", 60),
               quality: "neural",
               size: 0,
               refused: false,
               model: %{state: "downloading", received: 2, total: 0}
             },
             %{id: "system", name: "System", quality: "default"}
           ]

    assert {a.native_voice, a.native_voice_missing?, a.native_pocket_missing?} ==
             {"pocket", true, false}
  end

  test "neural and system caps are independent and selection uses retained rows" do
    voices =
      for n <- 1..45,
          q <- ["default", "neural"],
          do: %{"id" => "#{q}-#{n}", "name" => "Voice", "quality" => q}

    a =
      apply_event(assigns(), "voice_native_voices", %{
        "voices" => voices,
        "selected" => "default-40"
      })

    assert length(a.native_voices) == 72
    assert Enum.at(a.native_voices, 31).id == "neural-32"
    assert Enum.at(a.native_voices, 32).id == "default-1"
    assert List.last(a.native_voices).id == "default-40"
    assert a.native_voice == "default-40"
    b = apply_event(a, "voice_native_voices", %{"voices" => voices, "selected" => "neural-33"})
    assert b.native_voice == "neural-1"
  end

  test "model updates touch only neural rows and normalize byte counts" do
    a = %{
      assigns()
      | native_voices: [%{id: "n", quality: "neural"}, %{id: "s", quality: "enhanced"}]
    }

    assert ClientState.updates("voice_native_model", %{"state" => "bogus"}, a) == %{}

    assert ClientState.updates(
             "voice_native_model",
             %{"state" => "ready", "received" => "100", "total" => 2.5},
             a
           ) ==
             %{
               native_voices: [
                 %{id: "n", quality: "neural", model: %{state: "ready", received: 0, total: 3}},
                 %{id: "s", quality: "enhanced"}
               ]
             }
  end

  test "fallback copy remains literal for every supported notice" do
    assert ClientState.fallback_notice("model_not_ready", "Alba", "Burrow") ==
             "Spoken replies are using the system voice until Alba is ready."

    assert ClientState.fallback_notice("download_failed", "Alba", "Burrow") ==
             "Spoken replies are using the system voice. Alba didn't download."

    assert ClientState.fallback_notice("refused", "Alba", "Burrow") ==
             "Spoken replies are using the system voice. Alba didn't sound right on this phone and wasn't played; pick another voice."

    assert ClientState.fallback_notice("no_tts", "Alba", "Burrow") ==
             "Burrow can't speak right now. Replies appear in chat."

    for reason <- [nil, "unsupported", "bogus"],
        do: assert(ClientState.fallback_notice(reason, "Alba", "Burrow") == nil)
  end

  test "fallback clears on another pick but phone-wide no_tts persists" do
    a = %{
      assigns()
      | native_voices: [%{id: "n", name: "Alba"}, %{id: "s", name: "System"}],
        native_voice: "n"
    }

    a =
      apply_event(a, "voice_native_speaking_voice", %{
        "chosen" => "n",
        "speaking" => "s",
        "reason" => "download_failed"
      })

    assert a.service_notice == "Spoken replies are using the system voice. Alba didn't download."
    b = apply_event(a, "voice_native_pick_voice", %{"voice" => "s"})
    assert b.service_notice == nil
    assert b.native_fallback_reason == "download_failed"
    c = apply_event(a, "voice_native_speaking_voice", %{"chosen" => "n", "reason" => "no_tts"})

    assert apply_event(c, "voice_native_pick_voice", %{"voice" => "s"}).service_notice ==
             "Burrow can't speak right now. Replies appear in chat."

    assert ClientState.updates("voice_native_pick_voice", %{"voice" => "unknown"}, a) == %{}
  end

  test "ready announcement is once per voice and only on downloading-to-ready transition" do
    a = %{assigns() | native_voice: "n", native_voices: [%{id: "n", name: "Alba"}]}

    a =
      apply_event(a, "voice_native_speaking_voice", %{
        "chosen" => "n",
        "reason" => "model_not_ready"
      })

    b = apply_event(a, "voice_native_speaking_voice", %{"chosen" => "n", "speaking" => "n"})
    assert b.native_announce == "Alba is ready."
    assert b.native_ready_announced == MapSet.new(["n"])
    c = %{b | native_announce: "Other announcement"}

    c =
      apply_event(c, "voice_native_speaking_voice", %{
        "chosen" => "n",
        "reason" => "model_not_ready"
      })

    assert apply_event(c, "voice_native_speaking_voice", %{"chosen" => "n"}).native_announce ==
             "Other announcement"

    assert apply_event(assigns(), "voice_native_speaking_voice", %{"chosen" => "n"}).native_announce ==
             nil
  end

  test "speaking ids and reasons are bounded and unknown values clear stale state" do
    a = %{
      assigns()
      | native_chosen_voice: "old",
        native_speaking_voice: "old",
        native_fallback_reason: "refused"
    }

    b =
      apply_event(a, "voice_native_speaking_voice", %{
        "chosen" => String.duplicate("a", 201),
        "speaking" => "",
        "reason" => "bogus"
      })

    assert {b.native_chosen_voice, b.native_speaking_voice, b.native_fallback_reason} ==
             {nil, nil, nil}

    id = String.duplicate("é", 100)

    assert apply_event(assigns(), "voice_native_speaking_voice", %{"chosen" => id}).native_chosen_voice ==
             id
  end

  test "mic transitions retain thinking on idle and ignore toggled outside listening" do
    assert ClientState.updates("voice_native_mic", %{"state" => "held"}, assigns()) == %{
             mic_state: :listening
           }

    assert ClientState.updates("voice_native_mic", %{"state" => "toggled"}, assigns()) == %{}

    assert ClientState.updates("voice_native_mic", %{"state" => "toggled"}, %{
             assigns()
             | mic_state: :listening
           }) == %{mic_state: :toggled}

    assert ClientState.updates("voice_native_mic", %{"state" => "idle"}, %{
             assigns()
             | mic_state: :thinking
           }) == %{}

    assert ClientState.updates("voice_native_mic", %{"state" => "preparing"}, assigns()) == %{
             native_mic: :preparing
           }

    assert ClientState.updates("voice_native_mic", %{"state" => "in_use"}, assigns()) == %{
             native_mic: :in_use
           }
  end

  test "stale completion cannot clear a different speaking id; stopped updates reply and stream" do
    a = %{
      assigns()
      | speaking_id: "new",
        native_replies: %{"old" => %{id: "turn-1", text: "Hi"}},
        native_stream: %{chunk_id: "old", stopped?: false}
    }

    assert ClientState.updates(
             "voice_native_speaking",
             %{"id" => "old", "state" => "finished"},
             a
           ) == %{}

    assert ClientState.updates("voice_native_speaking", %{"id" => "old", "state" => "stopped"}, a) ==
             %{
               native_replies: %{"old" => %{id: "turn-1", text: "Hi", note: "Stopped"}},
               native_stream: %{chunk_id: "old", stopped?: true}
             }

    assert ClientState.updates("voice_native_speaking", %{"id" => "new", "state" => "unheard"}, a) ==
             %{speaking_id: nil}
  end

  test "malformed and off-path events are inert" do
    events =
      ~w(voice_native_permission voice_native_route voice_native_voices voice_native_model voice_native_speaking_voice voice_native_pick_voice voice_native_mic voice_native_speaking voice_desktop_progress)

    for event <- events do
      assert ClientState.updates(event, nil, assigns()) == %{}
      assert ClientState.updates(event, %{}, %{assigns() | on_device?: false}) == %{}
    end

    assert ClientState.updates("unrecognized", %{}, assigns()) == %{}
    assert ClientState.native_reason(%{"reason" => "assets_missing"}) == "assets_missing"
    assert ClientState.native_reason(%{"reason" => "anything"}) == "unknown"
  end
end
