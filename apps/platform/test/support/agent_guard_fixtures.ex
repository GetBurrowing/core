defmodule Platform.AgentGuardFixtures do
  @moduledoc """
  For tests of `Platform.Hosting.AgentGuard` and the relay in front of it (task
  01a29bff): the guard's config and clock, its counts, a gateway on a real socket
  whose answers can break off, and one that holds its connections (task
  01a29e90). Callers are `async: false`: the config is global.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Platform.Hosting.{AgentGuard, AgentPause}
  alias Platform.Hosting.AgentUsage.GatewayStub

  # 12:00:30 of some day: half a minute from either edge.
  @noon 1_790_000_000_000 |> div(86_400_000) |> Kernel.*(86_400_000) |> Kernel.+(43_230_000)

  @doc """
  Set the guard's config for this test, with its clock standing still so no
  test depends on where in the minute it runs. `at_minute` moves the clock.
  """
  def guard!(opts \\ []) do
    {at_minute, opts} = Keyword.pop(opts, :at_minute, 0)
    now = @noon + at_minute * 60_000
    restore_env(AgentGuard)
    Application.put_env(:platform, AgentGuard, Keyword.put(opts, :now_ms, fn -> now end))
  end

  @doc "Move the clock `guard!/1` set to `seconds` after its start, the rest as it was."
  def move_clock!(seconds) do
    now = @noon + seconds * 1_000
    config = Application.fetch_env!(:platform, AgentGuard)
    Application.put_env(:platform, AgentGuard, Keyword.put(config, :now_ms, fn -> now end))
  end

  @doc """
  What a restart of core forgets about `agent`: the counters, and the clock its pause was
  measured with. The row stays.
  """
  def forget!(agent) do
    AgentGuard.clear(agent.id)
    :ets.delete(AgentGuard, {:pause_end, agent.id})
    :ets.delete(AgentGuard, {:pause_ended, agent.id})
    :ok
  end

  @doc "Two pauses that ended by themselves; the next one is the third. 70 minutes later."
  def two_pauses!(agent) do
    for minutes <- [10, 70] do
      {:ok, _} = AgentGuard.trip(agent, "requests")
      move_clock!(minutes * 60)
      :ok = AgentPause.finish(agent.id)
    end

    :ok
  end

  @doc "The guard's count for `agent` in the clock's minute, or nil without a counter."
  def guard_count(agent, at_minute \\ 0) do
    case :ets.lookup(AgentGuard, {:rpm, agent.id, div(@noon, 60_000) + at_minute}) do
      [{_, count}] -> count
      [] -> nil
    end
  end

  @doc "How many failed calls the guard has counted for `agent`."
  def failed_count(agent) do
    AgentGuard |> :ets.match({{:failed, agent.id, :_}, :"$1"}) |> List.flatten() |> Enum.sum()
  end

  @doc "Wait until `fun` is true, 5 seconds at most. Returns whether it became true."
  def eventually(fun, tries \\ 500) do
    cond do
      fun.() ->
        true

      tries > 0 ->
        Process.sleep(10)
        eventually(fun, tries - 1)

      true ->
        false
    end
  end

  @doc """
  Link the install to a gateway on a real socket that HOLDS every call until
  `answer_held/3`. Each one tells the test process `{:held, pid, %{agent: id,
  path: path}}` once it is there whole. The relay takes its connections with
  `req_options`. Returns the gateway's address.
  """
  def holding_gateway!(req_options) do
    test_pid = self()

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        backlog: 256,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    server = spawn(fn -> accept_and_hold(listen, test_pid) end)
    restore_env(:agent_llm_relay_req_options)
    Application.put_env(:platform, :agent_llm_relay_req_options, req_options)
    address = "http://127.0.0.1:#{port}"
    GatewayStub.set(GatewayStub.linked(%{base_url: address <> "/api/gateway/v1"}))

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listen)
    end)

    address
  end

  @doc "Answer a held call with a 200 of `type`, and close its connection."
  def answer_held(pid, type, body), do: send(pid, {:answer, type, body})

  # Linked, so that killing the server ends the calls it still holds.
  defp accept_and_hold(listen, test_pid) do
    with {:ok, socket} <- :gen_tcp.accept(listen) do
      spawn_link(fn -> hold(socket, test_pid) end)
      accept_and_hold(listen, test_pid)
    end
  end

  defp hold(socket, test_pid) do
    request = read_request(socket, "")
    [_, path] = Regex.run(~r/^POST (\S+) /, request)
    agent = Regex.run(~r/x-burrow-agent-ref: (\S+)/i, request, capture: :all_but_first)
    send(test_pid, {:held, self(), %{agent: List.first(agent || []), path: path}})

    receive do
      {:answer, type, body} ->
        :gen_tcp.send(socket, [
          "HTTP/1.1 200 OK\r\ncontent-type: #{type}\r\n",
          "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n",
          body
        ])

        :gen_tcp.close(socket)
    end
  end

  @doc """
  Link the install to a gateway on a real socket, which answers every request
  with a 200 of `type` carrying `body`. `ending: :cut` drops the connection
  before the last chunk; `:complete` ends the answer as HTTP asks.
  """
  def socket_gateway!(type, body, ending) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    server = spawn(fn -> serve(listen, type, body, ending) end)
    restore_env(:agent_llm_relay_req_options)
    Application.put_env(:platform, :agent_llm_relay_req_options, [])
    GatewayStub.set(GatewayStub.linked(%{base_url: "http://127.0.0.1:#{port}/api/gateway/v1"}))

    on_exit(fn ->
      Process.exit(server, :kill)
      :gen_tcp.close(listen)
    end)

    :ok
  end

  defp serve(listen, type, body, ending) do
    with {:ok, socket} <- :gen_tcp.accept(listen) do
      # Read whole: closing a socket with unread data would reset it, and the
      # answer would be lost with it.
      _ = read_request(socket, "")

      :ok =
        :gen_tcp.send(socket, [
          "HTTP/1.1 200 OK\r\ncontent-type: #{type}\r\n",
          "transfer-encoding: chunked\r\nconnection: close\r\n\r\n",
          if(body == "",
            do: "",
            else: [Integer.to_string(byte_size(body), 16), "\r\n", body, "\r\n"]
          ),
          if(ending == :complete, do: "0\r\n\r\n", else: "")
        ])

      :gen_tcp.close(socket)
      serve(listen, type, body, ending)
    end
  end

  defp read_request(socket, seen) do
    with [head, body] <- String.split(seen, "\r\n\r\n", parts: 2),
         [_, length] = Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      seen
    else
      _ ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 10_000)
        read_request(socket, seen <> data)
    end
  end

  # Once per test and key, so the first value seen is the one put back.
  defp restore_env(key) do
    unless Process.get({__MODULE__, key}) do
      Process.put({__MODULE__, key}, true)
      previous = Application.fetch_env(:platform, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:platform, key, value)
          :error -> Application.delete_env(:platform, key)
        end
      end)
    end
  end
end
