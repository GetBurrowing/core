# Pins `Platform.SandboxHelpers.run_teardown/3` against the REAL sandbox
# (task 01a2aaf3).
#
# The three case templates ran their teardown steps and then stopped the
# sandbox owner, in one `on_exit` callback. A step that failed skipped the
# stop. In shared mode the owner then lived on holding `{:shared, owner}`, and
# every later shared-mode `Sandbox.start_owner!/2` in the run failed in setup
# with `:already_shared`: one failed teardown step cost every test after it.
#
# NOT a case template, on purpose: these tests must own the shared mode
# themselves. `async: false` for the same reason; shared mode is VM-wide.
#
# Every owner started here is stopped by an `on_exit` if it is still alive. A
# shared owner leaked from THIS file would do to the rest of the run exactly
# what the file exists to prevent.
defmodule Platform.SandboxHelpersRunTeardownTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Repo
  alias Platform.SandboxHelpers

  defp start_shared_owner do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> if Process.alive?(owner), do: Sandbox.stop_owner(owner) end)
    owner
  end

  test "a failing step still gives the shared connection back" do
    owner = start_shared_owner()

    assert_raise RuntimeError, "step failed on purpose", fn ->
      SandboxHelpers.run_teardown(owner, fn -> raise "step failed on purpose" end)
    end

    # "The next test gets its connection." Asked first, so that a release that
    # did not happen fails here with the `already_shared` it would cause.
    next = start_shared_owner()
    assert Process.alive?(next)
    refute Process.alive?(owner)
    Sandbox.stop_owner(next)
  end

  test "the step's failure leaves unchanged: raise, exit and throw" do
    owner = start_shared_owner()

    assert_raise ArgumentError, "raised on purpose", fn ->
      SandboxHelpers.run_teardown(owner, fn -> raise ArgumentError, "raised on purpose" end)
    end

    refute Process.alive?(owner)

    owner = start_shared_owner()

    exits = fn -> exit({:exited, :on_purpose}) end
    assert catch_exit(SandboxHelpers.run_teardown(owner, exits)) == {:exited, :on_purpose}

    refute Process.alive?(owner)

    owner = start_shared_owner()

    throws = fn -> throw({:thrown, :on_purpose}) end
    assert catch_throw(SandboxHelpers.run_teardown(owner, throws)) == {:thrown, :on_purpose}

    refute Process.alive?(owner)
  end

  test "control: with the old order the next owner gets already_shared" do
    # The shape the templates had: the steps, then the stop, with no `after`.
    old_order = fn owner, steps ->
      steps.()
      Sandbox.stop_owner(owner)
    end

    owner = start_shared_owner()

    assert_raise RuntimeError, "step failed on purpose", fn ->
      old_order.(owner, fn -> raise "step failed on purpose" end)
    end

    assert Process.alive?(owner)

    # The owner that fails to start logs its own crash; keep it out of the run's output.
    capture_log(fn ->
      error = assert_raise MatchError, fn -> Sandbox.start_owner!(Repo, shared: true) end
      assert Exception.message(error) =~ "already_shared"
    end)

    # So "a second owner starts" in the first test can tell the two orders apart.
    Sandbox.stop_owner(owner)
    next = start_shared_owner()
    assert Process.alive?(next)
    Sandbox.stop_owner(next)
  end

  test "release: :stop_if_alive tolerates an owner that is already gone" do
    owner = start_shared_owner()
    Sandbox.stop_owner(owner)
    refute Process.alive?(owner)

    assert :ok = SandboxHelpers.run_teardown(owner, fn -> :ok end, release: :stop_if_alive)

    # The default does not tolerate it, as before: `Sandbox.stop_owner/1` on a
    # dead owner exits, so no template's present behaviour changed.
    assert {:noproc, _call} = catch_exit(SandboxHelpers.run_teardown(owner, fn -> :ok end))

    # And with a live owner `:stop_if_alive` does stop it.
    owner = start_shared_owner()
    assert :ok = SandboxHelpers.run_teardown(owner, fn -> :ok end, release: :stop_if_alive)
    refute Process.alive?(owner)
  end

  # A drift alarm, NOT the behavioural proof. It reads the three templates as
  # text: each must release through `run_teardown/3` and none may stop the
  # owner itself. That the release really survives a failing step is what the
  # tests above show, against the real sandbox.
  test "no case template stops the owner outside run_teardown" do
    for template <- ~w(data_case.ex conn_case.ex channel_case.ex) do
      path = Path.expand(Path.join("../support", template), __DIR__)

      code =
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
        |> Enum.join("\n")

      assert code =~ "Platform.SandboxHelpers.run_teardown(",
             "#{template} does not release its sandbox owner through run_teardown/3"

      refute code =~ "stop_owner(",
             "#{template} stops the sandbox owner itself, outside run_teardown/3"
    end
  end
end
