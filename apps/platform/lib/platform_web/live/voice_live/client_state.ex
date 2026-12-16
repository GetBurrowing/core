defmodule PlatformWeb.VoiceLive.ClientState do
  @moduledoc """
  Pure client-reported Voice state. `updates/3` accepts an event, its payload
  and an ordinary assigns map and returns only changed assigns. The LiveView
  remains responsible for connections, listening, timers, logging, push events
  and rendering stream changes described by the returned reply map.
  """

  alias PlatformWeb.Voice.DesktopNotice

  @max_system_voices 40
  @max_pocket_voices 32
  @voice_qualities ~w(neural premium enhanced default)
  @model_states ~w(absent downloading compiling ready failed)
  @fallback_reasons ~w(model_not_ready download_failed refused unsupported no_tts)
  @native_reasons ~w(os_too_old unavailable locale_unsupported speech_permission_denied assets_missing)

  @doc "Initial client state for a newly mounted Voice tab."
  def initial_assigns do
    %{
      on_device?: false,
      on_device_caption: nil,
      native_test_build?: false,
      native_route: nil,
      mic_permission: nil,
      native_mic: :ready,
      speaking_id: nil,
      native_conn: nil,
      native_turn_clock: nil,
      native_turn_ids: %{},
      native_replies: %{},
      native_announce: nil,
      native_voices: [],
      native_voice: nil,
      native_voice_missing?: false,
      native_pocket_missing?: false,
      native_speaking_voice: nil,
      native_chosen_voice: nil,
      native_fallback_reason: nil,
      native_ready_announced: MapSet.new(),
      native_stream: nil,
      native_retired: [],
      voice_visible?: true,
      voice_listening_space_id: nil,
      desktop?: false,
      desktop_notice: nil,
      desktop_percent: nil,
      desktop_live: "polite"
    }
  end

  @doc "Returns changed assigns; unsupported or off-path events return an empty map."
  def updates(event, params, current) when is_map(current) do
    next = transition(event, params, current)
    Map.reject(next, fn {key, value} -> Map.fetch(current, key) == {:ok, value} end)
  end

  @doc "The safe native-unavailable reason used by the LiveView's log."
  def native_reason(%{"reason" => reason}) when reason in @native_reasons, do: reason
  def native_reason(_params), do: "unknown"

  defp transition("voice_native_ready", %{"available" => false, "host" => "macos"} = p, a),
    do: a |> Map.put(:desktop?, true) |> desktop_notice(DesktopNotice.reason(p["reason"]), p)

  defp transition("voice_native_ready", %{"available" => true} = p, a) do
    a =
      if p["host"] == "macos",
        do: a |> Map.put(:desktop?, true) |> desktop_notice(nil, p),
        else: a

    a
    |> Map.put(:native_test_build?, p["test_build"] == true)
    |> Map.put(:native_route, route_label(p["route"]))
    |> Map.put(:on_device?, true)
    |> caption()
  end

  defp transition("voice_native_ready", _p, %{on_device?: true} = a) do
    a
    |> Map.merge(%{
      on_device?: false,
      native_mic: :ready,
      mic_permission: nil,
      native_test_build?: false,
      native_voices: [],
      native_voice: nil,
      native_voice_missing?: false
    })
    |> caption()
  end

  defp transition("voice_native_permission", %{"mic" => mic} = p, %{desktop?: true} = a) do
    case {mic, a.desktop_notice} do
      {"denied", _} -> desktop_notice(a, :mic_permission_denied, p)
      {_, :mic_permission_denied} -> desktop_notice(a, nil, p)
      _ -> a
    end
  end

  defp transition("voice_native_permission", %{"mic" => mic}, %{on_device?: true} = a),
    do: Map.put(a, :mic_permission, if(mic == "denied", do: :denied, else: nil))

  defp transition(
         "voice_desktop_progress",
         %{"percent" => n},
         %{desktop?: true, desktop_notice: :assets_missing} = a
       )
       when is_integer(n), do: Map.put(a, :desktop_percent, n |> max(0) |> min(100))

  defp transition("voice_native_route", p, %{on_device?: true} = a) when is_map(p),
    do: a |> Map.put(:native_route, route_label(p["label"])) |> caption()

  defp transition("voice_native_voices", %{"voices" => voices} = p, %{on_device?: true} = a)
       when is_list(voices) do
    {pocket, system} =
      voices |> Enum.flat_map(&voice_entry/1) |> Enum.split_with(&(&1.quality == "neural"))

    voices = Enum.take(pocket, @max_pocket_voices) ++ Enum.take(system, @max_system_voices)
    selected = p["selected"]
    voice = if Enum.any?(voices, &(&1.id == selected)), do: selected, else: first_id(voices)

    a
    |> Map.merge(%{
      native_voices: voices,
      native_voice: voice,
      native_voice_missing?: p["missing"] == true,
      native_pocket_missing?: p["missing_pocket"] == true
    })
    |> refresh_notice()
  end

  defp transition("voice_native_model", p, %{on_device?: true} = a) when is_map(p) do
    case model_entry(p) do
      nil ->
        a

      model ->
        Map.put(
          a,
          :native_voices,
          Enum.map(a.native_voices, fn
            %{quality: "neural"} = v -> Map.put(v, :model, model)
            v -> v
          end)
        )
    end
  end

  defp transition("voice_native_speaking_voice", p, %{on_device?: true} = a) when is_map(p) do
    chosen = voice_id(p["chosen"])
    reason = if p["reason"] in @fallback_reasons, do: p["reason"]

    a
    |> Map.merge(%{
      native_chosen_voice: chosen,
      native_speaking_voice: voice_id(p["speaking"]),
      native_fallback_reason: reason
    })
    |> refresh_notice()
    |> announce_ready(a.native_fallback_reason, reason, chosen)
  end

  defp transition("voice_native_pick_voice", %{"voice" => id}, %{on_device?: true} = a) do
    if Enum.any?(a.native_voices, &(&1.id == id)) do
      a
      |> Map.merge(%{
        native_voice: id,
        native_voice_missing?: false,
        native_pocket_missing?: false
      })
      |> refresh_notice()
    else
      a
    end
  end

  defp transition("voice_native_mic", %{"state" => state}, %{on_device?: true} = a),
    do: mic(a, state)

  defp transition(
         "voice_native_speaking",
         %{"id" => id, "state" => state},
         %{on_device?: true} = a
       )
       when is_binary(id), do: speaking(a, id, state)

  defp transition(_event, _params, a), do: a

  defp desktop_notice(%{desktop_notice: same} = a, same, _p), do: a

  defp desktop_notice(a, reason, p),
    do:
      Map.merge(a, %{
        desktop_notice: reason,
        desktop_percent: nil,
        desktop_live: if(p["initial"] == true, do: "polite", else: "assertive")
      })

  defp route_label(label) when label in ["Bluetooth", "Headphones", "Car"], do: label
  defp route_label(_), do: nil

  defp caption(%{native_test_build?: true, native_route: route} = a),
    do: Map.put(a, :on_device_caption, if(route, do: "On device · #{route}", else: "On device"))

  defp caption(a), do: Map.put(a, :on_device_caption, nil)

  defp mic(a, "held"), do: Map.merge(a, %{native_mic: :ready, mic_state: :listening})
  defp mic(%{mic_state: :listening} = a, "toggled"), do: Map.put(a, :mic_state, :toggled)
  defp mic(a, "in_use"), do: Map.merge(a, %{native_mic: :in_use, mic_state: :idle})
  defp mic(a, "preparing"), do: Map.merge(a, %{native_mic: :preparing, mic_state: :idle})

  defp mic(a, "idle"),
    do:
      Map.merge(a, %{
        native_mic: :ready,
        mic_state: if(a.mic_state in [:listening, :toggled], do: :idle, else: a.mic_state)
      })

  defp mic(a, _), do: a

  defp speaking(a, id, "started"), do: Map.put(a, :speaking_id, id)
  defp speaking(a, id, "finished"), do: clear_speaking(a, id)

  defp speaking(a, id, "stopped") do
    a =
      case a.native_stream do
        %{chunk_id: ^id} = stream -> Map.put(a, :native_stream, %{stream | stopped?: true})
        _ -> a
      end

    a |> clear_speaking(id) |> mark_reply(id, "Stopped")
  end

  defp speaking(a, id, "unheard"),
    do: a |> clear_speaking(id) |> mark_reply(id, "Reply shown as text")

  defp speaking(a, _id, _state), do: a
  defp clear_speaking(%{speaking_id: id} = a, id), do: Map.put(a, :speaking_id, nil)
  defp clear_speaking(a, _id), do: a

  defp mark_reply(a, id, note) do
    case Map.fetch(a.native_replies, id) do
      {:ok, turn} ->
        Map.put(a, :native_replies, Map.put(a.native_replies, id, Map.put(turn, :note, note)))

      :error ->
        a
    end
  end

  defp voice_entry(%{"id" => id, "name" => name} = v)
       when is_binary(id) and is_binary(name) and id != "" and byte_size(id) <= 200 do
    quality = if v["quality"] in @voice_qualities, do: v["quality"], else: "default"
    entry = %{id: id, name: String.slice(name, 0, 60), quality: quality}

    entry =
      case quality == "neural" && model_entry(v["model"]) do
        %{} = model -> Map.put(entry, :model, model)
        _ -> entry
      end

    [pocket_extras(entry, v)]
  end

  defp voice_entry(_voice), do: []

  # Android's Pocket rows (task 01a22e7c): the bytes a pick still downloads,
  # and whether this phone refused the voice's output.
  defp pocket_extras(%{quality: "neural"} = entry, v) do
    entry
    |> put_if(:size, v["size"], is_integer(v["size"]) and v["size"] >= 0)
    |> put_if(:refused, v["refused"], is_boolean(v["refused"]))
  end

  defp pocket_extras(entry, _v), do: entry

  defp put_if(map, key, value, true), do: Map.put(map, key, value)
  defp put_if(map, _key, _value, false), do: map

  defp voice_id(id) when is_binary(id) and id != "" and byte_size(id) <= 200, do: id
  defp voice_id(_id), do: nil

  @doc """
  The Voice tab's notice line for a reply voice fallback (task 01a22e7c), the
  canvas lines N1-N4 verbatim: `reason` from the plugin's `voice` event,
  `voice` the chosen voice's row name, `partner` the agent's name. nil when
  nothing needs saying (no reason, or `unsupported`, for which the canvas has
  no line).

      iex> PlatformWeb.VoiceLive.ClientState.fallback_notice("model_not_ready", "Pocket TTS (Alba)", "Burrow")
      "Spoken replies are using the system voice until Pocket TTS (Alba) is ready."

      iex> PlatformWeb.VoiceLive.ClientState.fallback_notice(nil, "Pocket TTS (Alba)", "Burrow")
      nil
  """
  def fallback_notice("model_not_ready", voice, _partner),
    do: "Spoken replies are using the system voice until #{voice} is ready."

  def fallback_notice("download_failed", voice, _partner),
    do: "Spoken replies are using the system voice. #{voice} didn't download."

  def fallback_notice("refused", voice, _partner),
    do:
      "Spoken replies are using the system voice. #{voice} didn't sound right on this phone and wasn't played; pick another voice."

  def fallback_notice("no_tts", _voice, partner),
    do: "#{partner} can't speak right now. Replies appear in chat."

  def fallback_notice(_reason, _voice, _partner), do: nil

  # The plugin's reason stays as it reported it (Speaking now still follows
  # it), but a line about one voice (still downloading, didn't download,
  # refused) shows only while that voice is the one chosen now: a pick of
  # another voice clears it until the plugin reports on that one (task
  # 01a22e7c stage 5). "can't speak right now" is about the phone, not a
  # voice, and stays.
  def refresh_notice(socket) do
    Map.put(
      socket,
      :service_notice,
      fallback_notice(
        current_fallback(socket),
        chosen_voice_name(socket),
        partner_name(socket)
      )
    )
  end

  defp current_fallback(assigns) do
    reason = assigns.native_fallback_reason
    chosen = assigns.native_chosen_voice

    if reason != "no_tts" and is_binary(chosen) and chosen != assigns.native_voice,
      do: nil,
      else: reason
  end

  defp chosen_voice_name(%{native_chosen_voice: id, native_voices: voices}) do
    case Enum.find(voices, &(&1.id == id)) do
      %{name: name} -> name
      nil -> "The chosen voice"
    end
  end

  defp partner_name(%{partner: %{agent: %{name: name}}}) when is_binary(name),
    do: name

  defp partner_name(_socket), do: "Your agent"

  # "<Voice> is ready.", politely and once per voice, when a voice the
  # system voice stood in for while it downloaded is the one speaking again.
  defp announce_ready(socket, "model_not_ready", nil, chosen) when is_binary(chosen) do
    announced = socket.native_ready_announced

    if MapSet.member?(announced, chosen) do
      socket
    else
      socket
      |> Map.put(:native_announce, "#{chosen_voice_name(socket)} is ready.")
      |> Map.put(:native_ready_announced, MapSet.put(announced, chosen))
    end
  end

  defp announce_ready(socket, _previous, _reason, _chosen), do: socket

  # Pocket TTS's model as the picker shows it; nil for anything malformed.
  defp model_entry(%{"state" => state} = m) when state in @model_states do
    %{state: state, received: count(m["received"]), total: count(m["total"])}
  end

  defp model_entry(_model), do: nil

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(n) when is_float(n) and n >= 0, do: round(n)
  defp count(_n), do: 0

  defp first_id([%{id: id} | _]), do: id
  defp first_id([]), do: nil
end
