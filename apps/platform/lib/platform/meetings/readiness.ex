defmodule Platform.Meetings.Readiness do
  @moduledoc """
  Whether each piece a meeting depends on is set up and answering on THIS
  install (task 01a223a2 stage 1).

  A meeting needs a media server, a way through restrictive networks,
  transcription with a backup, spoken replies, the meeting assistant's
  runtime with a backup, and the intent model. Before this module an install
  with any of those missing looked exactly like a working one until somebody
  sat in a meeting and nothing happened. Every piece now reports one of:

    * `:ok` - set up and answering;
    * `:switched` - a backup is serving, nothing is lost;
    * `:reduced` - running, with less (lower accuracy, chat instead of voice);
    * `:down` - set up, but not answering, or switched off by the owner;
    * `:missing` - never set up on this install.

  Each entry is `%{state: state, reason: atom | nil}`. A reason is a CODE
  (`:livekit_keys_unset`, `:meetings_switched_off`, `:stt_not_rendered`,
  ...), never a host, a model name, a key or a key's value, so the codes
  are safe in a log line and in the authenticated deep check. The public
  `/health` body carries only the state WORDS
  (`PlatformWeb.HealthController`).

  The `livekit` piece's codes: `:livekit_not_rendered` (`:missing`, no call
  server set at all), `:livekit_keys_unset` (`:down`, a key withheld),
  `:meetings_switched_off` (`:down`, the call server is complete but
  `Platform.Meetings.Config.enabled?/0` is false, i.e. `MEETINGS_ENABLED`
  holds something other than "true"; task 01a28642 stage 3), and from the
  active probe `:livekit_keys_rejected`, `:livekit_error` and
  `:livekit_unreachable`.

  ## Functions

    * `pieces/0` - the passive read: config and presence only, no network.
    * `summary/0` - `pieces/0` plus the worst state, cached for 60 s in
      `Platform.Meetings.Readiness.Cache` so `/health` never repeats the
      database reads on every probe.
    * `probe/0` - the active check behind `/health?deep=meetings`: one
      LiveKit `RoomService/ListRooms` call signed with the install's key, one
      `GET <stt base>/models` per rendered speech-to-text endpoint, each with
      a 3 s bound, and the voice runtime presence check. It makes no billable
      synthesis or transcription call. A timeout is `:down`, never `:ok`.

  ## What the installer tells core

  Core cannot see the installer's manifest, so the renderer passes
  non-secret NAMES into core-platform's environment (stage 2):
  `MEETINGS_TRANSCRIPTION=on|device|off` (device: no server route, each
  participant's device transcribes, reported `:reduced` with
  `MEETINGS_TRANSCRIPTION_REDUCED_REASON`), `MEETINGS_TRANSCRIPTION_OFF_REASON=<code>`,
  `MEETINGS_STT_PRIMARY=hosted|local|relay|none` (`relay`: core's STT relay,
  task 01a22918, read from `Platform.Hosting.GatewayRoute`: ok on a route,
  `:reduced` `:no_stt_route` with none, `:down` with a standing gateway
  refusal's code), `MEETINGS_STT_BACKUP=...`, and
  optionally `MEETINGS_STT_PRIMARY_BASE_URL`, `MEETINGS_STT_BACKUP_BASE_URL`
  and `MEETINGS_TURN=on|off`. An absent name means the install was rendered
  before stage 2 and the piece reads `:missing` with `:stt_not_rendered`
  (or `:turn_not_rendered`). `config :platform, :meetings_rendered, %{...}`
  replaces the environment read entirely (the test env sets it).

  ## Pieces whose fallback is not built yet

  `transcription_device`, `assistant_backup` and the transcriber's backup
  read `:missing` with a `*_not_built` / `*_unsupported` code until the
  stages and tasks that build them ship. They are listed here on purpose: a
  check that stayed quiet about a missing fallback is the silent failure
  this module exists to remove.
  """

  require Logger

  alias Platform.Agents.SlugLookup
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings
  alias Platform.Meetings.IntentModel
  alias Platform.Meetings.Readiness.Cache

  @pieces [
    :livekit,
    :media_reach,
    :transcription_primary,
    :transcription_backup,
    :transcription_device,
    :spoken_replies,
    :assistant_runtime,
    :assistant_backup,
    :intent_model
  ]

  # Worst last. `:down` outranks `:missing`: a piece that was set up and has
  # stopped answering is the more urgent of the two.
  @rank %{ok: 0, switched: 1, reduced: 2, missing: 3, down: 4}

  # Off-reason codes the renderer may write. Anything else reads as
  # `:transcription_off`; an env value is never turned into an atom.
  @off_reasons %{
    "disabled_by_owner" => :disabled_by_owner,
    "pending_key" => :pending_key,
    "stt_key_source_missing" => :stt_key_source_missing,
    "stt_endpoint_required" => :stt_endpoint_required,
    "mac_voice_unsupported" => :mac_voice_unsupported
  }

  # Why a server route is absent and each participant's device transcribes
  # (MEETINGS_TRANSCRIPTION=device, installer stage 2). Same allowlist rule.
  @reduced_reasons %{
    "stt_endpoint_required" => :stt_endpoint_required,
    "local_speech_tier_too_small" => :local_speech_tier_too_small,
    "local_speech_off" => :local_speech_off
  }

  @assistant_slug "meeting-assistant"
  # The local speech server's in-network URL, the same one the installer's
  # files-service inject uses.
  @local_stt_base "http://speaches:8000/v1"
  @probe_timeout_ms 3_000
  @cache_ttl_ms 60_000

  @type state :: :ok | :switched | :reduced | :down | :missing
  @type entry :: %{state: state(), reason: atom() | nil}
  @type summary :: %{status: state(), pieces: %{atom() => entry()}}

  @doc "Every piece name, in report order."
  @spec piece_names() :: [atom()]
  def piece_names, do: @pieces

  @doc "The passive read of every piece: config and presence, no network call."
  @spec pieces() :: %{atom() => entry()}
  def pieces do
    rendered = rendered()
    assistant = assistant_presence()
    livekit = guard(fn -> livekit_piece() end)

    %{
      livekit: livekit,
      media_reach: guard(fn -> media_reach_piece(livekit, rendered) end),
      transcription_primary: guard(fn -> primary_piece(rendered) end),
      transcription_backup: guard(fn -> backup_piece(rendered) end),
      # Built in stage 4 (task 01a223a2): each participant's own browser
      # recognizer; a browser without one reports it per room
      # (ServiceState `:device_transcription_unavailable`).
      transcription_device: entry(:ok, nil),
      spoken_replies: assistant,
      assistant_runtime: assistant,
      assistant_backup: guard(fn -> assistant_backup_piece() end),
      intent_model: guard(fn -> intent_piece() end)
    }
  end

  @doc """
  The worst state plus every piece, cached for 60 s
  (`config :platform, :meetings_readiness_cache_ttl_ms`).
  """
  @spec summary() :: summary()
  def summary do
    ttl = Application.get_env(:platform, :meetings_readiness_cache_ttl_ms, @cache_ttl_ms)

    case Cache.fetch(ttl) do
      {:ok, cached} ->
        cached

      :miss ->
        fresh = wrap(pieces())
        Cache.put(fresh)
        fresh
    end
  end

  @doc """
  The active check: the passive read, then a real (non-billable) call to each
  piece that answers over the network. Never cached.
  """
  @spec probe() :: summary()
  def probe do
    passive = pieces()
    rendered = rendered()

    livekit = probe_livekit(passive.livekit)

    media_reach =
      if livekit.state == :down,
        do: entry(:down, :no_media_server),
        else: passive.media_reach

    passive
    |> Map.put(:livekit, livekit)
    |> Map.put(:media_reach, media_reach)
    |> Map.put(
      :transcription_primary,
      probe_stt(
        passive.transcription_primary,
        rendered.stt_primary,
        rendered.stt_primary_base_url
      )
    )
    |> Map.put(
      :transcription_backup,
      probe_stt(passive.transcription_backup, rendered.stt_backup, rendered.stt_backup_base_url)
    )
    |> wrap()
  end

  @doc "The state words only, for the public `/health` body: no reason codes."
  @spec public_view(summary()) :: map()
  def public_view(%{status: status, pieces: pieces}) do
    %{
      status: to_string(status),
      pieces:
        Map.new(pieces, fn {name, %{state: state}} -> {to_string(name), to_string(state)} end)
    }
  end

  @doc "State words plus reason codes, for the deep check and `admin_health`."
  @spec detailed_view(summary()) :: map()
  def detailed_view(%{status: status, pieces: pieces}) do
    %{
      status: to_string(status),
      pieces:
        Map.new(pieces, fn {name, %{state: state, reason: reason}} ->
          {to_string(name), %{state: to_string(state), reason: reason && to_string(reason)}}
        end)
    }
  end

  @doc """
  One `[meetings] <piece> <state> <reason>` warning per piece that is not ok.
  Codes only. Called once at boot by `Platform.Meetings.Readiness.Cache`.
  """
  @spec log_not_ok(summary()) :: :ok
  def log_not_ok(%{pieces: pieces}) do
    Enum.each(@pieces, fn name ->
      case Map.fetch!(pieces, name) do
        %{state: :ok} -> :ok
        %{state: state, reason: reason} -> Logger.warning(log_line(name, state, reason))
      end
    end)
  end

  @doc false
  def log_line(name, state, reason), do: "[meetings] #{name} #{state} #{reason || "none"}"

  @doc """
  The non-secret render names, as a map. `config :platform,
  :meetings_rendered` replaces the environment read.
  """
  @spec rendered() :: map()
  def rendered do
    source =
      case Application.fetch_env(:platform, :meetings_rendered) do
        {:ok, injected} when is_map(injected) -> injected
        _ -> from_env()
      end

    %{
      transcription: blank(source[:transcription]),
      off_reason: blank(source[:off_reason]),
      reduced_reason: blank(source[:reduced_reason]),
      stt_primary: blank(source[:stt_primary]),
      stt_backup: blank(source[:stt_backup]),
      stt_primary_base_url: blank(source[:stt_primary_base_url]),
      stt_backup_base_url: blank(source[:stt_backup_base_url]),
      stt_primary_key: blank(source[:stt_primary_key]),
      turn: blank(source[:turn])
    }
  end

  defp from_env do
    %{
      transcription: System.get_env("MEETINGS_TRANSCRIPTION"),
      off_reason: System.get_env("MEETINGS_TRANSCRIPTION_OFF_REASON"),
      reduced_reason: System.get_env("MEETINGS_TRANSCRIPTION_REDUCED_REASON"),
      stt_primary: System.get_env("MEETINGS_STT_PRIMARY"),
      stt_backup: System.get_env("MEETINGS_STT_BACKUP"),
      stt_primary_base_url: System.get_env("MEETINGS_STT_PRIMARY_BASE_URL"),
      stt_backup_base_url: System.get_env("MEETINGS_STT_BACKUP_BASE_URL"),
      stt_primary_key: System.get_env("MEETINGS_STT_PRIMARY_KEY"),
      turn: System.get_env("MEETINGS_TURN")
    }
  end

  # ── Passive pieces ────────────────────────────────────────────────────────

  # Mirrors the runtime.exs rule: meetings are inert unless LIVEKIT_API_KEY
  # AND LIVEKIT_API_SECRET are set. Nothing at all means meetings were never
  # rendered on this install; a partial set means a key was withheld. A
  # complete call server with the meetings switch off (`MEETINGS_ENABLED` set
  # to anything but "true", task 01a28642 stage 3) is `:down`, so admin never
  # reads "all working" for an install whose meetings are off.
  defp livekit_piece do
    cfg = livekit_settings()

    present =
      Enum.count([cfg[:url], cfg[:api_key], cfg[:api_secret]], &(blank(&1) != nil))

    cond do
      Meetings.enabled?() and not Meetings.Config.enabled?() ->
        entry(:down, :meetings_switched_off)

      Meetings.enabled?() ->
        entry(:ok)

      present == 0 ->
        entry(:missing, :livekit_not_rendered)

      true ->
        entry(:down, :livekit_keys_unset)
    end
  end

  defp media_reach_piece(%{state: :ok}, rendered) do
    case rendered.turn do
      "on" -> entry(:ok)
      "off" -> entry(:reduced, :turn_off)
      _ -> entry(:reduced, :turn_not_rendered)
    end
  end

  defp media_reach_piece(%{state: state}, _rendered), do: entry(state, :no_media_server)

  defp primary_piece(%{transcription: "on"} = rendered) do
    case rendered.stt_primary do
      # A hosted route whose key reference is absent never reads ok (task
      # 01a223a2 stage 6); its rooms start on the device tier.
      "hosted" when rendered.stt_primary_key == "absent" ->
        entry(:missing, :stt_key_source_missing)

      source when source in ["hosted", "local"] ->
        entry(:ok)

      # A hosted install whose transcriber talks to core's STT relay (task
      # 01a22918 stage 1): the route is whatever Burrow Cloud and the
      # install's own key say right now, read from GatewayRoute's cache
      # (never a network call).
      "relay" ->
        relay_piece()

      "none" ->
        entry(:missing, :stt_primary_none)

      _ ->
        entry(:missing, :stt_not_rendered)
    end
  end

  # No server route: the meeting transcribes on each participant's device.
  # Reduced, never off (task 01a223a2 direction, 2026-11-28).
  defp primary_piece(%{transcription: "device", reduced_reason: reason}),
    do: entry(:reduced, Map.get(@reduced_reasons, reason, :no_server_transcription))

  defp primary_piece(%{transcription: "off", off_reason: "disabled_by_owner"}),
    do: entry(:down, :disabled_by_owner)

  defp primary_piece(%{transcription: "off", off_reason: reason}),
    do: entry(:missing, Map.get(@off_reasons, reason, :transcription_off))

  defp primary_piece(_rendered), do: entry(:missing, :stt_not_rendered)

  # Gateway route: ok, or down with the standing refusal's code (a closed
  # list, `GatewayRoute.refusal_codes/0`; never atomized from HTTP text).
  # The install's own key: ok. No route: the device tier, as a hosted
  # install with no key has always started.
  defp relay_piece do
    case GatewayRoute.current() do
      {:gateway, _base_url} ->
        case GatewayRoute.last_refusal() do
          # The agents' own monthly limit: pieces still go through.
          %{limit: "agent"} -> entry(:ok)
          %{code: code} -> entry(:down, code)
          nil -> entry(:ok)
        end

      {:customer, _base_url} ->
        entry(:ok)

      :none ->
        entry(:reduced, :no_stt_route)
    end
  end

  # The transcriber reads ONE endpoint today; a rendered backup is real only
  # once the transcriber's fallback adapter ships
  # (`config :platform, :meetings_transcriber_backup_supported, true`).
  defp backup_piece(%{transcription: "on"} = rendered) do
    case rendered.stt_backup do
      source when source in ["hosted", "local"] ->
        if Application.get_env(:platform, :meetings_transcriber_backup_supported, false),
          do: entry(:ok),
          else: entry(:missing, :transcriber_backup_unsupported)

      "none" ->
        entry(:missing, :stt_backup_none)

      _ ->
        entry(:missing, :stt_not_rendered)
    end
  end

  defp backup_piece(%{transcription: "device"}), do: entry(:missing, :stt_backup_none)
  defp backup_piece(%{transcription: "off"}), do: entry(:missing, :transcription_off)
  defp backup_piece(_rendered), do: entry(:missing, :stt_not_rendered)

  # Spoken replies are synthesised inside the meeting voice runtime, so both
  # pieces share one presence read until a system-voice fallback exists.
  defp assistant_presence do
    guard(fn ->
      case SlugLookup.resolve(@assistant_slug, workspace_id: nil) do
        {:ok, agent} ->
          case Meetings.voice_reachable?(agent) do
            :ok -> entry(:ok)
            {:error, :voice_runtime_offline} -> entry(:down, :voice_runtime_offline)
            {:error, :no_runtime} -> entry(:missing, :voice_runtime_missing)
          end

        {:error, :not_found} ->
          entry(:missing, :assistant_not_seeded)

        {:error, :ambiguous_slug} ->
          entry(:down, :assistant_ambiguous)
      end
    end)
  end

  defp intent_piece do
    case IntentModel.status() do
      :ok -> entry(:ok)
      {:off, :not_configured} -> entry(:missing, :intent_not_configured)
      {:off, :no_assignee} -> entry(:missing, :intent_no_assignee)
    end
  end

  # ── Active probes ─────────────────────────────────────────────────────────

  defp probe_livekit(%{state: :ok}) do
    cfg = livekit_settings()
    now = System.system_time(:second)

    token =
      Meetings.encode_jwt(
        %{
          "iss" => cfg[:api_key],
          "nbf" => now,
          "exp" => now + 60,
          "video" => %{"roomList" => true}
        },
        cfg[:api_secret]
      )

    base =
      cfg[:url]
      |> String.replace_prefix("wss://", "https://")
      |> String.replace_prefix("ws://", "http://")

    case Req.post(req(),
           url: base <> "/twirp/livekit.RoomService/ListRooms",
           json: %{},
           headers: [{"authorization", "Bearer " <> token}]
         ) do
      {:ok, %{status: 200}} -> entry(:ok)
      {:ok, %{status: status}} when status in [401, 403] -> entry(:down, :livekit_keys_rejected)
      {:ok, _} -> entry(:down, :livekit_error)
      {:error, _} -> entry(:down, :livekit_unreachable)
    end
  rescue
    _ -> entry(:down, :livekit_unreachable)
  end

  defp probe_livekit(passive), do: passive

  # Only a piece the passive read already called ok is probed: a missing or
  # owner-disabled piece stays what it is. Any HTTP answer below 500 proves
  # the endpoint is reachable (a hosted endpoint answers 401 to a request
  # without its key, and core holds no speech key to send).
  defp probe_stt(%{state: :ok} = passive, source, base_url) do
    case stt_base(source, base_url) do
      nil ->
        %{passive | reason: :stt_not_probed}

      base ->
        case Req.get(req(), url: String.trim_trailing(base, "/") <> "/models") do
          {:ok, %{status: status}} when status < 500 -> entry(:ok)
          {:ok, _} -> entry(:down, :stt_endpoint_error)
          {:error, _} -> entry(:down, :stt_endpoint_unreachable)
        end
    end
  rescue
    _ -> entry(:down, :stt_endpoint_unreachable)
  end

  defp probe_stt(passive, _source, _base_url), do: passive

  defp stt_base(_source, base_url) when is_binary(base_url), do: base_url
  defp stt_base("local", nil), do: @local_stt_base
  defp stt_base(_source, nil), do: nil

  defp req do
    [
      retry: false,
      receive_timeout: @probe_timeout_ms,
      connect_options: [timeout: @probe_timeout_ms]
    ]
    |> Keyword.merge(Application.get_env(:platform, :meetings_readiness_req_options, []))
    |> Req.new()
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp livekit_settings do
    case Application.get_env(:platform, :livekit) do
      cfg when is_list(cfg) and cfg != [] ->
        cfg

      _ ->
        [
          url: System.get_env("LIVEKIT_URL"),
          api_key: System.get_env("LIVEKIT_API_KEY"),
          api_secret: System.get_env("LIVEKIT_API_SECRET")
        ]
    end
  end

  defp wrap(pieces) do
    status =
      pieces
      |> Map.values()
      |> Enum.map(& &1.state)
      |> Enum.max_by(&Map.fetch!(@rank, &1), fn -> :ok end)

    %{status: status, pieces: pieces}
  end

  # A check that raises (the database is down, a sandbox owner is gone) is a
  # piece that cannot answer, never an ok and never a crashed /health.
  defp guard(fun) do
    fun.()
  rescue
    _ -> entry(:down, :check_failed)
  catch
    :exit, _ -> entry(:down, :check_failed)
  end

  # The assistant's text backup: the install's own agent, ok only when it can
  # answer (`AssistantFallback.backup_status/0`, the same read the hand-off
  # makes, so readiness says what will happen). A fresh install has none
  # until its owner connects an AI.
  defp assistant_backup_piece do
    case Platform.Meetings.AssistantFallback.backup_status() do
      {:ok, _target} -> entry(:ok, nil)
      {:error, :backup_not_answerable} -> entry(:missing, :backup_not_answerable)
      {:error, _} -> entry(:missing, :no_backup)
    end
  end

  defp entry(state, reason \\ nil), do: %{state: state, reason: reason}

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_), do: nil
end
