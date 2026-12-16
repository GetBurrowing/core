defmodule Platform.Rollup.LinkOwnerExitControlTest do
  @moduledoc """
  Task 01a25220 stage 1: a deterministic control for the `no process` exit
  render-only tests see from `Platform.Rollup.Link.parent?/0`.

  Mechanism under test. A render-only test holds no sandbox checkout, so on a
  cold cache `Link.load/0` reaches `Platform.Vault.get/2` and the Repo through
  the ownership manager. While some other test's owner has the pool in
  `{:shared, owner}` mode the manager answers that checkout with a redirect to
  the owner's proxy. The proxy monitors the owner and stops on its own when
  the owner exits; the manager only leaves shared mode when it processes the
  proxy's `:DOWN`. A checkout queued at the manager AHEAD of that `:DOWN` is
  redirected to a proxy that is already gone, and
  `DBConnection.Holder.checkout/3` exits `{:noproc, {DBConnection.Holder,
  :checkout, _}}`. Before stage 2 `Link.load/0` rescued raises only, so the
  exit reached the caller and crashed the render.

  The control makes that ordering deterministic: it suspends the manager
  (`:sys.suspend/1`), waits until the client's checkout message sits in the
  manager's mailbox, stops the owner, waits for the proxy to die, and only
  then resumes the manager. Test 1 is the regression test: the exit now
  degrades to `false`, caches nothing and logs one `load_failed exit` line
  (stage 1 asserted the exit itself on the same sequence). The two negative
  controls show the failure needs both the dead owner and the cold cache.

  This reaches into internals on purpose: the pool manager pid is the adapter
  meta's `:pid` (what `Ecto.Adapters.SQL.Sandbox` itself hands to
  `DBConnection.Ownership`), and the owner's proxy is read from the manager's
  state (`checkouts[owner] = {:owner, ref, proxy}`). A db_connection upgrade
  that changes either shape breaks this control loudly, not silently.

  `use ExUnit.Case, async: false`: like the affected render-only tests this
  module holds NO checkout, the cache is a node-wide `:persistent_term`, and
  the manager is suspended for milliseconds, which must not overlap any other
  test. Every suspend is paired with a resume in an `after`, and `on_exit`
  resumes again, so a failure cannot wedge the pool for the rest of the suite.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Repo
  alias Platform.Rollup.Link

  # Mirrors the private @cache_key in Platform.Rollup.Link.
  @cache_key {Link, :state}

  setup do
    manager = Ecto.Adapter.lookup_meta(Repo).pid
    assert is_pid(manager)

    # The exit's stack runs deeper than the VM's default backtrace depth (8),
    # which would cut off the Vault and Link frames this control asserts on.
    old_depth = :erlang.system_flag(:backtrace_depth, 64)

    Link.reset_cache()

    on_exit(fn ->
      safe_resume(manager)
      :erlang.system_flag(:backtrace_depth, old_depth)
      Link.reset_cache()

      # A sync call: any :DOWN queued at the manager is handled before it.
      state = :sys.get_state(manager)

      if state.mode != :manual do
        :ok = Sandbox.mode(Repo, :manual)
      end

      assert :sys.get_state(manager).mode == :manual
    end)

    {:ok, manager: manager}
  end

  test "owner exits under a queued checkout: Link.parent?/0 degrades to false", %{
    manager: manager
  } do
    owner = Sandbox.start_owner!(Repo, shared: true)
    proxy = proxy_for(manager, owner)
    Link.reset_cache()
    parent = self()

    log =
      capture_log(fn ->
        task =
          try do
            :ok = :sys.suspend(manager)
            task = Task.async(&catching_parent?/0)
            await_queued_checkout(manager, task.pid)

            proxy_ref = Process.monitor(proxy)
            :ok = Sandbox.stop_owner(owner)
            assert_receive {:DOWN, ^proxy_ref, :process, ^proxy, _}, 1_000

            task
          after
            safe_resume(manager)
          end

        send(parent, {:result, Task.await(task, 5_000)})
      end)

    assert_received {:result, result}

    # Before the fix this was {:exit, {:noproc, {DBConnection.Holder, :checkout, _}}, stack}
    # raised through Platform.Vault.get/2 and Platform.Rollup.Link.load/0.
    assert result == {:ok, false}, "expected {:ok, false}, got: " <> describe(result)

    # A failed read caches nothing, so the next read retries.
    assert :persistent_term.get(@cache_key, :unset) == :unset

    assert length(Regex.scan(~r/\[rollup\] link load_failed exit :noproc/, log)) == 1, log
  end

  test "negative control: a live owner does not exit", %{manager: manager} do
    owner = Sandbox.start_owner!(Repo, shared: true)
    proxy = proxy_for(manager, owner)
    Link.reset_cache()

    task =
      try do
        :ok = :sys.suspend(manager)
        task = Task.async(&catching_parent?/0)
        await_queued_checkout(manager, task.pid)
        task
      after
        safe_resume(manager)
      end

    try do
      assert {:ok, false} = Task.await(task, 5_000)
    after
      proxy_ref = Process.monitor(proxy)
      :ok = Sandbox.stop_owner(owner)
      assert_receive {:DOWN, ^proxy_ref, :process, ^proxy, _}, 1_000
    end
  end

  test "negative control: a warm cache does not reach the Repo", %{manager: manager} do
    owner = Sandbox.start_owner!(Repo, shared: true)
    proxy = proxy_for(manager, owner)
    Link.reset_cache()

    # A successful load with the owner live caches the state.
    assert {:ok, false} = catching_parent?()
    assert {_loaded_at, _state} = :persistent_term.get(@cache_key, :unset)

    proxy_ref = Process.monitor(proxy)
    :ok = Sandbox.stop_owner(owner)
    assert_receive {:DOWN, ^proxy_ref, :process, ^proxy, _}, 1_000

    try do
      :ok = :sys.suspend(manager)
      task = Task.async(&catching_parent?/0)
      assert {:ok, {:ok, false}} = Task.yield(task, 1_000)
      assert queued_checkouts(manager) == []
    after
      safe_resume(manager)
    end
  end

  defp catching_parent? do
    {:ok, Link.parent?()}
  catch
    :exit, reason -> {:exit, reason, __STACKTRACE__}
  end

  # On failure, name the exit and its frames (module/function/arity only:
  # the exit term's own detail carries the pool's options).
  defp describe({:exit, reason, stack}) do
    tag =
      case reason do
        {r, {m, f, _args}} -> {r, {m, f}}
        {r, _} when is_atom(r) -> r
        r when is_atom(r) -> r
        _ -> :other
      end

    frames =
      Enum.map(stack, fn {m, f, a, _} -> {m, f, if(is_list(a), do: length(a), else: a)} end)

    "exit " <> inspect(tag) <> " via " <> inspect(frames, limit: :infinity)
  end

  defp describe(other), do: inspect(other)

  defp proxy_for(manager, owner) do
    assert {:owner, _ref, proxy} = Map.fetch!(:sys.get_state(manager).checkouts, owner)
    assert is_pid(proxy)
    proxy
  end

  # Bounded wait (1 s, 5 ms polls) for the client's checkout to sit in the
  # suspended manager's mailbox.
  defp await_queued_checkout(manager, client, deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + 1_000

    cond do
      client in queued_checkouts(manager) ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("no checkout from #{inspect(client)} reached the manager within 1 s")

      true ->
        Process.sleep(5)
        await_queued_checkout(manager, client, deadline)
    end
  end

  defp queued_checkouts(manager) do
    {:messages, messages} = Process.info(manager, :messages)

    for {:db_connection, {client, _ref}, {:checkout, _callers, _start, _queue?}} <- messages,
        do: client
  end

  defp safe_resume(manager) do
    try do
      :sys.resume(manager)
    catch
      # Not suspended (already resumed) or not alive: nothing to undo.
      _, _ -> :ok
    end
  end
end
