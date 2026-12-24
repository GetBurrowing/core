defmodule Platform.ScriptedGateway do
  @moduledoc """
  A usage gateway on a real loopback socket that does what a test wrote down, and sees
  when core hangs up (task 01a29e21). It keeps connections alive.

  `start!/1` links the install to it. `script!/1` is what every call that comes
  from now on gets, a list of steps:

    * `{:head, status, content_type}`: the headers of a chunked answer;
    * `{:chunk, data}`, `{:sleep, ms}`, `{:every, ms, data}` (for ever);
    * `:end`: the end of a chunked answer;
    * `{:whole, status, content_type, body}`: an answer in one piece;
    * `:hang`: nothing more until core hangs up;
    * `:close`: hang up.

  The test gets `{:asked, pid, path}` for each call, and `{:closed, pid}` when core
  closed the connection. `pid` is the connection's.
  """

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  alias Platform.Hosting.AgentUsage.GatewayStub

  @doc "Start it. The relay takes its connections with `req_options`."
  def start!(req_options \\ []) do
    test = self()
    script = start_supervised!({Agent, fn -> [:hang] end}, id: make_ref())
    Process.put(__MODULE__, script)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        nodelay: true,
        backlog: 256,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    server = start_supervised!({Task, fn -> accept(listen, script, test) end}, id: make_ref())
    :ok = :gen_tcp.controlling_process(listen, server)

    previous = Application.fetch_env!(:platform, :agent_llm_relay_req_options)
    on_exit(fn -> Application.put_env(:platform, :agent_llm_relay_req_options, previous) end)
    Application.put_env(:platform, :agent_llm_relay_req_options, req_options)
    url = "http://127.0.0.1:#{port}/api/gateway/v1"
    GatewayStub.set(GatewayStub.linked(%{base_url: url}))
    url
  end

  @doc "What every call from now on gets."
  def script!(steps), do: Agent.update(Process.get(__MODULE__), fn _ -> steps end)

  defp accept(listen, script, test) do
    {:ok, socket} = :gen_tcp.accept(listen)

    pid =
      spawn_link(fn ->
        receive do: (:yours -> :ok)
        serve(socket, script, test)
      end)

    :ok = :gen_tcp.controlling_process(socket, pid)
    send(pid, :yours)
    accept(listen, script, test)
  end

  defp serve(socket, script, test) do
    case read_request(socket, "") do
      {:ok, path} ->
        steps = Agent.get(script, & &1)
        send(test, {:asked, self(), path})

        case run(steps, socket) do
          :ok -> serve(socket, script, test)
          :close -> :gen_tcp.close(socket)
          :closed -> send(test, {:closed, self()})
        end

      :closed ->
        send(test, {:closed, self()})
    end
  end

  defp run([], _socket), do: :ok
  defp run([:close | _], _socket), do: :close
  defp run([:hang | _], socket), do: wait(socket, :infinity)

  defp run([{:every, ms, data} | _] = steps, socket) do
    with :ok <- send_chunk(socket, data), :ok <- wait(socket, ms), do: run(steps, socket)
  end

  defp run([step | rest], socket) do
    done =
      case step do
        {:sleep, ms} -> wait(socket, ms)
        {:chunk, data} -> send_chunk(socket, data)
        {:head, status, type} -> send_head(socket, status, type)
        {:whole, status, type, body} -> send_whole(socket, status, type, body)
        :end -> write(socket, "0\r\n\r\n")
      end

    with :ok <- done, do: run(rest, socket)
  end

  # The caller sends nothing while it waits, so all that can come is its hanging up.
  defp wait(socket, ms) do
    case :gen_tcp.recv(socket, 0, ms) do
      {:error, :timeout} -> :ok
      {:error, _} -> :closed
    end
  end

  defp send_head(socket, status, type) do
    write(socket, [
      "HTTP/1.1 #{status} Fake\r\ncontent-type: #{type}\r\n",
      "transfer-encoding: chunked\r\n\r\n"
    ])
  end

  defp send_whole(socket, status, type, body) do
    write(socket, [
      "HTTP/1.1 #{status} Fake\r\ncontent-type: #{type}\r\n",
      "content-length: #{byte_size(body)}\r\n\r\n",
      body
    ])
  end

  defp send_chunk(socket, data),
    do: write(socket, [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"])

  defp write(socket, data) do
    case :gen_tcp.send(socket, data) do
      :ok -> :ok
      {:error, _} -> :closed
    end
  end

  # The path of the next request, whose body is read and forgotten.
  defp read_request(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, body] ->
        ["POST " <> line | _] = String.split(head, "\r\n", parts: 2)
        [path | _] = String.split(line, " ", parts: 2)
        with :ok <- read_body(socket, head, byte_size(body)), do: {:ok, path}

      _ ->
        case :gen_tcp.recv(socket, 0) do
          {:ok, data} -> read_request(socket, acc <> data)
          {:error, _} -> :closed
        end
    end
  end

  defp read_body(socket, head, have) do
    [_, length] = Regex.run(~r/content-length: (\d+)/i, head)
    skip(socket, String.to_integer(length) - have)
  end

  defp skip(_socket, left) when left <= 0, do: :ok

  defp skip(socket, left) do
    case :gen_tcp.recv(socket, min(left, 65_536)) do
      {:ok, data} -> skip(socket, left - byte_size(data))
      {:error, _} -> :closed
    end
  end
end
