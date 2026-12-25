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

  Known and accepted, as the monthly limit at the gateway bounds both:

    * a stream that reported no usage and was charged later (the gateway may
      look an OpenRouter cost up afterwards) does not count;
    * a 2xx JSON answer that breaks off does not count either, although the
      gateway may have charged it before the connection to core broke. Rare.

  An agent whose calls keep failing WAITS a few minutes (`AgentGuard`'s
  moduledoc). Its calls are then refused without a gateway call: with the code
  the gateway refused the last one with, else `gateway_provider_unavailable`.
  Codex gets its empty turn. Claude Code gets the refusal's status with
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

  A refusal in Anthropic's shape carries `x-should-retry: false`: the line is
  posted at the first try, so no later one may answer after it.

  KNOWN LIMIT: when an engine compacts its conversation in the middle of a
  turn and the tag is lost, that message is not matched. It falls to the
  no-reply watchdog.

  ## A conversation that is too large (task 01a2adac)

  An agent sends its whole history with every call, so a call refused for its
  size comes back larger, and the agent falls silent for good, unless the answer
  makes it shorten its history. The gateway gives that answer: its limit (25 MB)
  is below this relay's `@max_body`, which only has to let such a call through.

  Above `@max_body` Codex gets the same answer from here: HTTP 200 and a
  `response.failed` with the code `context_length_exceeded`. The turn ends, and
  Codex shortens the thread before the next one. It ignores that code in an HTTP
  error, and tries a 413 six times. Its request to shorten carries the whole
  thread too and Codex drops nothing from it by itself, so a thread that gets
  past `@max_body` in one step does not come back. Claude Code gets a 413.

  WHO IS TOLD (task 01a29e21). On Codex's route the people of that thread read that
  they can write to the agent elsewhere (`responses_not_sent/3`), and a request that
  Codex calls a turn then ends empty instead. On Claude's, a 413, an unreadable body
  and "overloaded" count as failed calls (below).

  Memory: such a call is held here about three times over, and an install can have
  4 GB for everything. So while one body above `@large` is on its way, the answer to
  the next is that the service is overloaded, before it is kept anywhere
  (`one_large/4`). Both engines try that again by themselves, after `@come_back`
  seconds. Core does not wait itself, because that would come on top of every try.

  Left alone they go on for too long: Codex 0.162.0 makes 30 tries, or 15 to shorten
  its history, Claude Code 2.1.354 makes 11 over 220 s, its own pauses up to 40 s. So
  core ends it, on the first try `@give_up_ms` or more after the first one: Codex gets a
  429, which it does not try again, Claude Code `x-should-retry: false`. Codex tells its
  person itself; for Claude Code core does, at that moment (`own_failure/4`): after 110
  to about 150 s, because a try can come just before `@give_up_ms` and the next 40 s
  later. Never `context_length_exceeded` here: Codex would shorten a history that nothing
  is wrong with. Tried with four agents that need the place for 20 s each: with 4 s
  between tries one gave up, with 8 s all got through.

  A body whose length nobody said may not grow beyond `@large`.

  ## Failed calls on the Claude route (task 01a29c1b)

  Anything else that goes wrong: the gateway cannot be reached, it answers
  `provider_error` or a provider's own error, or a 200 breaks off. Claude Code
  retries most of these, so no line is posted at the first one.
  `Platform.Chat.ReplyFailure.FailedCalls` gets one verdict per call that has
  `tools` and carries a waiting message, beside the guard's, and says when to
  give up. The answer then carries `x-should-retry: false`, which Claude Code
  2.1.354 obeys at once, and the line is in chat.

    * 401, 402, 403: our key or account with the provider. Give up at once, and
      on every call, waited for or not: no retry repairs our account, and Claude
      Code would try the 502 it gets instead 11 times. It gets a 502 because after
      a 401 its screen would read "Please run /login", and the agent be taken for
      one that must sign in;
    * 408, 409, 429, 5xx, an unreachable gateway: give up after a minute;
    * a 200 without its end (`message_stop`, or a JSON answer): the same, but
      with no header left to send;
    * any other 4xx: the engine changes its request and tries again within a
      moment, so the line comes some seconds after the last try.

  The line reads as `gateway_provider_unavailable` for `provider_error` (whatever
  its status: a 402 there is OUR account with the provider, never this install's
  credits), for an unreachable gateway and for the statuses in the first two
  groups, else as `unknown`. The provider's text never leaves the answer to the
  engine. Status and body are otherwise what they were.

  A person whose answer was only begun ("I'll read it", then a tool, then this) is
  told as well, that it couldn't finish: every main call notes what it says of its
  turn (`ReplyFailure.note_turn/3`, task 01a29e21).

  CODEX GETS NO LINE FROM HERE. burrow-cli (0.33.0) posts one itself, as the
  agent, when a Codex turn fails; core's would be the second.

  A stream that breaks after its first bytes is broken off towards the engine
  too. Nothing can be written after them: a second answer would land in the
  middle of the first, and a clean end would pass the piece off as whole.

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

  ## Token rule

  The `bgw_` token is never exposed through any Burrow surface; if an agent
  with root takes it, spend is bounded by the per-install monthly limit.
  It goes from the seam (`Platform.Hosting.AgentUsage.Gateway.resolve/0`)
  into this module's outbound `authorization` header and nowhere else.
  """

  use PlatformWeb, :controller

  require Logger

  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.FailedCalls
  alias Platform.Hosting.{AgentGuard, AgentUsage, UsageNotices}
  alias Platform.Hosting.AgentUsage.{Gateway, RelayKey}

  # Above the gateway's own limit, see "A conversation that is too large".
  @max_body 60 * 1024 * 1024
  @large 25 * 1024 * 1024
  # Seconds, see the moduledoc.
  @come_back %{anthropic: 10, openai: 8}
  @give_up_ms 110_000
  @max_tap 1024 * 1024
  @timeout_ms 600_000
  @anthropic_version "2023-06-01"

  # A provider's word on OUR key or account; the 4xx Claude Code retries.
  @provider_account [401, 402, 403]
  @retried [408, 409, 429]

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

  # conn.private keys: the key check's result, the ids of the chat messages the
  # request body carried, and the call as `FailedCalls` knows it, if it does.
  @agent :agent_llm_relay_agent
  @carried :agent_llm_relay_carried
  @tracked :agent_llm_relay_tracked
  # Whether a body that was not kept was read to its end.
  @whole :agent_llm_relay_whole
  # The spaces its messages were written in.
  @spaces :agent_llm_relay_spaces

  plug(:sendable_status)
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

  # Every answer of this controller goes through here just before it is sent. A provider can
  # answer a number that the web server doesn't know (522 and the like, from the machines in
  # front of it), and sending that raises. 529 has a name, see config.exs. An unknown 4xx
  # stays a refusal, a 400: a 502 would be tried again and refused each time. 499 only says
  # that a connection was cut off. burrow-cloud's gateway does the same.
  defp sendable_status(conn, _opts) do
    register_before_send(conn, fn conn ->
      cond do
        sendable?(conn.status) -> conn
        conn.status in 400..498 -> %{conn | status: 400}
        true -> %{conn | status: 502}
      end
    end)
  end

  defp sendable?(status) do
    is_binary(Plug.Conn.Status.reason_phrase(status))
  rescue
    ArgumentError -> false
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
         :ok <- available() do
      one_large(conn, agent, kind, &relay_admitted(conn, agent, &1, path, kind))
    else
      {:refuse, code} -> refuse(conn, agent, code)
    end
  end

  # One large body at a time, see the moduledoc. The lock goes with its process. The
  # guard only hears of a call that has its place: a try that core itself turned away is
  # nothing the agent did.
  defp one_large(conn, agent, kind, send_on) do
    dialect = if kind == :responses, do: :openai, else: :anthropic

    if (content_length(conn) || 0) <= @large do
      admitted(conn, agent, dialect, send_on)
    else
      own = {{__MODULE__, :large}, self()}

      with_place = fn ->
        AgentGuard.forget_turned_away(agent.id, thread(conn))
        admitted(conn, agent, dialect, send_on)
      end

      case :global.trans(own, with_place, [node()], 0) do
        :aborted ->
          conn
          |> drop_body([], @max_body)
          |> no_place(agent, kind, dialect)

        conn ->
          # The web server keeps this process for the connection's next request.
          :erlang.garbage_collect()
          conn
      end
    end
  end

  defp no_place(conn, agent, kind, dialect) do
    waited = AgentGuard.turned_away(agent.id, thread(conn))
    over? = waited >= @give_up_ms
    # The next message begins anew.
    if over?, do: AgentGuard.forget_turned_away(agent.id, thread(conn))
    conn = own_failure(conn, agent, kind, if(over?, do: :no_place_ever, else: :no_place))

    Logger.warning(
      "[agent_llm_relay] no place for a large request agent=#{agent.id} for_ms=#{waited}"
    )

    if over?, do: still_overloaded(conn, dialect), else: overloaded(conn, dialect)
  end

  # Codex has a conversation for each chat, and says which; Claude Code has one in all.
  # The hash: an agent can put anything there.
  defp thread(conn), do: :erlang.phash2(header(conn, "thread-id"))

  defp admitted(conn, agent, dialect, send_on) do
    case admit(agent) do
      {:ok, call} -> send_on.(call)
      {:waiting, code} -> refuse_waiting(conn, agent, code, dialect)
      {:refuse, code} -> refuse(conn, agent, code, dialect)
    end
  end

  defp content_length(conn) do
    with value when is_binary(value) <- header(conn, "content-length"),
         {length, ""} <- Integer.parse(value),
         do: length,
         else: (_ -> nil)
  end

  # An engine sends all of its body before it reads the answer. Nothing is kept
  # but the ids of the messages it carries and of their spaces, also of the pieces
  # `read` already. The
  # rest may have `left` bytes and half a minute; `@whole` says that it had an end.
  defp drop_body(conn, read, left) do
    until = System.monotonic_time(:millisecond) + 30_000

    {conn, {ids, spaces, _tail}, whole?} =
      drop_rest(conn, Enum.reduce(read, {[], [], ""}, &ids_in/2), left, until)

    conn
    |> note_ids(Enum.uniq(ids))
    |> put_private(@whole, whole?)
    |> put_private(@spaces, spaces)
  end

  defp drop_rest(conn, found, left, until) do
    time = until - System.monotonic_time(:millisecond)

    case left > 0 and time > 0 and
           Plug.Conn.read_body(conn, length: 1_000_000, read_timeout: min(time, 15_000)) do
      {:more, chunk, conn} ->
        drop_rest(conn, ids_in(chunk, found), left - byte_size(chunk), until)

      {:ok, chunk, conn} ->
        {conn, ids_in(chunk, found), true}

      _ ->
        {conn, found, false}
    end
  end

  # An id can lie across two pieces, so each is read with the end of the last one.
  @overlap 200

  defp ids_in(chunk, {ids, spaces, tail}) do
    piece = tail <> chunk
    size = min(byte_size(piece), @overlap)

    {ids ++ carried_message_ids(piece), Enum.uniq(spaces ++ uuids(piece, "space_id=")),
     :binary.copy(binary_part(piece, byte_size(piece) - size, size))}
  end

  defp overloaded(conn, dialect) do
    conn = put_resp_header(conn, "retry-after", "#{@come_back[dialect]}")
    message = "The model service is overloaded. Try again."

    if dialect == :anthropic,
      do: anthropic_error(conn, 529, "overloaded_error", message),
      else: openai_error(conn, 503, "server_error", "overloaded", message)
  end

  # The same without another try.
  defp still_overloaded(conn, dialect) do
    message = "The model service is overloaded. Try again later."

    if dialect == :anthropic,
      do: conn |> no_retry() |> anthropic_error(529, "overloaded_error", message),
      else: openai_error(conn, 429, "server_error", "overloaded", message)
  end

  # From here on the call has its place in the guard's count, and every end
  # gives it one verdict (see the moduledoc).
  defp relay_admitted(conn, agent, call, path, kind) do
    with {:ok, raw, conn} <- read_all(conn, []),
         {:ok, body, main?} <- pin_model(raw, agent, conn),
         {:gateway, base_url, token} <- route() do
      conn = if main? and kind == :messages, do: track(conn, agent), else: conn
      forward(conn, agent, call, kind, String.trim_trailing(base_url, "/") <> path, token, body)
    else
      not_sent ->
        AgentGuard.failed(call)
        relay_not_sent(conn, agent, kind, not_sent)
    end
  end

  defp track(conn, agent),
    do: put_private(conn, @tracked, FailedCalls.started(agent.id, conn.private[@carried] || []))

  defp relay_not_sent(conn, agent, _kind, {:refuse, code}), do: refuse(conn, agent, code)

  defp relay_not_sent(_conn, agent, kind, {:error, :too_large, conn}) do
    conn
    |> own_failure(agent, kind, :decide)
    |> too_large(:anthropic)
  end

  defp relay_not_sent(_conn, agent, kind, {:error, :read_failed, conn}) do
    conn
    |> own_failure(agent, kind, :decide)
    |> anthropic_error(400, "invalid_request_error", "Request body is unreadable.")
  end

  defp relay_not_sent(_conn, agent, kind, {:error, :invalid_json, conn}) do
    conn
    |> own_failure(agent, kind, :decide)
    |> anthropic_error(400, "invalid_request_error", "Request body must be a JSON object.")
  end

  # Core's own word on a request it does not pass on is a failed call like the
  # provider's: the engine may shorten its conversation, or try again, and only if
  # that ends are the people told whose messages core has seen in it. The service is
  # not at fault, so it is `unknown`. burrow-cli tells Codex's people itself.
  defp own_failure(conn, agent, :messages, class),
    do: conn |> track(agent) |> track_failure(class, :unknown, "")

  defp own_failure(conn, _agent, _kind, _class), do: conn

  # Codex's route: the same order as `relay_for/4`, plus the harness check
  # and the stateless body rules, before ANY gateway call.
  defp responses_for(conn, agent) do
    with :ok <- codex(agent),
         :ok <- not_paused(agent),
         :ok <- available() do
      one_large(conn, agent, :responses, &responses_admitted(conn, agent, &1))
    else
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
         {:ok, body} <- pin_responses(raw, agent, conn),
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

  # The thread does not come back from this (see the moduledoc), so its people read
  # what helps: another channel is another thread. The turn then ends empty, or
  # burrow-cli would add "try again in a few minutes". Only a turn: of a request to
  # shorten Codex would take the empty answer for the summary of everything. The
  # newest messages come last, so a body without its end does not say whose it was.
  defp responses_not_sent(
         _conn,
         _agent,
         {:error, :too_large, %{private: %{@whole => false}} = conn}
       ),
       do: too_large(conn, :openai)

  defp responses_not_sent(_conn, agent, {:error, :too_large, conn}) do
    ids = Enum.uniq(conn.private[@carried] ++ of_the_thread(conn, agent))
    told = ReplyFailure.notify_failed_call(agent.id, :conversation_too_large, %{}, ids)
    turn? = codex_turn?(conn)

    Logger.warning(
      "[agent_llm_relay] thread too large agent=#{agent.id} turn=#{turn?} " <>
        "lines=#{Enum.count(told, &match?({:ok, _}, &1))}"
    )

    if turn?, do: empty_turn(conn, "request_too_large"), else: too_large(conn, :openai)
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

  # Codex shortens a thread before it adds the message that made it start, so such a
  # request does not carry it. A thread is one space's: if the body names just one,
  # whoever waits there waits for this thread.
  defp of_the_thread(conn, agent) do
    case conn.private[@spaces] do
      [space_id] -> ReplyFailure.waiting_in_space(agent.id, space_id)
      _ -> []
    end
  end

  # What Codex says the request is for: a turn, or its own work such as shortening.
  defp codex_turn?(conn) do
    with metadata when is_binary(metadata) <- header(conn, "x-codex-turn-metadata"),
         {:ok, %{"request_kind" => "turn"}} <- Jason.decode(metadata) do
      true
    else
      _ -> false
    end
  end

  # See the moduledoc, "A conversation that is too large".
  defp too_large(conn, :anthropic),
    do: anthropic_error(conn, 413, "request_too_large", "Request body is too large.")

  defp too_large(conn, :openai) do
    id = "resp_refused_" <> Ecto.UUID.generate()
    created = %{"id" => id, "object" => "response", "status" => "in_progress", "output" => []}

    error = %{
      "code" => "context_length_exceeded",
      "message" => "This conversation is too large for one request."
    }

    failed = Map.merge(created, %{"status" => "failed", "error" => error})

    send_events(conn, [{"response.created", created}, {"response.failed", failed}])
  end

  defp codex(agent) do
    case Platform.Agents.NativeAgents.get_managed_runtime(agent) do
      %{harness: "codex"} -> :ok
      _ -> :not_codex
    end
  end

  # The agent's model, `store: false`; a `previous_response_id` is refused
  # (the gateway keeps no response state).
  defp pin_responses(raw, agent, conn) do
    model = get_in(agent.metadata, ["usage", "model"])

    case Jason.decode(raw) do
      {:ok, %{"previous_response_id" => id}} when not is_nil(id) ->
        :previous_response_id

      {:ok, %{} = body} ->
        note_turn(conn, agent, body)
        {:ok, body |> Map.put("model", model) |> Map.put("store", false) |> Jason.encode!()}

      _ ->
        {:error, :invalid_json}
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
      :anthropic -> conn |> no_retry() |> anthropic_error(status, type, message)
      :openai -> empty_turn(conn, Atom.to_string(code))
    end
  end

  # The agent waits (see the moduledoc). Only the messages this call carries are
  # told; when the body cannot be read, nobody is.
  defp refuse_waiting(conn, agent, code, dialect) do
    conn =
      case read_all(conn, []) do
        {:ok, raw, conn} -> read_turn(conn, agent, raw)
        {:error, _reason, conn} -> put_private(conn, @carried, [])
      end

    code = code || :gateway_provider_unavailable
    Logger.info("[agent_llm_relay] waiting agent=#{agent.id} code=#{code}")
    refuse(conn, agent, code, dialect)
  end

  # Claude Code 2.1.354 stops at once on an error with this header.
  defp no_retry(conn), do: put_resp_header(conn, "x-should-retry", "false")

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
  defp empty_turn(conn, code) do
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
      "metadata" => %{"burrow_refusal" => code}
    }

    created = %{response | "status" => "in_progress", "usage" => nil}

    send_events(conn, [{"response.created", created}, {"response.completed", response}])
  end

  defp send_events(conn, events) do
    body =
      Enum.map_join(events, fn {type, response} ->
        sse(type, %{"type" => type, "response" => response})
      end)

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

  # Also whether this is a main call: Claude Code's side requests (such as
  # session titles) carry the same messages, but no tools.
  defp pin_model(raw, agent, conn) do
    model = get_in(agent.metadata, ["usage", "model"])

    case Jason.decode(raw) do
      {:ok, %{} = body} ->
        if main?(body), do: note_turn(conn, agent, body)
        {:ok, Jason.encode!(Map.put(body, "model", model)), main?(body)}

      _ ->
        {:error, :invalid_json, conn}
    end
  end

  defp main?(body), do: match?(%{"tools" => [_ | _]}, body)

  # What the request says of its turn: who has read a first post and is owed the
  # rest (`Platform.Chat.ReplyFailure.UnfinishedTurn`).
  defp note_turn(conn, agent, body),
    do: ReplyFailure.note_turn(agent.id, conn.private[@carried] || [], body)

  # The same for a request that is not sent on.
  defp read_turn(conn, agent, raw) do
    with {:ok, %{} = body} <- Jason.decode(raw),
         true <- main?(body),
         do: note_turn(conn, agent, body)

    conn
  end

  # ── Forward and stream ────────────────────────────────────────────────

  defp forward(conn, agent, call, kind, url, token, body) do
    headers = forward_headers(conn, kind, token, agent)
    tracked = conn.private[@tracked]
    # Req hands back nothing of an answer that breaks, so the conn it was
    # streaming to is kept here as well.
    streaming = {__MODULE__, make_ref()}

    initial = %{
      conn: conn,
      call: call,
      tracked: tracked,
      streaming: streaming,
      ended: false,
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

    answer = Req.post(req(), url: url, body: body, headers: headers, into: into)
    streamed_to = Process.delete(streaming)

    case answer do
      {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
        state = Map.get(resp.private, :relay, initial)
        _ = track_end(state, resp)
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
      {:error, _exception} when streamed_to == nil ->
        AgentGuard.failed(call)
        Logger.warning("[agent_llm_relay] gateway unreachable agent=#{agent.id}")

        conn
        |> track_failure(:retry, :gateway_provider_unavailable, "")
        |> unreachable(kind)

      # Does nothing when `tap_line/2` has seen the answer's end already.
      {:error, _exception} ->
        AgentGuard.failed(call)
        Logger.warning("[agent_llm_relay] stream broke agent=#{agent.id}")
        _ = FailedCalls.failed(tracked, :broken, :unknown, %{})
        break_off(streamed_to)
    end
  end

  # An SSE answer needs its `message_stop`, which `tap_line/2` has reported.
  defp track_end(%{ended: true}, _resp), do: :ok

  defp track_end(state, resp) do
    if state.started and json?(resp),
      do: FailedCalls.succeeded(state.tracked),
      else: FailedCalls.failed(state.tracked, :broken, :unknown, %{})
  end

  # The verdict on a failed call whose answer is still to be written: with the
  # header when the engine is to stop.
  defp track_failure(conn, class, cause, body) do
    case FailedCalls.failed(conn.private[@tracked], class, cause, failure_details(cause, body)) do
      :give_up -> no_retry(conn)
      :wait -> conn
    end
  end

  # Close the connection without the answer's last chunk. This is how Bandit is
  # told to; any other adapter (the tests') just ends.
  defp break_off(%{adapter: {Bandit.Adapter, _}}),
    do: raise(Bandit.TransportError, message: "the model's answer broke off", error: :closed)

  defp break_off(conn), do: conn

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

    conn = Plug.Conn.send_chunked(conn, resp.status)
    Process.put(state.streaming, conn)
    %{state | conn: conn, started: true}
  end

  defp sse?(resp), do: content_type?(resp, "text/event-stream")
  defp json?(resp), do: content_type?(resp, "application/json")

  defp content_type?(resp, type) do
    resp
    |> Req.Response.get_header("content-type")
    |> Enum.any?(&(&1 |> String.downcase() |> String.starts_with?(type)))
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
        FailedCalls.succeeded(state.tracked)
        %{state | ended: true}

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
      FailedCalls.ended(conn.private[@tracked])
      refuse(conn, agent, code, dialect, refusal_provider(body))
    else
      Logger.warning("[agent_llm_relay] gateway status=#{resp.status} agent=#{agent.id}")
      call_failed(conn, kind, resp, body)
    end
  end

  # Responses errors pass through for Codex as they are.
  defp call_failed(conn, :responses, resp, body), do: passthrough(conn, resp.status, resp, body)

  # The provider's own Anthropic-shaped errors pass through too; anything else
  # from the gateway (e.g. its `{"error": {"code": "provider_error"}}`) is put
  # in Anthropic's shape for Claude Code. Our own key or account with the
  # provider is never the engine's to know: a 502.
  defp call_failed(conn, _kind, %{status: status} = resp, body) do
    conn = track_failure(conn, failure_class(status), failure_cause(status, body), body)
    message = "The model service returned an error."

    cond do
      status in @provider_account ->
        conn |> no_retry() |> anthropic_error(502, "api_error", message)

      anthropic_error?(body) ->
        passthrough(conn, status, resp, body)

      true ->
        anthropic_error(conn, status, error_type(status), message)
    end
  end

  # See the moduledoc, "Failed calls on the Claude route".
  defp failure_class(status) when status in @provider_account, do: :stop

  defp failure_class(status) when status in 400..499 and status not in @retried, do: :decide
  defp failure_class(_status), do: :retry

  defp failure_cause(status, body) do
    if provider_error(body) || status in @provider_account || status in @retried || status >= 500,
      do: :gateway_provider_unavailable,
      else: :unknown
  end

  # Only our own code, and the provider's name when the GATEWAY gave it.
  defp failure_details(:gateway_provider_unavailable = cause, body) do
    details = %{"code" => Atom.to_string(cause)}

    case provider_error(body) do
      %{"provider_label" => label} when is_binary(label) and label != "" ->
        Map.put(details, "provider_label", label)

      _ ->
        details
    end
  end

  defp failure_details(_cause, _body), do: %{}

  # The gateway's word for a provider that failed, whatever the status it gives.
  defp provider_error(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => %{"code" => "provider_error"} = error}} -> error
      _ -> nil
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
      {:error, _} -> {:error, :read_failed, drop_body(conn, List.flatten(acc), 0)}
    end
  end

  defp continue(conn, acc) do
    if IO.iodata_length(acc) > max_body(conn),
      do: {:error, :too_large, drop_body(conn, List.flatten(acc), @max_body)},
      else: read_all(conn, acc)
  end

  defp finish(conn, acc) do
    if IO.iodata_length(acc) > max_body(conn) do
      # Nothing more comes: this only takes the ids.
      {:error, :too_large, drop_body(conn, List.flatten(acc), @max_body)}
    else
      raw = IO.iodata_to_binary(acc)
      {:ok, raw, note_carried(conn, raw)}
    end
  end

  defp max_body(conn), do: if(content_length(conn), do: @max_body, else: @large)

  # Remember which chat messages this call carries, for `refuse/5`, and that
  # the model has now been given them.
  defp note_carried(conn, raw), do: note_ids(conn, carried_message_ids(raw))

  defp note_ids(conn, ids) do
    with {:ok, agent} <- authenticate(conn),
         do: ReplyFailure.note_carried(agent.id, ids)

    put_private(conn, @carried, ids)
  end

  defp carried_message_ids(raw), do: uuids(raw, "message_id=")

  # The `message_id="<uuid>"` attributes in a request body, or another `name`'s. The body is JSON,
  # so the opening quote may be escaped, at any depth. Whitespace must come
  # before the name, which leaves out `in_reply_to_message_id=`; a JSON field
  # `"message_id": ...` in a tool result has no `=`. A plain search with each
  # id copied out: the body can be 60 MB, and must be neither scanned with a
  # regex nor kept alive by a sub-binary.
  defp uuids(raw, name) do
    for {at, length} <- :binary.matches(raw, name),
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
