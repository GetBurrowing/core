defmodule PlatformWeb.GeminiRelayCall do
  @moduledoc """
  One Gemini call from core's LLM relay to the usage gateway (task 01a29ad3
  stage 4): the waiting, the two retries and the streaming. Who may call, and
  what a failure means to a person, is `PlatformWeb.AgentLlmRelayController`'s.

  ## What is retried

  Only an answer the caller's `classify` calls `:retry`: the gateway saying the
  provider answered 429 or 5xx, which the provider does not bill. Twice at most,
  after 1 s and 3 s, and never once the first minute has passed. A request that
  got no such answer (a timeout, a dropped connection, any other error) may have
  reached the provider and been billed, so it is never sent again.

  The engine must not see a 5xx or a 429 at all: it retries those three times by
  itself, so both sets of retries would multiply (measured with pi 1.7.0: 4
  requests for a 429 or a 5xx, 1 for any other 4xx).

  ## The waits, outermost first

    * the engine gives up after 630 s without a byte, and sends the request
      again, which would be billed again;
    * the bridge gives up after 600 s without response HEADERS: the turn fails
      and an answer that was paid for is lost;
    * this module waits 610 s for the first byte, all attempts together.

  So the 200 and its headers go out after 540 s even with nothing to stream yet:
  the bridge is satisfied, and this relay answers before the engine's own limit
  (measured with the real bridge and engine, its limit scaled down: one request,
  the late answer posted).
  After that a failure can only be the empty turn, not a status. Once an answer
  streams, a gap of 600 s ends it.

  The gateway call runs in a linked process, because a call that is waiting
  cannot send headers. Every write to the connection stays in the caller's.

  An engine that goes away does not stop the call: it is drained, so its usage
  still reaches the guard.
  """

  require Logger

  @defaults [
    retry_delays_ms: [1_000, 3_000],
    retry_within_ms: 60_000,
    open_after_ms: 540_000,
    first_byte_ms: 610_000,
    idle_ms: 600_000
  ]

  # An error body is only read for its code; a whole answer is bounded by the
  # model's output limit.
  @max_error 1024 * 1024

  @type call :: %{
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: String.t(),
          stream?: boolean(),
          agent_id: String.t(),
          on_open: (-> any())
        }

  @doc "The limits in force: the defaults above, less what a test overrides."
  @spec limits() :: keyword()
  def limits,
    do: Keyword.merge(@defaults, Application.get_env(:platform, :gemini_relay_limits, []))

  @doc """
  Run `call`. `classify` reads a non-2xx answer (`status`, `body`) and returns
  `:retry` or any other term.

    * `{:ok, conn, usage}`: the answer went to the engine; `usage` is the last
      `usageMetadata` it carried, or `%{}`. Also for a stream that broke after
      its first byte, which just ends.
    * `{:error, conn, reason, body}`: nothing of an answer was sent. `reason` is
      `classify`'s term, `:exhausted` when the retries ran out, or
      `:unreachable` for a timeout, a transport error or an empty answer.
      `conn` may already be a chunked 200 (`conn.state == :chunked`).
  """
  @spec run(Plug.Conn.t(), call(), (pos_integer(), binary() -> :retry | term())) ::
          {:ok, Plug.Conn.t(), map()} | {:error, Plug.Conn.t(), term(), binary()}
  def run(conn, call, classify) do
    limits = Map.new(limits())
    st = %{conn: conn, call: call, limits: limits, started_at: now()}
    attempt(st, classify, limits.retry_delays_ms)
  end

  defp attempt(st, classify, delays) do
    case once(st) do
      {:answered, conn, usage} ->
        {:ok, conn, usage}

      {:unreachable, conn} ->
        {:error, conn, :unreachable, ""}

      {:status, conn, status, body} ->
        case {classify.(status, body), delays} do
          {:retry, [delay | rest]} ->
            if now() - st.started_at <= st.limits.retry_within_ms do
              Logger.info("[agent_llm_relay] provider error, retrying agent=#{st.call.agent_id}")
              Process.sleep(delay)
              attempt(%{st | conn: conn}, classify, rest)
            else
              {:error, conn, :exhausted, body}
            end

          {:retry, []} ->
            {:error, conn, :exhausted, body}

          {reason, _} ->
            {:error, conn, reason, body}
        end
    end
  end

  # ── One request ───────────────────────────────────────────────────────

  defp once(st) do
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        into = fn {:data, data}, {req, resp} ->
          send(parent, {ref, resp.status, data})
          {:cont, {req, resp}}
        end

        try do
          case Req.post(req(st.limits),
                 url: st.call.url,
                 headers: st.call.headers,
                 body: st.call.body,
                 into: into
               ) do
            {:ok, %Req.Response{status: status}} -> {:status, status}
            {:error, _exception} -> :error
          end
        rescue
          # Never the exception: it can hold the request's headers.
          _ -> :error
        end
      end)

    acc = %{
      conn: st.conn,
      ref: ref,
      task: task,
      call: st.call,
      limits: st.limits,
      started_at: st.started_at,
      last_at: nil,
      status: nil,
      raw: [],
      raw_size: 0,
      buffer: "",
      usage: %{}
    }

    try do
      loop(acc)
    after
      _ = Task.shutdown(task, :brutal_kill)
      flush(ref)
    end
  end

  defp loop(%{ref: ref, task: %Task{ref: task_ref}} = acc) do
    receive do
      # No byte is not the first byte.
      {^ref, _status, ""} ->
        loop(acc)

      {^ref, status, data} ->
        loop(on_data(%{acc | status: status, last_at: now()}, data))

      {^task_ref, result} ->
        Process.demonitor(task_ref, [:flush])
        finish(acc, result)
    after
      wait_ms(acc) ->
        if open_due?(acc), do: loop(open_early(acc)), else: finish(acc, :error)
    end
  end

  defp wait_ms(%{last_at: at} = acc) when is_integer(at), do: left(at + acc.limits.idle_ms)

  defp wait_ms(acc) do
    deadline = acc.started_at + acc.limits.first_byte_ms

    if opened?(acc) or not acc.call.stream?,
      do: left(deadline),
      else: left(min(deadline, acc.started_at + acc.limits.open_after_ms))
  end

  defp open_due?(acc) do
    acc.last_at == nil and acc.call.stream? and not opened?(acc) and
      now() - acc.started_at < acc.limits.first_byte_ms
  end

  defp open_early(acc) do
    _ = acc.call.on_open.()
    %{acc | conn: open(acc.conn)}
  end

  defp on_data(%{status: status, call: %{stream?: true}} = acc, data) when status in 200..299 do
    conn = if opened?(acc), do: acc.conn, else: open(acc.conn)

    conn =
      case Plug.Conn.chunk(conn, data) do
        {:ok, conn} -> conn
        # The engine went away: keep draining so the usage is still tapped.
        {:error, _} -> conn
      end

    read_usage(%{acc | conn: conn}, data)
  end

  # A whole answer (generateContent), or an error body.
  defp on_data(acc, data) do
    if acc.status in 200..299 or acc.raw_size < @max_error,
      do: %{acc | raw: [acc.raw, data], raw_size: acc.raw_size + byte_size(data)},
      else: acc
  end

  # A stream that has begun is over, whole or cut: it just ends.
  defp finish(%{call: %{stream?: true}, last_at: at, status: status} = acc, _result)
       when is_integer(at) and status in 200..299,
       do: {:answered, acc.conn, read_usage(acc, "\n").usage}

  defp finish(acc, {:status, status}) when status in 200..299 do
    body = IO.iodata_to_binary(acc.raw)

    case Jason.decode(body) do
      {:ok, %{} = answer} ->
        conn =
          acc.conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(200, body)

        {:answered, conn, usage(answer) || %{}}

      # An empty stream, or an answer cut short.
      _ ->
        {:unreachable, acc.conn}
    end
  end

  defp finish(acc, {:status, status}),
    do: {:status, acc.conn, status, IO.iodata_to_binary(acc.raw)}

  defp finish(acc, :error), do: {:unreachable, acc.conn}

  # ── The engine's side ─────────────────────────────────────────────────

  defp opened?(%{conn: %{state: :chunked}}), do: true
  defp opened?(_acc), do: false

  defp open(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
    |> Plug.Conn.put_resp_header("cache-control", "no-cache")
    |> Plug.Conn.send_chunked(200)
  end

  # ── Usage: the last report, never a sum (it is cumulative) ────────────

  defp read_usage(acc, data) do
    {lines, [rest]} = (acc.buffer <> data) |> String.split("\n") |> Enum.split(-1)
    %{acc | buffer: rest, usage: Enum.reduce(lines, acc.usage, &usage_line/2)}
  end

  defp usage_line("data:" <> json, last) do
    case Jason.decode(String.trim(json)) do
      {:ok, %{} = chunk} -> usage(chunk) || last
      _ -> last
    end
  end

  defp usage_line(_line, last), do: last

  defp usage(%{"usageMetadata" => %{} = usage}), do: usage
  defp usage(_), do: nil

  # ── Helpers ───────────────────────────────────────────────────────────

  defp now, do: System.monotonic_time(:millisecond)
  defp left(at), do: max(at - now(), 0)

  defp flush(ref) do
    receive do
      {^ref, _status, _data} -> flush(ref)
    after
      0 -> :ok
    end
  end

  # `retry: false`: Req would send the request again on its own.
  defp req(limits) do
    [
      retry: false,
      redirect: false,
      decode_body: false,
      compressed: false,
      receive_timeout: max(limits.first_byte_ms, limits.idle_ms),
      connect_options: [timeout: 10_000]
    ]
    |> Keyword.merge(Application.get_env(:platform, :agent_llm_relay_req_options, []))
    |> Req.new()
  end
end
