defmodule PlatformWeb.SocketTopicSetsTest do
  @moduledoc """
  The topics one connection can hold on each non-browser socket
  (task 01a2abf4 stage 1, counted before a Phoenix update).

  A transport process holds one channel per joined topic, and a later Phoenix
  release limits how many one connection may hold. What that number is for
  our daemons was only known by reading, so it is pinned here:

    * `/runtime/ws`: three topic patterns, and each channel refuses every id
      but the socket's own. A runtime therefore holds at most three channels
      (`runtime:<id>`, `runtime_host:<id>`, `terminal:<id>`), whatever the
      number of spaces its agent is in. Attention for every space arrives on
      the one `runtime:<id>` topic.
    * `/terminal/ws`: one pattern, `terminal_view:<runtime id>`.
    * `/agent-host`: one exact topic, `agent_host:control`.

  A new `channel` line on one of these sockets, or a join that accepts a
  second id, changes the count. Both fail here: count again (a runtime in
  many spaces, a browser with many terminals) before changing the numbers.
  """

  use PlatformWeb.ChannelCase, async: false

  import Platform.TenancyFixtures

  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias PlatformWeb.AgentHostSocket
  alias PlatformWeb.RuntimeSocket
  alias PlatformWeb.TerminalSocket

  @channels_dir Path.expand("../../../lib/platform_web/channels", __DIR__)

  # The `channel "<pattern>", Module` lines of a socket module, read from its
  # source: Phoenix keeps no public list of them, only a lookup by topic.
  defp declared_patterns(file) do
    source = File.read!(Path.join(@channels_dir, file))

    ~r/^\s*channel[ (]\s*"([^"]+)"/m
    |> Regex.scan(source, capture: :all_but_first)
    |> List.flatten()
  end

  defp runtime!(owner, label) do
    n = System.unique_integer([:positive])

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{
        slug: "topics-#{label}-#{n}",
        name: "Topics #{label}",
        status: "active"
      })
      |> Repo.insert()

    {:ok, runtime} = Federation.register_runtime(owner.id, %{runtime_id: "topics-#{label}-#{n}"})
    {:ok, active, token} = Federation.activate_runtime(runtime)
    {:ok, _} = Federation.link_agent(active, agent)
    on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)
    %{runtime_id: runtime.runtime_id, token: token}
  end

  describe "the patterns each socket declares" do
    test "the runtime socket declares exactly its three" do
      assert declared_patterns("runtime_socket.ex") == [
               "runtime:*",
               "runtime_host:*",
               "terminal:*"
             ]

      assert {PlatformWeb.RuntimeChannel, _} = RuntimeSocket.__channel__("runtime:x")
      assert {PlatformWeb.RuntimeHostChannel, _} = RuntimeSocket.__channel__("runtime_host:x")
      assert {PlatformWeb.TerminalCliChannel, _} = RuntimeSocket.__channel__("terminal:x")

      for other <- ["terminal_view:x", "agent_host:control", "space:x", "lv:x", "runtime"] do
        assert RuntimeSocket.__channel__(other) == nil,
               "#{other} matched a runtime socket channel"
      end
    end

    test "the terminal socket declares exactly one" do
      assert declared_patterns("terminal_socket.ex") == ["terminal_view:*"]
      assert {PlatformWeb.TerminalViewChannel, _} = TerminalSocket.__channel__("terminal_view:x")
      assert TerminalSocket.__channel__("terminal:x") == nil
      assert TerminalSocket.__channel__("runtime:x") == nil
    end

    test "the agent-host socket declares exactly one, with no wildcard" do
      assert declared_patterns("agent_host_socket.ex") == ["agent_host:control"]
      assert {PlatformWeb.AgentHostChannel, _} = AgentHostSocket.__channel__("agent_host:control")
      assert AgentHostSocket.__channel__("agent_host:other") == nil
    end
  end

  describe "one runtime connection" do
    setup do
      owner = root_admin!()
      %{mine: runtime!(owner, "mine"), other: runtime!(owner, "other")}
    end

    test "joins its three topics and is refused each of them for another runtime's id",
         %{mine: mine, other: other} do
      {:ok, socket} =
        connect(RuntimeSocket, %{"runtime_id" => mine.runtime_id, "token" => mine.token})

      assert {:ok, _, _} = subscribe_and_join(socket, "runtime:" <> mine.runtime_id, %{})
      assert {:ok, _, _} = subscribe_and_join(socket, "runtime_host:" <> mine.runtime_id, %{})
      assert {:ok, _, _} = subscribe_and_join(socket, "terminal:" <> mine.runtime_id, %{})

      # The other runtime exists and is active: the refusal is about whose
      # connection this is, not about an unknown id.
      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(socket, "runtime:" <> other.runtime_id, %{})

      assert {:error, %{reason: "forbidden"}} =
               subscribe_and_join(socket, "runtime_host:" <> other.runtime_id, %{})

      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(socket, "terminal:" <> other.runtime_id, %{})
    end
  end
end
