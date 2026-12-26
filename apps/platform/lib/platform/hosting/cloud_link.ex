defmodule Platform.Hosting.CloudLink do
  @moduledoc """
  A hosted install's link to Burrow Cloud (task 01a22918 stage 1): polls the
  install's credit state and usage gateway token and applies it through
  `Platform.Hosting.GatewayRoute`.

  Started only when BOTH `BURROW_CLOUD_URL` and `BURROW_CLOUD_LINK_TOKEN`
  are set (`config :platform, :burrow_cloud_link`); a self-hosted or team
  install renders neither, so `start_link/1` returns `:ignore` there.

  ## Contract with Burrow Cloud

    * `GET <cloud>/api/installs/v1/link` with `authorization: Bearer <link
      token>` answers `{"agent_credits": bool, "support_credits": bool,
      "ai_usage_suspended": bool, "gateway": {"base_url": url, "token":
      "bgw_..." | null}}`.
    * `POST <cloud>/api/installs/v1/link/ack`, same bearer, with
      `{"status": "token_applied", "token_sha256_prefix": <12 hex>}` once per
      newly held token, or `{"status": "token_missing"}` while credits are on
      and no token was sent or held (the cloud then rotates one). The token
      itself is never sent back.

  The same answer carries `rollup` (task 01a23287 stage 3), applied after
  the gateway by `Platform.Rollup.Link.apply_link/1`; a newly received
  rollup token is acked with `{"status": "rollup_token_applied",
  "token_sha256_prefix": <12 hex>}`. `rollup: null` writes and sends
  nothing, and a rollup failure never changes the gateway outcome.

  It may also carry `system_mail` (task 01a284fb stage 3), the install-wide
  sender the vendor set up for this install, applied last by
  `Platform.Hosting.SystemMail.apply_link/1`. A newly held password is acked
  with `{"status": "system_mail_applied", "password_sha256_prefix": <12
  hex>}`, never the password. `system_mail: null` changes nothing, and a
  failure there never changes the gateway or rollup outcome.

  And `push_relay` (task 01a2b0fc), the push relay's address and this server's
  credential for it, applied by `Platform.Hosting.PushRelay.apply_link/1`, with these
  acknowledgements:

    * `{"status": "push_relay_applied", "credential_sha256_prefix": <12 hex>}` once it is
      stored;
    * `{"status": "push_relay_missing"}` when none that matches is held, or the relay
      refused it with 401. Burrow Cloud then makes a new one. At most once an hour. Until
      the next poll has brought it, up to five minutes of notifications are lost;
    * `{"status": "push_relay_host_mismatch"}` when the relay knows this server under
      another address (409). At most once every five minutes. The credential stays.

  `push_relay: null` changes nothing, and a failure there changes no other outcome.

  Polled every `config :platform, :burrow_cloud_link_poll_ms` (default
  300_000) and on demand (`refresh/0`, the admin panel). A 404, a timeout or
  any other failure keeps the last applied state (GatewayRoute caches it in
  the vault, so it also survives a restart) and logs a code. So does an answer
  that can't be stored because the database is away: it is not acknowledged,
  and the next poll asks again. Requests are
  bounded at 10 s. Nothing on a request path calls this module.
  """

  use GenServer

  require Logger

  alias Platform.DatabaseAway
  alias Platform.Hosting.GatewayRoute
  alias Platform.Hosting.PushRelay
  alias Platform.Hosting.SystemMail
  alias Platform.Push.Relay
  alias Platform.Rollup.Link

  @default_poll_ms 300_000
  @timeout_ms 10_000
  @push_relay_missing_ms 60 * 60 * 1000
  @push_relay_mismatch_ms 5 * 60 * 1000

  # ── Client API ────────────────────────────────────────────────────────

  @doc "Starts the link, or `:ignore` when the install has no Burrow Cloud link."
  def start_link(opts \\ []) do
    case settings(opts) do
      nil ->
        :ignore

      settings ->
        GenServer.start_link(__MODULE__, settings, name: Keyword.get(opts, :name, __MODULE__))
    end
  end

  @doc "Whether this install is linked (both env names set)."
  @spec configured?() :: boolean()
  def configured?, do: settings([]) != nil

  @doc """
  Poll Burrow Cloud now. `{:ok, outcome}` with outcome `:stored`,
  `:token_missing` or `:off`; `{:error, code}` on a failed poll;
  `{:error, :not_linked}` when the link is not running.
  """
  @spec refresh(GenServer.server()) :: {:ok, atom()} | {:error, atom()}
  def refresh(server \\ __MODULE__) do
    GenServer.call(server, :refresh, 3 * @timeout_ms)
  catch
    :exit, _ -> {:error, :not_linked}
  end

  # ── Server ────────────────────────────────────────────────────────────

  @impl GenServer
  def init(settings) do
    send(self(), :poll)

    state =
      settings
      |> Map.put(:acked, nil)
      |> Map.put(:rollup_acked, nil)
      |> Map.put(:system_mail_acked, nil)
      |> Map.put(:push_relay_acked, nil)
      # status => when it was last reported
      |> Map.put(:push_relay_reported, %{})

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:refresh, _from, state) do
    {reply, state} = poll(state)
    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    {_reply, state} = poll(state)
    Process.send_after(self(), :poll, state.poll_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── Poll ──────────────────────────────────────────────────────────────

  defp poll(state) do
    case fetch(state) do
      {:ok, link} ->
        apply_answer(state, link)

      {:error, code} ->
        log(code)
        {{:error, code}, state}
    end
  end

  # With the database away the whole answer is dropped, unacknowledged, and the next
  # regular poll asks again. Ending here instead would restart this process, which polls
  # at once and ends again, until the application's supervisor gives up.
  defp apply_answer(state, link) do
    case apply_gateway(state, link) do
      {{:error, :database_away}, _state} = dropped ->
        dropped

      # The rollup rides the same answer (task 01a23287 stage 3) and is
      # applied AFTER the gateway, in its own step: whatever it does, the
      # gateway's outcome above is the reply.
      # The sender rides it too (task 01a284fb stage 3), last and
      # isolated the same way.
      {reply, state} ->
        {reply, state |> apply_rollup(link) |> apply_system_mail(link) |> apply_push_relay(link)}
    end
  end

  defp apply_gateway(state, link) do
    case GatewayRoute.apply_link(link) do
      {:ok, {:stored, fp}} ->
        # The 50%/90% agent usage notices (task 01a22e24 stage 3),
        # throttled and off this process.
        _ = Platform.Hosting.UsageNotices.maybe_check()
        {{:ok, :stored}, ack_stored(state, fp)}

      {:ok, :token_missing} ->
        _ = ack(state, %{status: "token_missing"})
        {{:ok, :token_missing}, %{state | acked: nil}}

      {:ok, :off} ->
        {{:ok, :off}, %{state | acked: nil}}

      {:error, code} ->
        log(code)
        {{:error, code}, state}
    end
  end

  # `rollup: null` on a never-linked install writes nothing and sends
  # nothing (`Platform.Rollup.Link.apply_link/1`). A token received in this
  # answer is acked once by its sha256 prefix, as `ack_stored/2` does for
  # the gateway token. Any failure here is logged and changes nothing else.
  defp apply_rollup(state, link) do
    case Link.apply_link(link) do
      {:ok, {role, fp}} ->
        _ = Platform.Rollup.Supervision.ensure_started(role)
        ack_rollup(state, fp)

      {:ok, _none_or_cleared} ->
        %{state | rollup_acked: nil}

      {:error, code} ->
        log("rollup_#{code}")
        state
    end
  rescue
    _ ->
      log("rollup_failed")
      state
  catch
    kind, reason ->
      if DatabaseAway.away?(kind, reason),
        do: log("rollup_failed"),
        else: :erlang.raise(kind, reason, __STACKTRACE__)

      state
  end

  # `system_mail: null` (or an older cloud) changes nothing and sends
  # nothing. A held password is acked once by its sha256 prefix. Any failure
  # here is logged by code and changes nothing else.
  defp apply_system_mail(state, link) do
    case SystemMail.apply_link(link) do
      {:ok, {held, fp}} when held in [:stored, :held] ->
        ack_system_mail(state, fp)

      {:ok, :unchanged} ->
        state

      {:ok, :password_missing} ->
        log("system_mail_password_missing")
        state

      {:error, code} ->
        log("system_mail_#{code}")
        state
    end
  rescue
    _ ->
      log("system_mail_failed")
      state
  catch
    kind, reason ->
      if DatabaseAway.away?(kind, reason),
        do: log("system_mail_failed"),
        else: :erlang.raise(kind, reason, __STACKTRACE__)

      state
  end

  defp apply_push_relay(state, link) do
    case PushRelay.apply_link(link) do
      {:ok, {held, prefix}} when held in [:stored, :held] ->
        state |> ack_push_relay(prefix) |> report_push_relay(prefix)

      {:ok, :unchanged} ->
        state

      {:ok, :missing} ->
        push_relay_missing(state)

      {:error, code} ->
        log("push_relay_#{code}")
        state
    end
  rescue
    _ ->
      log("push_relay_failed")
      state
  catch
    kind, reason ->
      if DatabaseAway.away?(kind, reason),
        do: log("push_relay_failed"),
        else: :erlang.raise(kind, reason, __STACKTRACE__)

      state
  end

  defp ack_push_relay(%{push_relay_acked: prefix} = state, prefix), do: state

  defp ack_push_relay(state, prefix) do
    case ack(state, %{status: "push_relay_applied", credential_sha256_prefix: prefix}) do
      :ok -> %{state | push_relay_acked: prefix}
      :error -> state
    end
  end

  # What the relay said of the credential in use, since the last report.
  defp report_push_relay(state, prefix) do
    case Relay.refusal_of(prefix) do
      %{reason: :credential} ->
        push_relay_missing(state)

      %{reason: :address, reported?: false} ->
        report_push_relay(state, "push_relay_host_mismatch", @push_relay_mismatch_ms, fn ->
          Relay.refusal_reported()
        end)

      _ ->
        state
    end
  end

  defp push_relay_missing(state),
    do: report_push_relay(state, "push_relay_missing", @push_relay_missing_ms, fn -> :ok end)

  defp report_push_relay(%{push_relay_reported: reported} = state, status, every_ms, then) do
    now = System.monotonic_time(:millisecond)

    if is_nil(reported[status]) or now - reported[status] >= every_ms do
      case ack(state, %{status: status}) do
        :ok ->
          then.()
          %{state | push_relay_reported: Map.put(reported, status, now)}

        :error ->
          state
      end
    else
      state
    end
  end

  defp ack_system_mail(%{system_mail_acked: fp} = state, fp), do: state

  defp ack_system_mail(state, fp) do
    case ack(state, %{status: "system_mail_applied", password_sha256_prefix: fp}) do
      :ok -> %{state | system_mail_acked: fp}
      :error -> state
    end
  end

  defp ack_rollup(state, nil), do: state
  defp ack_rollup(%{rollup_acked: fp} = state, fp), do: state

  defp ack_rollup(state, fp) do
    case ack(state, %{status: "rollup_token_applied", token_sha256_prefix: fp}) do
      :ok -> %{state | rollup_acked: fp}
      :error -> state
    end
  end

  defp fetch(state) do
    case Req.get(req(state), url: state.url <> "/api/installs/v1/link") do
      {:ok, %{status: 200, body: body}} -> decode(body)
      {:ok, %{status: 404}} -> {:error, :link_not_found}
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :link_unauthorized}
      {:ok, %{status: _}} -> {:error, :link_error}
      {:error, _} -> {:error, :link_unreachable}
    end
  rescue
    _ -> {:error, :link_unreachable}
  end

  defp decode(%{} = body), do: {:ok, body}

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :link_malformed}
    end
  end

  defp decode(_), do: {:error, :link_malformed}

  defp ack_stored(%{acked: fp} = state, fp), do: state

  defp ack_stored(state, fp) do
    case ack(state, %{status: "token_applied", token_sha256_prefix: fp}) do
      :ok -> %{state | acked: fp}
      :error -> state
    end
  end

  defp ack(state, body) do
    case Req.post(req(state), url: state.url <> "/api/installs/v1/link/ack", json: body) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      _ ->
        log(:ack_failed)
        :error
    end
  rescue
    _ ->
      log(:ack_failed)
      :error
  end

  defp req(state) do
    [
      retry: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms],
      headers: [{"authorization", "Bearer " <> state.token}]
    ]
    |> Keyword.merge(Application.get_env(:platform, :burrow_cloud_link_req_options, []))
    |> Req.new()
  end

  defp log(code), do: Logger.warning("[hosting] cloud_link #{code}")

  defp settings(opts) do
    cfg = Keyword.get(opts, :config) || Application.get_env(:platform, :burrow_cloud_link) || []
    url = present(cfg[:url])
    token = present(cfg[:token])

    if url && token do
      %{
        url: String.trim_trailing(url, "/"),
        token: token,
        poll_ms:
          Keyword.get(opts, :poll_ms) ||
            Application.get_env(:platform, :burrow_cloud_link_poll_ms, @default_poll_ms)
      }
    end
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: String.trim(value)
  end

  defp present(_), do: nil
end
