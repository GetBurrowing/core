defmodule PlatformWeb.AgentLlmRelayController do
  @moduledoc """
  Core's install-local LLM relay for metered native agents (task 01a22e24
  stage 3). A metered agent's Claude Code is started with
  `ANTHROPIC_BASE_URL=<core_url>/api/agents/llm` and its own `brk_` key
  (`Platform.Agents.NativeLogin.metered_env/1`), so it speaks the Anthropic
  Messages API to these routes:

    * `POST /api/agents/llm/v1/messages`
    * `POST /api/agents/llm/v1/messages/count_tokens`
    * `GET  /api/agents/llm/v1/models` (the agent's own model; no gateway
      call, so the agent host's `agent.check_auth` can test the key)

  The key is read from `authorization: Bearer` or `x-api-key` and checked in
  constant time against its stored hash
  (`Platform.Hosting.AgentUsage.RelayKey`).

  ## Order, for the two POSTs

  key -> agent metered and not paused -> `AgentUsage.metered_available?/0`
  (else refusal `agent_usage_off`) -> per-agent guard
  (`Platform.Hosting.AgentGuard.admit/1`) -> the body's `model` is
  rewritten to the agent's chosen model (pins cost to what the picker
  showed) -> forwarded to `<gateway>/anthropic/v1/...` with the install's
  `bgw_` token and `x-burrow-agent-ref: <agent id>` -> the answer streams
  back unchanged while its usage is tapped for the guard
  (`message_start.usage` + the cumulative final `message_delta.usage`).

  Every refusal before the gateway makes ZERO gateway calls.

  ## Refusals

  A refusal answers in Anthropic's error shape, `{"type": "error",
  "error": {"type": ..., "message": <plain line>}}`, for the harness, and
  posts ONE system line in chat for the message the agent was answering
  (`Platform.Chat.ReplyFailure.notify_pending/2`). The message is not
  re-sent automatically.

  ## Token rule

  The `bgw_` token is never exposed through any Burrow surface; if an agent
  with root takes it, spend is bounded by the per-install monthly limit.
  It goes from the seam (`Platform.Hosting.AgentUsage.Gateway.resolve/0`)
  into this module's outbound `authorization` header and nowhere else.
  """

  use PlatformWeb, :controller

  require Logger

  alias Platform.Chat.ReplyFailure
  alias Platform.Hosting.{AgentGuard, AgentUsage, UsageNotices}
  alias Platform.Hosting.AgentUsage.{Gateway, RelayKey}

  @max_body 32 * 1024 * 1024
  @max_tap 1024 * 1024
  @timeout_ms 600_000
  @anthropic_version "2023-06-01"

  # gateway code -> {http status, anthropic error type, ReplyFailure cause}
  @refusals %{
    monthly_cap_reached: {402, "billing_error", :monthly_cap_reached},
    out_of_credits: {402, "billing_error", :out_of_credits},
    insufficient_credits_for_estimate: {402, "billing_error", :out_of_credits},
    ai_usage_suspended: {403, "permission_error", :agent_usage_off},
    invalid_gateway_token: {403, "permission_error", :agent_usage_off},
    price_not_configured: {404, "not_found_error", :price_not_configured},
    gateway_provider_unavailable: {503, "api_error", :gateway_provider_unavailable},
    agent_paused: {403, "permission_error", :agent_paused},
    agent_usage_off: {403, "permission_error", :agent_usage_off}
  }

  @messages %{
    monthly_cap_reached: "This install reached its monthly agent usage limit.",
    out_of_credits: "This install has no agent credits left.",
    price_not_configured: "This agent's model isn't available on this install.",
    gateway_provider_unavailable: "The model service is down.",
    agent_paused: "This agent is paused for spending too fast. An admin can resume it.",
    agent_usage_off: "Agent usage is off for this install."
  }

  @doc "The refusal table: gateway code -> {status, error type, chat cause}."
  def refusals, do: @refusals

  # ── Actions ───────────────────────────────────────────────────────────

  def messages(conn, _params), do: relay(conn, "/anthropic/v1/messages", :messages)

  def count_tokens(conn, _params),
    do: relay(conn, "/anthropic/v1/messages/count_tokens", :count_tokens)

  def models(conn, _params) do
    case authenticate(conn) do
      {:ok, agent} ->
        model = get_in(agent.metadata, ["usage", "model"])

        json(conn, %{
          data: [
            %{
              type: "model",
              id: model,
              display_name: model,
              created_at: "1970-01-01T00:00:00Z"
            }
          ],
          has_more: false,
          first_id: model,
          last_id: model
        })

      :error ->
        unauthorized(conn)
    end
  end

  # ── Relay ─────────────────────────────────────────────────────────────

  defp relay(conn, path, kind) do
    case authenticate(conn) do
      {:ok, agent} -> relay_for(conn, agent, path, kind)
      :error -> unauthorized(conn)
    end
  end

  defp relay_for(conn, agent, path, kind) do
    with :ok <- not_paused(agent),
         :ok <- available(),
         :ok <- admit(agent),
         {:ok, raw, conn} <- read_all(conn, []),
         {:ok, body} <- pin_model(raw, agent),
         {:gateway, base_url, token} <- route() do
      forward(conn, agent, kind, String.trim_trailing(base_url, "/") <> path, token, body)
    else
      {:refuse, code} ->
        refuse(conn, agent, code)

      {:error, :too_large, conn} ->
        anthropic_error(conn, 413, "request_too_large", "Request body is too large.")

      {:error, :read_failed, conn} ->
        anthropic_error(conn, 400, "invalid_request_error", "Request body is unreadable.")

      {:error, :invalid_json} ->
        anthropic_error(conn, 400, "invalid_request_error", "Request body must be a JSON object.")
    end
  end

  defp not_paused(agent) do
    if AgentGuard.paused?(agent), do: {:refuse, :agent_paused}, else: :ok
  end

  defp available do
    if AgentUsage.metered_available?(), do: :ok, else: {:refuse, :agent_usage_off}
  end

  defp admit(agent) do
    case AgentGuard.admit(agent) do
      :ok -> :ok
      {:error, :agent_paused} -> {:refuse, :agent_paused}
    end
  end

  defp route do
    case Gateway.impl().resolve() do
      {:gateway, _base, _token} = route -> route
      _ -> {:refuse, :agent_usage_off}
    end
  end

  # One refusal: the harness gets Anthropic's error shape, the person the
  # agent was answering gets ONE system line (deduped by ReplyFailure).
  defp refuse(conn, agent, code) do
    {status, type, cause} = Map.fetch!(@refusals, code)
    Logger.info("[agent_llm_relay] refused #{code} agent=#{agent.id}")
    _ = ReplyFailure.notify_pending(agent.id, cause, fn -> notice_details(code) end)
    anthropic_error(conn, status, type, Map.fetch!(@messages, cause))
  end

  # What the chat line needs to be rendered per role later (stage 4): the
  # gateway code, and for the monthly limit the limit and whether it is at
  # the owner's ceiling, read once, when the notice is posted.
  defp notice_details(:monthly_cap_reached) do
    base = %{"code" => "monthly_cap_reached"}

    case AgentUsage.balance() do
      {:ok, %{"monthly_limit_millicredits" => limit} = balance} when is_integer(limit) ->
        Map.merge(base, %{
          "limit_millicredits" => limit,
          "at_ceiling" => PlatformWeb.AgentUsageCopy.at_ceiling?(balance)
        })

      _ ->
        base
    end
  end

  defp notice_details(:agent_paused) do
    cfg = AgentGuard.config()

    %{
      "code" => "agent_paused",
      "max_millicredits" => cfg[:max_millicredits],
      "window_s" => cfg[:window_s]
    }
  end

  defp notice_details(code), do: %{"code" => Atom.to_string(code)}

  defp pin_model(raw, agent) do
    model = get_in(agent.metadata, ["usage", "model"])

    case Jason.decode(raw) do
      {:ok, %{} = body} -> {:ok, Jason.encode!(Map.put(body, "model", model))}
      _ -> {:error, :invalid_json}
    end
  end

  # ── Forward and stream ────────────────────────────────────────────────

  defp forward(conn, agent, kind, url, token, body) do
    headers = [
      {"authorization", "Bearer " <> token},
      {"content-type", "application/json"},
      {"anthropic-version", header(conn, "anthropic-version") || @anthropic_version},
      {"x-burrow-agent-ref", agent.id}
    ]

    headers =
      case header(conn, "anthropic-beta") do
        nil -> headers
        beta -> [{"anthropic-beta", beta} | headers]
      end

    initial = %{conn: conn, started: false, tap: "", raw: [], raw_size: 0, start: %{}, delta: %{}}

    into = fn {:data, data}, {req, resp} ->
      state = Map.get(resp.private, :relay, initial)
      {:cont, {req, Req.Response.put_private(resp, :relay, on_data(state, resp, data))}}
    end

    case Req.post(req(), url: url, body: body, headers: headers, into: into) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        state = Map.get(resp.private, :relay, initial)
        conn = finish_ok(state, resp)
        _ = Gateway.impl().clear_refusal()
        if kind == :messages, do: settle(agent, state)
        UsageNotices.maybe_check()
        conn

      {:ok, %Req.Response{} = resp} ->
        state = Map.get(resp.private, :relay, initial)
        gateway_error(conn, agent, resp, IO.iodata_to_binary(state.raw))

      {:error, _exception} ->
        Logger.warning("[agent_llm_relay] gateway unreachable agent=#{agent.id}")
        anthropic_error(conn, 502, "api_error", "The model service is unreachable.")
    end
  end

  # A 2xx streams straight through to the agent; anything else is held to
  # be read as a refusal.
  defp on_data(state, %Req.Response{status: status} = resp, data) when status in 200..299 do
    state = if state.started, do: state, else: start_stream(state, resp)

    conn =
      case Plug.Conn.chunk(state.conn, data) do
        {:ok, conn} -> conn
        # The agent went away: keep draining so the usage is still tapped.
        {:error, _} -> state.conn
      end

    tap_usage(%{state | conn: conn}, data)
  end

  defp on_data(state, _resp, data) do
    if state.raw_size < @max_tap,
      do: %{state | raw: [state.raw, data], raw_size: state.raw_size + byte_size(data)},
      else: state
  end

  defp start_stream(state, resp) do
    conn =
      case Req.Response.get_header(resp, "content-type") do
        [type | _] -> Plug.Conn.put_resp_header(state.conn, "content-type", type)
        [] -> state.conn
      end

    %{state | conn: Plug.Conn.send_chunked(conn, resp.status), started: true}
  end

  defp finish_ok(%{started: true, conn: conn}, _resp), do: conn

  defp finish_ok(%{conn: conn}, resp) do
    # An empty 2xx body: nothing was streamed.
    Plug.Conn.send_resp(conn, resp.status, "")
  end

  # Usage tap: SSE `data:` lines (message_start, message_delta) or, for a
  # non-streaming answer, the JSON body's `usage`.
  defp tap_usage(state, data) do
    buffer = state.tap <> data

    {lines, rest} =
      case String.split(buffer, "\n") do
        [single] -> {[], single}
        parts -> {Enum.drop(parts, -1), List.last(parts)}
      end

    state = Enum.reduce(lines, state, &tap_line/2)
    rest = if byte_size(rest) > @max_tap, do: "", else: rest
    %{state | tap: rest}
  end

  defp tap_line("data:" <> json, state) do
    case Jason.decode(String.trim(json)) do
      {:ok, %{"type" => "message_start", "message" => %{"usage" => %{} = usage}}} ->
        %{state | start: usage}

      {:ok, %{"type" => "message_delta", "usage" => %{} = usage}} ->
        %{state | delta: Map.merge(state.delta, usage)}

      _ ->
        state
    end
  end

  defp tap_line(_line, state), do: state

  defp final_usage(state) do
    usage = Map.merge(state.start, state.delta)

    if usage == %{} do
      case Jason.decode(state.tap) do
        {:ok, %{"usage" => %{} = json_usage}} -> json_usage
        _ -> %{}
      end
    else
      usage
    end
  end

  defp settle(agent, state) do
    usage = final_usage(state)
    model = AgentUsage.model(get_in(agent.metadata, ["usage", "model"]))

    millicredits = AgentUsage.estimate_millicredits(usage, model, micros_per_credit(model))

    _ = AgentGuard.record(agent, millicredits)
    :ok
  end

  # The rate the ledger uses for this model's prices, from the gateway's
  # /models (stage 5); the guard's config is only the fallback.
  defp micros_per_credit(%{"micros_per_credit" => n}) when is_integer(n) and n > 0, do: n
  defp micros_per_credit(_model), do: AgentGuard.config()[:micros_per_credit]

  defp gateway_error(conn, agent, resp, body) do
    code = refusal_code(body)
    if code, do: Gateway.impl().record_refusal(code, refusal_details(body))

    if code && Map.has_key?(@refusals, code) do
      refuse(conn, agent, code)
    else
      Logger.warning("[agent_llm_relay] gateway status=#{resp.status} agent=#{agent.id}")

      # The provider's own Anthropic-shaped errors pass through as they are;
      # anything else from the gateway (e.g. its `{"error": {"code":
      # "provider_error"}}`) is put in Anthropic's shape for the harness.
      if anthropic_error?(body),
        do: passthrough(conn, resp.status, resp, body),
        else:
          anthropic_error(
            conn,
            resp.status,
            error_type(resp.status),
            "The model service returned an error."
          )
    end
  end

  defp anthropic_error?(body) do
    match?({:ok, %{"type" => "error", "error" => %{"type" => _}}}, Jason.decode(body))
  end

  defp error_type(400), do: "invalid_request_error"
  defp error_type(401), do: "authentication_error"
  defp error_type(403), do: "permission_error"
  defp error_type(404), do: "not_found_error"
  defp error_type(413), do: "request_too_large"
  defp error_type(429), do: "rate_limit_error"
  defp error_type(529), do: "overloaded_error"
  defp error_type(_), do: "api_error"

  defp passthrough(conn, status, resp, body) do
    conn =
      case Req.Response.get_header(resp, "content-type") do
        [type | _] -> put_resp_content_type(conn, type, nil)
        [] -> conn
      end

    send_resp(conn, status, body)
  end

  defp refusal_code(body) do
    codes = Gateway.impl().refusal_codes()

    case Jason.decode(body) do
      {:ok, %{"error" => %{"code" => code}}} when is_binary(code) -> Map.get(codes, code)
      {:ok, %{"error" => code}} when is_binary(code) -> Map.get(codes, code)
      _ -> nil
    end
  end

  # The gateway's `mode` (monthly_cap_reached always carries one).
  defp refusal_details(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"mode" => mode}}} when is_binary(mode) -> %{"mode" => mode}
      _ -> %{}
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  defp authenticate(conn) do
    presented =
      case {get_req_header(conn, "authorization"), get_req_header(conn, "x-api-key")} do
        {["Bearer " <> token | _], _} -> String.trim(token)
        {_, [key | _]} -> String.trim(key)
        _ -> nil
      end

    RelayKey.verify(presented)
  end

  defp unauthorized(conn),
    do: anthropic_error(conn, 401, "authentication_error", "Invalid relay key.")

  defp anthropic_error(conn, status, type, message) do
    conn
    |> put_status(status)
    |> json(%{type: "error", error: %{type: type, message: message}})
  end

  defp header(conn, name) do
    case get_req_header(conn, name) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp req do
    [
      retry: false,
      decode_body: false,
      compressed: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: 10_000]
    ]
    |> Keyword.merge(Application.get_env(:platform, :agent_llm_relay_req_options, []))
    |> Req.new()
  end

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
end
