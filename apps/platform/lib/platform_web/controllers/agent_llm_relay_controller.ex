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

  ## Which calls count for the guard (task 01a29bff)

  Every admitted call gets one verdict, before the engine has its whole answer,
  so its next try never meets its own last one. Judged by what the GATEWAY
  sent, never by what the engine is then given:

    * free (`AgentGuard.failed/2`): anything but a 2xx, whatever the code or
      status, since the gateway charges for none of them; an unreachable
      gateway or a timeout; and core's own answers after the guard (a body that
      is too large, unreadable or not JSON, `previous_response_id`, no route),
      where nothing was sent;
    * counted (`AgentGuard.counted/1`): a 2xx as soon as it reported usage, or
      once it ended properly: `message_stop`, `response.completed`,
      `response.incomplete`, or the end of an answer that is not SSE;
    * free too: a stream that broke or just ended with neither. An outage at the
      provider often looks like that.

  A Gemini call is counted by its usage alone: its stream has no closing event,
  and one that ends early looks like one that ends. Its verdict covers all of its
  tries together (`PlatformWeb.GeminiRelayCall`).

  Known and accepted, as the monthly limit at the gateway bounds both:

    * a stream that reported no usage and was charged later (the gateway may
      look an OpenRouter cost up afterwards) does not count;
    * a 2xx JSON answer that breaks off does not count either, although the
      gateway may have charged it before the connection to core broke. Rare.

  An agent whose calls keep failing WAITS a few minutes (`AgentGuard`'s
  moduledoc). Its calls are then refused without a gateway call: with the code
  the gateway refused the last one with, else `gateway_provider_unavailable`.
  Codex and a Gemini agent get their empty turn. Claude Code gets the refusal's status with
  `x-should-retry: false`: 2.1.354 stops at once on a 503 with it, and tries 11
  times over 3 minutes without it.

  ## Refusals

  A refusal answers in Anthropic's error shape, `{"type": "error",
  "error": {"type": ..., "message": <plain line>}}`, for the harness, and
  posts one system line in chat under each message the refused call belongs
  to (`Platform.Chat.ReplyFailure.notify_refused/4`, task 01a29c15). No
  message is re-sent automatically.

  WHICH MESSAGES. Every engine is handed a chat message inside
  `<channel ... message_id="<uuid>" ...>` and sends that on, so the request
  body names the messages the call is about. `read_all/2`, which every route's
  body passes, collects those ids; the same rule then serves every route:

    * the body was read: the waiting messages whose ids it carries. Older ids
      in the conversation are harmless, as only a message still waiting for
      this agent counts. A call that names none is the agent's own work and
      tells nobody; a message queued behind it is told when its own turn is
      refused;
    * core refused before reading the body (`agent_paused`,
      `agent_usage_off`): every message waiting for the agent, because none of
      its calls can succeed until someone acts. The body is not read for this.
      A WAITING agent's body is read: the wait ends by itself, so a message
      queued behind this one may still be answered.

  KNOWN LIMIT: when an engine compacts its conversation in the middle of a
  turn and the tag is lost, that message is not matched. It falls to the
  no-reply watchdog.

  ## Codex: the OpenAI Responses route (task 01a22e45 stage 3)

  A metered agent on an `openai_responses` model runs Codex, logged in by
  the agent host with its own `brk_` key (on stdin) and pointed here with
  `openai_base_url = <core_url>/api/agents/llm/openai/v1`:

    * `POST /api/agents/llm/openai/v1/responses`

  Same plug, same key check, same order as `/messages`: key -> agent
  metered, on Codex, not paused -> `metered_available?/0` -> guard -> the
  body's `model` pinned to the agent's model, `store` forced `false`, a
  `previous_response_id` refused 400 (the gateway is stateless) -> streamed
  to `<gateway>/openai/v1/responses` with the `bgw_` and the agent ref ->
  the SSE passes through while the terminal `response.completed` /
  `response.incomplete` usage (and an OpenRouter row's `usage.cost`) is
  tapped for the guard. A usage refusal (the gateway's 402 limit or
  credits, 503 provider outage, 404 not set up, or core's own pause and
  usage-off checks) posts the same chat lines and answers Codex with a
  CLEAN, EMPTY turn (task 01a22e45 stage 5): HTTP 200, an SSE
  `response.created` then `response.completed` with no output and zero
  usage. An HTTP error made Codex 0.162.0 retry (5 requests) and then fail
  the turn, and burrow-cli's Codex bridge posts a failed turn's error text
  in the agent's own voice, relay URL and request id included; the canvas
  (01a22e27) says a refusal never appears in the agent's voice. Codex
  0.162.0 (codex-rs/codex-api/src/sse/responses.rs) parses
  `response.completed` as `{id, usage?, end_turn?}`; with no output item
  and no `end_turn: false` the turn ends with nothing to say
  (codex-rs/core/src/session/turn.rs), and the bridge posts only for a
  `failed` turn. `response.incomplete` is not used: Codex treats any reason
  but `interrupted` as a stream error. Codex 0.162.0 makes no `/models` call (measured, agent-host
  test/fixtures/codex-relay-0.162.0.txt), so none is served; its
  WebSocket upgrade try (GET `/responses`) gets the router's 404 and Codex
  falls back to HTTPS POST.

  A gateway refusal that names the provider (`provider_label`, burrow-cloud
  task 01a22e45 stage 1) stores it on the chat notice's details, so the
  line can name the provider whose service is down.

  ## Gemini: Google's generateContent route (task 01a29ad3 stage 4)

  A metered agent on a `gemini_generate_content` model runs the
  `openai_compatible` harness with its engine on Google's own wire, pointed
  here with `<core_url>/api/agents/llm/google/v1beta`:

    * `POST /api/agents/llm/google/v1beta/models/<model>:streamGenerateContent`
      (or `:generateContent`)

  Same order: key -> agent metered, on that harness, its model not known to be
  on another wire (else 403) -> action -> not paused -> `metered_available?/0`
  -> guard -> body. The model in the path is replaced by the agent's own. Only
  `alt=sse` of the query is sent on, and none of the engine's headers.

  Which agent this is comes from its runtime row and the gateway's model row,
  NEVER from `AgentUsage.harness_for/1`: that asks the connected agent host,
  and a host that is away for a moment must not cut a running agent off. A
  model the gateway no longer lists is let through, for the gateway to refuse
  in its own words.

  What the engine and the person get, so that a person reads one line under
  their message, never two and never none (WHICH MESSAGES above holds here too:
  the engine's bridge puts the same tag in its request):

    * a usage refusal (`refusals/0`): the system line, and an empty,
      finished turn (HTTP 200, one chunk). The engine makes no second request
      and its bridge posts nothing;
    * `provider_error` with `provider_status` 429 or 5xx: two retries
      (`PlatformWeb.GeminiRelayCall`), then the `gateway_provider_unavailable`
      line and the empty turn;
    * every other `provider_error` (Burrow's own key refused: 400, 401, 403; or
      no `provider_status`: the request may have been billed), an unreachable
      gateway, and any answer not named here: no retry, same line, empty turn;
    * a request the provider or the gateway calls wrong (400 `invalid_request`,
      or Google's own 4xx): HTTP 400 with core's own words. The engine does not
      retry it, and the bridge posts "I can't reach my model right now." The
      provider's text stops here;
    * a stream that breaks after its first byte just ends. The bridge says so.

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
  alias PlatformWeb.GeminiRelayCall

  @max_body 32 * 1024 * 1024
  @max_tap 1024 * 1024
  @timeout_ms 600_000
  @anthropic_version "2023-06-01"
  @gemini_actions ~w(streamGenerateContent generateContent)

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

  # conn.private keys: the key check's result, and the ids of the chat
  # messages the request body carried.
  @agent :agent_llm_relay_agent
  @carried :agent_llm_relay_carried

  plug(:verify_key)

  @doc "The refusal table: gateway code -> {status, error type, chat cause}."
  def refusals, do: @refusals

  # ── Actions ───────────────────────────────────────────────────────────

  def messages(conn, _params), do: relay(conn, "/anthropic/v1/messages", :messages)

  def count_tokens(conn, _params),
    do: relay(conn, "/anthropic/v1/messages/count_tokens", :count_tokens)

  def responses(conn, _params) do
    case authenticate(conn) do
      {:ok, agent} ->
        responses_for(conn, agent)

      :error ->
        openai_error(conn, 401, "invalid_request_error", "invalid_api_key", "Invalid relay key.")
    end
  end

  def gemini(conn, %{"model_action" => model_action}) do
    case authenticate(conn) do
      {:ok, agent} -> gemini_for(conn, agent, model_action)
      :error -> gemini_error(conn, 401, "invalid_api_key", "Invalid relay key.")
    end
  end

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
         {:ok, call} <- admit(agent) do
      relay_admitted(conn, agent, call, path, kind)
    else
      {:waiting, code} -> refuse_waiting(conn, agent, code, :anthropic)
      {:refuse, code} -> refuse(conn, agent, code)
    end
  end

  # From here on the call has its place in the guard's count, and every end
  # gives it one verdict (see the moduledoc).
  defp relay_admitted(conn, agent, call, path, kind) do
    with {:ok, raw, conn} <- read_all(conn, []),
         {:ok, body} <- pin_model(raw, agent),
         {:gateway, base_url, token} <- route() do
      forward(conn, agent, call, kind, String.trim_trailing(base_url, "/") <> path, token, body)
    else
      not_sent ->
        AgentGuard.failed(call)
        relay_not_sent(conn, agent, not_sent)
    end
  end

  defp relay_not_sent(conn, agent, {:refuse, code}), do: refuse(conn, agent, code)

  defp relay_not_sent(_conn, _agent, {:error, :too_large, conn}),
    do: anthropic_error(conn, 413, "request_too_large", "Request body is too large.")

  defp relay_not_sent(_conn, _agent, {:error, :read_failed, conn}),
    do: anthropic_error(conn, 400, "invalid_request_error", "Request body is unreadable.")

  defp relay_not_sent(conn, _agent, {:error, :invalid_json}),
    do: anthropic_error(conn, 400, "invalid_request_error", "Request body must be a JSON object.")

  # Codex's route: the same order as `relay_for/4`, plus the harness check
  # and the stateless body rules, before ANY gateway call.
  defp responses_for(conn, agent) do
    with :ok <- codex(agent),
         :ok <- not_paused(agent),
         :ok <- available(),
         {:ok, call} <- admit(agent) do
      responses_admitted(conn, agent, call)
    else
      {:waiting, code} ->
        refuse_waiting(conn, agent, code, :openai)

      {:refuse, code} ->
        refuse(conn, agent, code, :openai)

      :not_codex ->
        openai_error(
          conn,
          403,
          "permission_error",
          "wrong_route",
          "This agent's model is not served on this route."
        )
    end
  end

  defp responses_admitted(conn, agent, call) do
    with {:ok, raw, conn} <- read_all(conn, []),
         {:ok, body} <- pin_responses(raw, agent),
         {:gateway, base_url, token} <- route() do
      url = String.trim_trailing(base_url, "/") <> "/openai/v1/responses"
      forward(conn, agent, call, :responses, url, token, body)
    else
      not_sent ->
        AgentGuard.failed(call)
        responses_not_sent(conn, agent, not_sent)
    end
  end

  defp responses_not_sent(conn, agent, {:refuse, code}), do: refuse(conn, agent, code, :openai)

  defp responses_not_sent(conn, _agent, :previous_response_id) do
    openai_error(
      conn,
      400,
      "invalid_request_error",
      "previous_response_id_unsupported",
      "previous_response_id is not supported: send the whole conversation."
    )
  end

  defp responses_not_sent(_conn, _agent, {:error, :too_large, conn}) do
    openai_error(
      conn,
      413,
      "invalid_request_error",
      "request_too_large",
      "Request body is too large."
    )
  end

  defp responses_not_sent(_conn, _agent, {:error, :read_failed, conn}) do
    openai_error(
      conn,
      400,
      "invalid_request_error",
      "unreadable_body",
      "Request body is unreadable."
    )
  end

  defp responses_not_sent(conn, _agent, {:error, :invalid_json}) do
    openai_error(
      conn,
      400,
      "invalid_request_error",
      "invalid_json",
      "Request body must be a JSON object."
    )
  end

  defp codex(agent) do
    case Platform.Agents.NativeAgents.get_managed_runtime(agent) do
      %{harness: "codex"} -> :ok
      _ -> :not_codex
    end
  end

  # The agent's model, `store: false`; a `previous_response_id` is refused
  # (the gateway keeps no response state).
  defp pin_responses(raw, agent) do
    model = get_in(agent.metadata, ["usage", "model"])

    case Jason.decode(raw) do
      {:ok, %{"previous_response_id" => id}} when not is_nil(id) ->
        :previous_response_id

      {:ok, %{} = body} ->
        {:ok, body |> Map.put("model", model) |> Map.put("store", false) |> Jason.encode!()}

      _ ->
        {:error, :invalid_json}
    end
  end

  # The Gemini route: the same order again. The harness and the model's wire
  # are read directly (see the moduledoc on `harness_for/1`).
  defp gemini_for(conn, agent, model_action) do
    with :ok <- gemini_agent(agent),
         {:ok, action} <- gemini_action(model_action),
         :ok <- not_paused(agent),
         :ok <- available(),
         {:ok, call} <- admit(agent) do
      gemini_admitted(conn, agent, call, action, model_action)
    else
      {:waiting, code} ->
        refuse_waiting(conn, agent, code, gemini_dialect(model_action))

      {:refuse, code} ->
        refuse(conn, agent, code, gemini_dialect(model_action))

      :not_gemini ->
        gemini_error(
          conn,
          403,
          "wrong_route",
          "This agent's model is not served on this route."
        )

      :unsupported_action ->
        gemini_error(conn, 404, "unsupported_action", "This action is not supported.")
    end
  end

  defp gemini_admitted(conn, agent, call, action, model_action) do
    with {:ok, raw, conn} <- read_all(conn, []),
         {:ok, %{}} <- Jason.decode(raw),
         {:gateway, base_url, token} <- route() do
      forward_gemini(conn, agent, call, action, base_url, token, raw)
    else
      not_sent ->
        AgentGuard.failed(call)
        gemini_not_sent(conn, agent, model_action, not_sent)
    end
  end

  defp gemini_not_sent(conn, agent, model_action, {:refuse, code}),
    do: refuse(conn, agent, code, gemini_dialect(model_action))

  defp gemini_not_sent(_conn, _agent, _model_action, {:error, :too_large, conn}),
    do: gemini_error(conn, 413, "request_too_large", "Request body is too large.")

  defp gemini_not_sent(_conn, _agent, _model_action, {:error, :read_failed, conn}),
    do: gemini_error(conn, 400, "unreadable_body", "Request body is unreadable.")

  defp gemini_not_sent(conn, _agent, _model_action, _not_an_object),
    do: gemini_error(conn, 400, "invalid_json", "Request body must be a JSON object.")

  defp gemini_agent(agent) do
    with %{harness: "openai_compatible"} <-
           Platform.Agents.NativeAgents.get_managed_runtime(agent),
         true <- AgentUsage.model(usage_model(agent)) |> gemini_model?() do
      :ok
    else
      _ -> :not_gemini
    end
  end

  # No row: usage is off, the list could not be read, or the model left it.
  defp gemini_model?(nil), do: true
  defp gemini_model?(model), do: AgentUsage.gemini_wire?(model)

  # `<model>:<action>`. The model named here is ignored: the agent's own is used.
  defp gemini_action(model_action) do
    action = model_action |> String.split(":") |> List.last()
    if action in @gemini_actions, do: {:ok, action}, else: :unsupported_action
  end

  defp gemini_dialect(model_action) do
    if gemini_action(model_action) == {:ok, "generateContent"},
      do: :gemini_json,
      else: :gemini
  end

  defp usage_model(agent), do: get_in(agent.metadata, ["usage", "model"])

  defp not_paused(agent) do
    if AgentGuard.paused?(agent), do: {:refuse, :agent_paused}, else: :ok
  end

  defp available do
    if AgentUsage.metered_available?(), do: :ok, else: {:refuse, :agent_usage_off}
  end

  defp admit(agent) do
    case AgentGuard.admit(agent) do
      {:ok, call} -> {:ok, call}
      {:error, :agent_paused} -> {:refuse, :agent_paused}
      {:error, {:waiting, code}} -> {:waiting, code}
    end
  end

  defp route do
    case Gateway.impl().resolve() do
      {:gateway, _base, _token} = route -> route
      _ -> {:refuse, :agent_usage_off}
    end
  end

  # One refusal: the harness gets its route's answer, and each person whose
  # message the call belongs to gets a system line (deduped by ReplyFailure).
  defp refuse(conn, agent, code, dialect \\ :anthropic, extra \\ %{}) do
    {status, type, cause} = Map.fetch!(@refusals, code)
    scope = refusal_scope(conn)
    details = fn -> Map.merge(notice_details(code), extra) end
    told = ReplyFailure.notify_refused(agent.id, cause, details, scope)

    Logger.info(
      "[agent_llm_relay] refused #{code} agent=#{agent.id} carried=#{carried_count(scope)} " <>
        "lines=#{Enum.count(told, &match?({:ok, _}, &1))}"
    )

    message = Map.fetch!(@messages, cause)

    case dialect do
      :anthropic -> anthropic_error(conn, status, type, message)
      :openai -> responses_refusal(conn, code)
      :gemini -> gemini_empty_turn(conn)
      :gemini_json -> json(conn, gemini_empty_answer())
    end
  end

  # An empty, finished Gemini answer: the engine ends the turn with nothing to
  # say, and its bridge posts nothing.
  defp gemini_empty_answer do
    %{
      "candidates" => [
        %{
          "content" => %{"role" => "model", "parts" => [%{"text" => ""}]},
          "finishReason" => "STOP",
          "index" => 0
        }
      ],
      "usageMetadata" => %{
        "promptTokenCount" => 0,
        "cachedContentTokenCount" => 0,
        "candidatesTokenCount" => 0,
        "thoughtsTokenCount" => 0,
        "totalTokenCount" => 0
      }
    }
  end

  defp gemini_empty_turn(conn) do
    body = "data: #{Jason.encode!(gemini_empty_answer())}\n\n"

    # The 200 may be out already (`GeminiRelayCall`, a slow answer).
    if conn.state == :chunked do
      case Plug.Conn.chunk(conn, body) do
        {:ok, conn} -> conn
        {:error, _} -> conn
      end
    else
      conn
      |> put_resp_content_type("text/event-stream", nil)
      |> put_resp_header("cache-control", "no-cache")
      |> send_resp(200, body)
    end
  end

  # The agent waits (see the moduledoc). Only the messages this call carries are
  # told; when the body cannot be read, nobody is.
  defp refuse_waiting(conn, agent, code, dialect) do
    conn =
      case read_all(conn, []) do
        {:ok, _raw, conn} -> conn
        {:error, _reason, conn} -> put_private(conn, @carried, [])
      end

    code = code || :gateway_provider_unavailable
    Logger.info("[agent_llm_relay] waiting agent=#{agent.id} code=#{code}")

    conn =
      if dialect == :anthropic, do: put_resp_header(conn, "x-should-retry", "false"), else: conn

    refuse(conn, agent, code, dialect)
  end

  # The messages the call carried once its body was read, even when there are
  # none; else every waiting message (see the moduledoc). A refusal by
  # `route/0` comes with the conn from before the body was read: also `:all`.
  defp refusal_scope(conn) do
    case conn.private do
      %{@carried => ids} -> {:carried, ids}
      _ -> :all
    end
  end

  defp carried_count({:carried, ids}), do: length(ids)
  defp carried_count(:all), do: "unread"

  # Codex's refusal answer: a well-formed, empty, completed turn (see the
  # moduledoc). The refusal itself reaches the person as the system line.
  defp responses_refusal(conn, code) do
    id = "resp_refused_" <> Ecto.UUID.generate()

    response = %{
      "id" => id,
      "object" => "response",
      "status" => "completed",
      "output" => [],
      "usage" => %{
        "input_tokens" => 0,
        "input_tokens_details" => %{"cached_tokens" => 0},
        "output_tokens" => 0,
        "output_tokens_details" => %{"reasoning_tokens" => 0},
        "total_tokens" => 0
      },
      "metadata" => %{"burrow_refusal" => Atom.to_string(code)}
    }

    created = %{response | "status" => "in_progress", "usage" => nil}

    body =
      sse("response.created", %{"type" => "response.created", "response" => created}) <>
        sse("response.completed", %{"type" => "response.completed", "response" => response})

    conn
    |> put_resp_content_type("text/event-stream", nil)
    |> put_resp_header("cache-control", "no-cache")
    |> send_resp(200, body)
  end

  defp sse(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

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

  # ── Gemini: forward, and what each failure becomes ────────────────────

  defp forward_gemini(conn, agent, admitted, action, base_url, token, body) do
    stream? = action == "streamGenerateContent"
    # The parsers, which fetch the query elsewhere, stay out of these routes.
    conn = fetch_query_params(conn)
    model = URI.encode(usage_model(agent), &URI.char_unreserved?/1)
    query = if stream? and conn.query_params["alt"] == "sse", do: "?alt=sse", else: ""

    call = %{
      url:
        String.trim_trailing(base_url, "/") <>
          "/google/v1beta/models/#{model}:#{action}#{query}",
      # Nothing of the engine's own headers, its `accept` above all: the
      # gateway's routes take JSON only.
      headers: [
        {"authorization", "Bearer " <> token},
        {"content-type", "application/json"},
        {"x-burrow-agent-ref", agent.id}
      ],
      body: body,
      stream?: stream?,
      agent_id: agent.id
    }

    dialect = if stream?, do: :gemini, else: :gemini_json

    result = GeminiRelayCall.run(conn, call, &gemini_outcome/2)
    gemini_verdict(admitted, result)

    case result do
      {:ok, conn, usage} ->
        _ = Gateway.impl().clear_refusal()
        settle_gemini(agent, usage)
        UsageNotices.maybe_check()
        conn

      {:error, conn, {:refusal, code}, raw} ->
        Gateway.impl().record_refusal(code, refusal_details(raw))
        refuse(conn, agent, code, dialect, refusal_provider(raw))

      # The 200 is out already, so there is no status left to give.
      {:error, %{state: :unset} = conn, :bad_request, raw} ->
        Logger.warning(
          "[agent_llm_relay] model request refused #{bad_request_hint(raw)} agent=#{agent.id}"
        )

        gemini_error(conn, 400, "invalid_request", "The model service refused this request.")

      {:error, conn, reason, raw} ->
        Logger.warning(
          "[agent_llm_relay] provider unavailable reason=#{reason} " <>
            "provider_status=#{inspect(provider_status(raw))} agent=#{agent.id}"
        )

        refuse(conn, agent, :gateway_provider_unavailable, dialect, refusal_provider(raw))
    end
  end

  # One verdict for one admitted call, however many tries it took (see the
  # moduledoc).
  defp gemini_verdict(admitted, {:ok, _conn, usage}) when usage != %{},
    do: AgentGuard.counted(admitted)

  defp gemini_verdict(admitted, {:error, _conn, {:refusal, code}, _raw}),
    do: AgentGuard.failed(admitted, code)

  defp gemini_verdict(admitted, _free), do: AgentGuard.failed(admitted)

  # The gateway's own errors have a STRING in `error.code`, Google's a NUMBER.
  defp gemini_outcome(status, raw) do
    case {error_code(raw), refusal_code(raw)} do
      {_, code} when is_map_key(@refusals, code) ->
        {:refusal, code}

      {"provider_error", _} ->
        case provider_status(raw) do
          n when n == 429 or n in 500..599 -> :retry
          _ -> :provider_failed
        end

      {"invalid_request", _} ->
        :bad_request

      # Google's word on the REQUEST. Its words on the key, the account or the
      # quota are Burrow's to fix, not the agent's.
      {n, _} when is_integer(n) and status in 400..499 and status not in [401, 402, 403, 429] ->
        :bad_request

      _ ->
        :provider_failed
    end
  end

  defp error_code(raw) do
    case Jason.decode(raw) do
      {:ok, %{"error" => %{"code" => code}}} -> code
      _ -> nil
    end
  end

  defp provider_status(raw) do
    case Jason.decode(raw) do
      {:ok, %{"error" => %{"provider_status" => n}}} when is_integer(n) -> n
      _ -> nil
    end
  end

  # For the log: which field, or Google's status word. Never its message, which
  # can quote the conversation.
  defp bad_request_hint(raw) do
    error =
      case Jason.decode(raw) do
        {:ok, %{"error" => %{} = error}} -> error
        _ -> %{}
      end

    for key <- ~w(field content_type status),
        value = error[key],
        is_binary(value) and value =~ ~r/\A[A-Za-z0-9_.\[\]-]{1,80}\z/ do
      "#{key}=#{value}"
    end
    |> Enum.join(" ")
  end

  defp settle_gemini(agent, usage) do
    model = AgentUsage.model(usage_model(agent))

    _ =
      AgentGuard.record(
        agent,
        AgentUsage.estimate_gemini_millicredits(usage, model, micros_per_credit(model))
      )

    :ok
  end

  # ── Forward and stream ────────────────────────────────────────────────

  defp forward(conn, agent, call, kind, url, token, body) do
    headers = forward_headers(conn, kind, token, agent)

    initial = %{
      conn: conn,
      call: call,
      started: false,
      tap: "",
      raw: [],
      raw_size: 0,
      start: %{},
      delta: %{},
      responses: nil
    }

    into = fn {:data, data}, {req, resp} ->
      state = Map.get(resp.private, :relay, initial)
      {:cont, {req, Req.Response.put_private(resp, :relay, on_data(state, resp, data))}}
    end

    case Req.post(req(), url: url, body: body, headers: headers, into: into) do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        state = Map.get(resp.private, :relay, initial)
        # `tap_line/2` has counted an SSE answer that cost something already.
        if sse?(resp), do: AgentGuard.failed(call), else: AgentGuard.counted(call)
        conn = finish_ok(state, resp)
        _ = Gateway.impl().clear_refusal()
        if kind in [:messages, :responses], do: settle(agent, kind, state)
        UsageNotices.maybe_check()
        conn

      {:ok, %Req.Response{} = resp} ->
        state = Map.get(resp.private, :relay, initial)
        body = IO.iodata_to_binary(state.raw)
        code = refusal_code(body)
        AgentGuard.failed(call, if(is_map_key(@refusals, code), do: code))
        gateway_error(conn, agent, kind, resp, body)

      # Also a stream that broke: Req hands back nothing of it, but if it had
      # reported usage, `tap_line/2` has counted it already.
      {:error, _exception} ->
        AgentGuard.failed(call)
        Logger.warning("[agent_llm_relay] gateway unreachable agent=#{agent.id}")
        unreachable(conn, kind)
    end
  end

  defp unreachable(conn, :responses),
    do:
      openai_error(
        conn,
        502,
        "server_error",
        "gateway_unreachable",
        "The model service is unreachable."
      )

  defp unreachable(conn, _kind),
    do: anthropic_error(conn, 502, "api_error", "The model service is unreachable.")

  defp forward_headers(_conn, :responses, token, agent) do
    [
      {"authorization", "Bearer " <> token},
      {"content-type", "application/json"},
      {"x-burrow-agent-ref", agent.id}
    ]
  end

  defp forward_headers(conn, _kind, token, agent) do
    headers = [
      {"authorization", "Bearer " <> token},
      {"content-type", "application/json"},
      {"anthropic-version", header(conn, "anthropic-version") || @anthropic_version},
      {"x-burrow-agent-ref", agent.id}
    ]

    case header(conn, "anthropic-beta") do
      nil -> headers
      beta -> [{"anthropic-beta", beta} | headers]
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

  defp sse?(resp) do
    resp
    |> Req.Response.get_header("content-type")
    |> Enum.any?(&(&1 |> String.downcase() |> String.starts_with?("text/event-stream")))
  end

  defp finish_ok(%{started: true, conn: conn}, _resp), do: conn

  defp finish_ok(%{conn: conn}, resp) do
    # An empty 2xx body: nothing was streamed.
    Plug.Conn.send_resp(conn, resp.status, "")
  end

  # Usage tap: SSE `data:` lines (message_start, message_delta) or, for a
  # non-streaming answer, the JSON body's `usage`. The first usage, or the
  # stream's proper end, is also the guard's verdict, given here because this
  # state is lost when the stream breaks later.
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
        AgentGuard.counted(state.call)
        %{state | start: usage}

      {:ok, %{"type" => "message_delta", "usage" => %{} = usage}} ->
        AgentGuard.counted(state.call)
        %{state | delta: Map.merge(state.delta, usage)}

      {:ok, %{"type" => "message_stop"}} ->
        AgentGuard.counted(state.call)
        state

      # OpenAI Responses: usage only on the terminal event.
      {:ok, %{"type" => type} = event} when type in ["response.completed", "response.incomplete"] ->
        AgentGuard.counted(state.call)

        case event do
          %{"response" => %{"usage" => %{} = usage}} -> %{state | responses: usage}
          _ -> state
        end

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

  defp settle(agent, :responses, state) do
    usage = state.responses || tapped_json_usage(state)
    model = AgentUsage.model(get_in(agent.metadata, ["usage", "model"]))

    millicredits =
      AgentUsage.estimate_responses_millicredits(
        usage,
        model,
        micros_per_credit(model)
      )

    _ = AgentGuard.record(agent, millicredits)
    :ok
  end

  defp settle(agent, _kind, state) do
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

  # A non-streamed Responses answer: the JSON body's `usage`.
  defp tapped_json_usage(state) do
    case Jason.decode(state.tap) do
      {:ok, %{"usage" => %{} = usage}} -> usage
      _ -> %{}
    end
  end

  defp gateway_error(conn, agent, kind, resp, body) do
    code = refusal_code(body)
    if code, do: Gateway.impl().record_refusal(code, refusal_details(body))

    if code && Map.has_key?(@refusals, code) do
      dialect = if kind == :responses, do: :openai, else: :anthropic
      refuse(conn, agent, code, dialect, refusal_provider(body))
    else
      Logger.warning("[agent_llm_relay] gateway status=#{resp.status} agent=#{agent.id}")

      # Responses errors pass through for Codex as they are. The provider's
      # own Anthropic-shaped errors pass through too; anything else from the
      # gateway (e.g. its `{"error": {"code": "provider_error"}}`) is put in
      # Anthropic's shape for Claude Code.
      if kind == :responses or anthropic_error?(body),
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

  # The provider a gateway refusal names (burrow-cloud 01a22e45 stage 1),
  # stored on the chat notice so its line can name the provider.
  defp refusal_provider(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"provider_label" => label} = error}}
      when is_binary(label) and label != "" ->
        %{"provider_label" => label}
        |> then(fn m ->
          case error["provider"] do
            p when is_binary(p) and p != "" -> Map.put(m, "provider", p)
            _ -> m
          end
        end)

      _ ->
        %{}
    end
  end

  # ── Helpers ───────────────────────────────────────────────────────────

  # Checked once per call, for every action. Each action answers its own 401.
  defp verify_key(conn, _opts), do: put_private(conn, @agent, check_key(conn))

  defp authenticate(conn), do: conn.private[@agent] || :error

  # Which header carried the key is logged at debug, never the key: the
  # real Claude Code smoke (task 01a290c5 stage 3,
  # scripts/real-claude-channel-smoke.sh) asserts on this line that Claude
  # Code's metered calls arrive via `x-api-key` (ANTHROPIC_API_KEY), not a
  # Bearer (ANTHROPIC_AUTH_TOKEN).
  defp check_key(conn) do
    {via, presented} =
      case {get_req_header(conn, "authorization"), get_req_header(conn, "x-api-key")} do
        {["Bearer " <> token | _], _} -> {"bearer", String.trim(token)}
        {_, [key | _]} -> {"x-api-key", String.trim(key)}
        _ -> {"none", nil}
      end

    case RelayKey.verify(presented) do
      {:ok, agent} = ok ->
        Logger.debug(
          "[agent_llm_relay] authenticated via=#{via} agent=#{agent.id} path=#{conn.request_path}"
        )

        ok

      other ->
        other
    end
  end

  defp unauthorized(conn),
    do: anthropic_error(conn, 401, "authentication_error", "Invalid relay key.")

  defp anthropic_error(conn, status, type, message) do
    conn
    |> put_status(status)
    |> json(%{type: "error", error: %{type: type, message: message}})
  end

  defp openai_error(conn, status, type, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{type: type, code: code, message: message}})
  end

  # A STRING code, like the gateway's: core's, not Google's.
  defp gemini_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: code, message: message}})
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
    if IO.iodata_length(acc) > @max_body do
      {:error, :too_large, conn}
    else
      raw = IO.iodata_to_binary(acc)
      {:ok, raw, note_carried(conn, raw)}
    end
  end

  # Remember which chat messages this call carries, for `refuse/5`, and that
  # the model has now been given them.
  defp note_carried(conn, raw) do
    ids = carried_message_ids(raw)

    with {:ok, agent} <- authenticate(conn),
         do: ReplyFailure.note_carried(agent.id, ids)

    put_private(conn, @carried, ids)
  end

  @id_attribute "message_id="

  # The `message_id="<uuid>"` attributes in a request body. The body is JSON,
  # so the opening quote may be escaped, at any depth. Whitespace must come
  # before the name, which leaves out `in_reply_to_message_id=`; a JSON field
  # `"message_id": ...` in a tool result has no `=`. A plain search with each
  # id copied out: the body can be 32 MB, and must be neither scanned with a
  # regex nor kept alive by a sub-binary.
  defp carried_message_ids(raw) do
    for {at, length} <- :binary.matches(raw, @id_attribute),
        at > 0 and :binary.at(raw, at - 1) in ~c" \t\r\n",
        {:ok, id} <- [quoted_uuid(binary_part(raw, at + length, byte_size(raw) - at - length))],
        uniq: true,
        do: id
  end

  defp quoted_uuid(<<?\\, rest::binary>>), do: quoted_uuid(rest)

  defp quoted_uuid(<<?", id::binary-size(36), _::binary>>),
    do: if(Platform.UUID.valid?(id), do: {:ok, :binary.copy(id)}, else: :error)

  defp quoted_uuid(_rest), do: :error
end
