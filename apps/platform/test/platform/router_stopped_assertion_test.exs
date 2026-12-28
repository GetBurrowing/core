defmodule Platform.RouterStoppedAssertionTest do
  @moduledoc """
  Task 01a299ec: `Platform.AsyncAssertions.assert_router_stopped/3` accepts a
  Registry entry that outlives its router, and nothing else.

  async: false: it suspends the partitions of the shared orchestration registry.
  """

  use ExUnit.Case, async: false

  import Platform.AsyncAssertions

  @registry Platform.Orchestration.Registry

  setup do
    task_id = Ecto.UUID.generate()
    name = {:via, Registry, {@registry, task_id}}
    # Unlinked, so that stopping it does not end the test.
    {:ok, router} = Agent.start(fn -> :router end, name: name)
    on_exit(fn -> Process.exit(router, :kill) end)
    %{task_id: task_id, router: router}
  end

  test "waits for the entry of a dead router that is removed late", ctx do
    release = hold_registry_cleanup!(@registry)
    :ok = Agent.stop(ctx.router)

    # The race itself: one look at the Registry finds the dead router.
    refute Process.alive?(ctx.router)
    assert [{dead, _}] = Registry.lookup(@registry, ctx.task_id)
    assert dead == ctx.router

    spawn(fn ->
      Process.sleep(200)
      release.()
    end)

    assert :ok = assert_router_stopped(ctx.router, ctx.task_id)
    assert Registry.lookup(@registry, ctx.task_id) == []
  end

  test "fails on a router that lives, and says what it saw", ctx do
    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_router_stopped(ctx.router, ctx.task_id, 50)
      end

    assert error.message =~ "was still alive after 50ms"
    assert error.message =~ "registered routers: [{#{inspect(ctx.router)}, [alive: true]}]"
    assert error.message =~ "router state:"
    assert error.message =~ "watcher:"
  end

  test "fails when a new router has taken the dead one's place", ctx do
    :ok = Agent.stop(ctx.router)
    name = {:via, Registry, {@registry, ctx.task_id}}
    {:ok, successor} = Agent.start(fn -> :successor end, name: name)
    on_exit(fn -> Process.exit(successor, :kill) end)

    error =
      assert_raise ExUnit.AssertionError, fn ->
        assert_router_stopped(ctx.router, ctx.task_id, 50)
      end

    assert error.message =~ "exited, but a Registry entry"
    assert error.message =~ "#{inspect(successor)}, [alive: true]"
  end
end
