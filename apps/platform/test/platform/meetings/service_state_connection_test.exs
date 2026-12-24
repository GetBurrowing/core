defmodule Platform.Meetings.ServiceStateConnectionTest do
  @moduledoc """
  `ServiceState` holds every open room's state, so it must outlive a database
  connection that goes away while it waits for one (task 01a29583). That is an exit,
  which `rescue` doesn't see.

  Connections of its own instead of `DataCase`'s, because the tests take them away.
  Mutants: any one of the exits not caught; the route and the refusal in two reads
  (`Platform.Hosting.GatewayRoute.unrefused?/0`) -> red.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Platform.AsyncAssertions

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings.{Readiness, Room, ServiceState}
  alias Platform.Repo

  setup do
    room = %Room{id: Ecto.UUID.generate(), livekit_room_name: "gone-#{Ecto.UUID.generate()}"}

    on_exit(fn ->
      ServiceState.reset(room.id)
      GatewayRoute.reset_cache()
      Readiness.Cache.clear()
    end)

    %{room: room, pid: Process.whereis(ServiceState)}
  end

  defp connect! do
    GatewayRoute.reset_cache()
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> if Process.alive?(owner), do: Sandbox.stop_owner(owner) end)
    owner
  end

  defp link! do
    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(%{
        "agent_credits" => true,
        "gateway" => %{"base_url" => "https://gw.gone.test/v1", "token" => "bgw_gone-test-0123"}
      })
  end

  # A room that a refusal stopped, on record.
  defp refused!(room) do
    link!()
    GatewayRoute.record_refusal(:out_of_credits, %{})
    _ = ServiceState.open(room)
    :ok = ServiceState.stt_refused(:out_of_credits, %{})
    _ = :sys.get_state(ServiceState)
  end

  # Somebody else has the one connection; `ask` makes the process wait for it; then
  # the connection is gone. `meanwhile` runs before the process learns of it.
  defp lose_connection!(owner, pid, ask, meanwhile \\ fn -> :ok end) do
    test = self()

    spawn(fn ->
      send(test, :asleep)
      Repo.query("SELECT pg_sleep(30)")
    end)

    assert_receive :asleep, 5_000

    capture_log(fn ->
      # Let the sleeper have it first.
      Process.sleep(300)
      spawn(ask)

      assert_eventually(
        fn ->
          {:current_stacktrace, trace} = Process.info(pid, :current_stacktrace)
          Enum.any?(trace, &match?({DBConnection.Holder, _, _, _}, &1))
        end,
        5_000
      )

      :erlang.suspend_process(pid)
      Sandbox.stop_owner(owner)
      meanwhile.()
      :erlang.resume_process(pid)
      _ = :sys.get_state(ServiceState)
    end)
  end

  test "news of credits: the read is lost and the room stays; the next news frees it",
       %{room: room, pid: pid} do
    owner = connect!()
    refused!(room)

    log = lose_connection!(owner, pid, fn -> send(pid, :hosting_entitlement) end)
    assert log =~ "no_connection"
    assert Process.whereis(ServiceState) == pid
    assert ServiceState.get(room.id).transcription.reason == :out_of_credits

    # The connection is back, and the refusal is over.
    _owner = connect!()
    link!()
    GatewayRoute.broadcast()
    _ = :sys.get_state(pid)
    assert ServiceState.get(room.id).transcription.tier == :normal
  end

  # Mutants: the refusal and the route in two reads; the refusal alone -> red.
  test "a lost read isn't the end of a refusal, though the next read works", %{
    room: room,
    pid: pid
  } do
    owner = connect!()
    refused!(room)

    lose_connection!(owner, pid, fn -> send(pid, :hosting_entitlement) end, fn ->
      _owner = connect!()
      link!()
      GatewayRoute.record_refusal(:out_of_credits, %{})
      GatewayRoute.reset_cache()
    end)

    assert Process.whereis(ServiceState) == pid
    assert ServiceState.get(room.id).transcription.reason == :out_of_credits
  end

  defp ask("a piece that came through", _other, _pid), do: ServiceState.stt_recovered()
  defp ask("the route gone", _other, _pid), do: ServiceState.stt_route_gone()
  defp ask("a gap to write", other, _pid), do: ServiceState.segment_source(other, "backup")

  defp ask("a room that opens", _other, _pid),
    do: ServiceState.open(%Room{id: Ecto.UUID.generate()})

  defp ask("the transcriber missing", other, pid) do
    left_at = ServiceState.get(other.id).transcription[:absent_since]
    send(pid, {:presence_check, other, left_at})
  end

  for name <- [
        "a piece that came through",
        "the route gone",
        "a gap to write",
        "a room that opens",
        "the transcriber missing"
      ] do
    test "#{name}, and the connection is lost: every room keeps its state",
         %{room: room, pid: pid} do
      owner = connect!()
      other = %Room{id: Ecto.UUID.generate(), livekit_room_name: "gone-other"}
      on_exit(fn -> ServiceState.reset(other.id) end)
      refused!(room)

      # Not stopped, its transcriber just left.
      GatewayRoute.clear_refusal(:transcription)
      _ = :sys.get_state(pid)
      :ok = ServiceState.stt_refused(:out_of_credits, %{})
      Readiness.Cache.clear()
      _ = ServiceState.open(other)
      _ = ServiceState.transcriber_present(other, false)
      Readiness.Cache.clear()

      lose_connection!(owner, pid, fn -> ask(unquote(name), other, pid) end)
      assert Process.whereis(ServiceState) == pid
      assert ServiceState.get(room.id).transcription.reason == :out_of_credits
    end
  end
end
