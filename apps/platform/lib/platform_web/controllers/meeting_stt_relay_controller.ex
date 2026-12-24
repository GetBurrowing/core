defmodule PlatformWeb.MeetingSttRelayController do
  @moduledoc """
  `POST /api/meetings/stt/v1/audio/transcriptions` (task 01a22918 stage 1):
  the meeting transcriber's speech-to-text endpoint on a hosted install
  (`[meetings] stt_endpoint = "install-relay"`). The transcriber always
  talks to core; core decides per request where the audio goes, from
  `Platform.Hosting.GatewayRoute`:

    * `{:gateway, base_url}` - forwarded to `<base_url>/audio/transcriptions`
      with the install's `bgw_` token;
    * `{:customer, base_url}` - forwarded to the install's own endpoint with
      its own key, exactly as the transcriber used to call it directly;
    * `:none` - `503 {"error": {"code": "no_stt_route"}}`, and every live
      room moves to the device tier (`ServiceState.stt_route_gone/0`).

  Authenticated exactly like `/segments`: `Bearer <MEETING_AGENT_TOKEN>`,
  compared in constant time; unset token, 401.

  The request body is read unparsed (`PlatformWeb.Plugs.RawBodyPaths`) and
  sent on byte for byte with its own `content-type`, so the multipart
  boundary, the model and every field arrive as the transcriber wrote them.
  The provider's status and body come back unchanged.

  A usage gateway refusal (a code in `GatewayRoute.refusal_codes/0`) is
  recorded on GatewayRoute, stops transcription in every live room through
  `Platform.Meetings.ServiceState.stt_refused/2` (the notice says why, by
  role; the next success brings the rooms back), and goes back to the
  transcriber with the gateway's own status and body. It NEVER tries another
  route: the hosting operator never pays for a customer's usage, and there is no operator key in
  core to fall back to.
  """

  use PlatformWeb, :controller

  require Logger

  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings.Readiness
  alias Platform.Meetings.ServiceState

  # OpenAI's /audio/transcriptions limit is 25 MB of audio; the multipart
  # envelope adds a little. A larger body is refused before any call.
  @max_body 26 * 1024 * 1024
  @timeout_ms 60_000

  def transcribe(conn, _params) do
    with :ok <- verify_token(conn),
         {:ok, body, conn} <- read_all(conn, []) do
      case GatewayRoute.resolve() do
        :none ->
          route_gone()
          error(conn, 503, "no_stt_route")

        {kind, base_url, credential} ->
          forward(conn, kind, base_url, credential, body)
      end
    else
      {:error, :unauthorized} ->
        conn |> put_status(:unauthorized) |> json(%{status: "unauthorized"})

      {:error, :too_large, conn} ->
        error(conn, 413, "audio_too_large")

      {:error, :read_failed, conn} ->
        error(conn, 400, "body_unreadable")
    end
  end

  # ── Forward ─────────────────────────────────────────────────────────────

  defp forward(conn, kind, base_url, credential, body) do
    headers =
      [{"content-type", content_type(conn)}] ++
        if(credential, do: [{"authorization", "Bearer " <> credential}], else: [])

    url = String.trim_trailing(base_url, "/") <> "/audio/transcriptions"

    case Req.post(req(), url: url, body: body, headers: headers) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        if kind == :gateway, do: cleared()
        passthrough(conn, resp)

      {:ok, %Req.Response{} = resp} ->
        if kind == :gateway, do: maybe_refused(resp)
        passthrough(conn, resp)

      {:error, _exception} ->
        Logger.warning("[meetings] stt_relay #{kind} upstream_unreachable")
        error(conn, 502, "stt_upstream_unreachable")
    end
  end

  defp maybe_refused(resp) do
    case refusal_code(resp.body) do
      nil ->
        Logger.warning("[meetings] stt_relay gateway status=#{resp.status}")

      {:notice, code} ->
        # A notice (a declined reload card) is never a refusal: nothing is
        # recorded and no room moves.
        Logger.warning("[meetings] stt_relay gateway notice #{code}")

      {code, details} ->
        Logger.warning("[meetings] stt_relay gateway refused #{code}")
        GatewayRoute.record_refusal(code, details)
        Readiness.Cache.clear()
        _ = ServiceState.stt_refused(code, GatewayRoute.last_refusal() || %{})
    end

    :ok
  end

  # The next success after a refusal: the refusal clears and every refused
  # room comes back ("Transcription is back.", task 01a22918 stage 4). The rooms
  # first: once the refusal is gone they'd come back without saying so.
  # A room can be stopped by a refusal that is no longer the recorded one.
  defp cleared do
    _ = ServiceState.stt_recovered()

    if refusal = GatewayRoute.last_refusal() do
      GatewayRoute.clear_refusal(:transcription)
      if GatewayRoute.last_refusal() != refusal, do: Readiness.Cache.clear()
    end

    :ok
  end

  # No route (agent credits turned off, or the link answered none): live
  # rooms move to the device tier and say so, never a stale "Transcription
  # is back." (task 01a22918 stage 5).
  defp route_gone do
    Readiness.Cache.clear()
    _ = ServiceState.stt_route_gone()
    :ok
  end

  # The gateway's error body, read through the closed code lists only:
  # `{code_atom, details}` for a refusal (the error object; GatewayRoute
  # keeps only its closed-list fields: `mode`, `limit`, `raised_by`,
  # `action`, `notice`, `cap_millicredits`), `{:notice, code_atom}` for a
  # notice.
  defp refusal_code(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> refusal_code(decoded)
      _ -> nil
    end
  end

  defp refusal_code(%{"error" => %{"code" => code} = error}), do: known(code, error)
  defp refusal_code(%{"error" => code}) when is_binary(code), do: known(code, %{})
  defp refusal_code(%{"code" => code} = error), do: known(code, error)
  defp refusal_code(_), do: nil

  defp known(code, error) when is_binary(code) do
    case Map.fetch(GatewayRoute.refusal_codes(), code) do
      {:ok, atom} ->
        {atom, Map.take(error, ~w(mode limit raised_by action notice cap_millicredits))}

      :error ->
        case Map.fetch(GatewayRoute.notice_codes(), code) do
          {:ok, atom} -> {:notice, atom}
          :error -> nil
        end
    end
  end

  defp known(_code, _error), do: nil

  defp passthrough(conn, %Req.Response{status: status, body: body} = resp) do
    conn =
      case Req.Response.get_header(resp, "content-type") do
        [type | _] -> put_resp_content_type(conn, type, nil)
        [] -> conn
      end

    send_resp(conn, status, body_binary(body))
  end

  defp body_binary(body) when is_binary(body), do: body
  defp body_binary(body), do: Jason.encode!(body)

  defp error(conn, status, code) do
    conn |> put_status(status) |> json(%{error: %{code: code}})
  end

  defp req do
    [
      retry: false,
      decode_body: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: 10_000]
    ]
    |> Keyword.merge(Application.get_env(:platform, :meetings_stt_relay_req_options, []))
    |> Req.new()
  end

  defp content_type(conn) do
    case get_req_header(conn, "content-type") do
      [type | _] -> type
      [] -> "application/octet-stream"
    end
  end

  # ── Request ─────────────────────────────────────────────────────────────

  defp read_all(conn, acc) do
    case Plug.Conn.read_body(conn, length: 1_000_000) do
      {:ok, chunk, conn} -> finish(conn, [acc, chunk])
      {:more, chunk, conn} -> continue(conn, [acc, chunk])
      {:error, _} -> {:error, :read_failed, conn}
    end
  end

  defp continue(conn, acc) do
    if IO.iodata_length(acc) > @max_body,
      do: {:error, :too_large, conn},
      else: read_all(conn, acc)
  end

  defp finish(conn, acc) do
    if IO.iodata_length(acc) > @max_body,
      do: {:error, :too_large, conn},
      else: {:ok, IO.iodata_to_binary(acc), conn}
  end

  # Same token and the same unset rule as `MeetingAgentController`'s
  # `/segments`, compared in constant time.
  defp verify_token(conn) do
    expected = System.get_env("MEETING_AGENT_TOKEN")

    presented =
      case get_req_header(conn, "authorization") do
        ["Bearer " <> token] -> token
        _ -> nil
      end

    cond do
      is_nil(expected) or expected == "" -> {:error, :unauthorized}
      is_binary(presented) and Plug.Crypto.secure_compare(presented, expected) -> :ok
      true -> {:error, :unauthorized}
    end
  end
end
