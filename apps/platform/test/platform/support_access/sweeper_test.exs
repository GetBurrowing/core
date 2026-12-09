defmodule Platform.SupportAccess.SweeperTest do
  @moduledoc """
  The support access Sweeper is dormant without a vendor key: with
  `SUPPORT_VENDOR_KEYS` unset (`Config.configured?/0` false) a tick writes no
  host state file, updates nothing on the settings row (not even
  `state_file_error` for an unwritable path) and turns no host shell event
  into an audit row.

  Mutation each "no key" test must catch: the `Config.configured?/0` check in
  `Sweeper.tick/1` dropped (the tick always runs `SupportAccess.sweep/1`).
  The "with a key" tests are the positive control: the same setup DOES
  write, so a "no key" pass is not a rig that cannot write.
  """
  # Not async: the support access config is global application env.
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import Platform.SupportAccessFixtures

  alias Platform.Audit.Event
  alias Platform.Repo
  alias Platform.SupportAccess.Config
  alias Platform.SupportAccess.Settings
  alias Platform.SupportAccess.Sweeper

  setup ctx do
    ctx = setup_support_access(ctx)
    set_enabled!(true)
    # A host shell event waiting to be ingested: with the sweep running it
    # becomes a `support.shell_unmatched` row.
    File.write!(ctx.events_path, ~s({"event":"shell_command","session_id":"x"}\n))
    ctx
  end

  defp remove_keys! do
    env = Application.get_env(:platform, :support_access)
    Application.put_env(:platform, :support_access, Keyword.put(env, :vendor_keys, %{}))
    refute Config.configured?()
  end

  defp put_config!(key, value) do
    env = Application.get_env(:platform, :support_access)
    Application.put_env(:platform, :support_access, Keyword.put(env, key, value))
  end

  defp support_rows do
    Repo.all(from(e in Event, where: like(e.event_type, "support.%"), select: e.event_type))
  end

  describe "no vendor key" do
    test "a tick writes no state file, leaves the settings row as it was and audits nothing",
         ctx do
      remove_keys!()
      before = Settings.get()

      assert Sweeper.tick() == :not_configured

      refute File.exists?(ctx.state_path)
      assert Settings.get() == before
      assert support_rows() == []
    end

    test "a tick records no state_file_error for a path it cannot write", ctx do
      remove_keys!()
      put_config!(:state_path, Path.join([Path.dirname(ctx.state_path), "missing", "state.json"]))
      before = Settings.get()

      assert Sweeper.tick() == :not_configured

      assert Settings.get().state_file_error == nil
      assert Settings.get() == before
    end

    test "the running Sweeper, ticking every 20 ms, writes and audits nothing", ctx do
      remove_keys!()
      put_config!(:sweep_interval_ms, 20)
      before = Settings.get()

      start_supervised!(Sweeper)
      Process.sleep(200)
      # A synchronous call returns only after every tick queued before it.
      _ = :sys.get_state(Sweeper)

      refute File.exists?(ctx.state_path)
      assert Settings.get() == before
      assert support_rows() == []
    end
  end

  describe "with a vendor key (positive control)" do
    test "a tick writes the state file, its bookkeeping, and ingests the shell event", ctx do
      assert Config.configured?()

      assert Sweeper.tick() == :ok

      assert File.exists?(ctx.state_path)
      assert %DateTime{} = Settings.get().state_file_written_at
      assert support_rows() == ["support.shell_unmatched"]
    end

    test "a tick records state_file_error for a path it cannot write", ctx do
      put_config!(:state_path, Path.join([Path.dirname(ctx.state_path), "missing", "state.json"]))

      assert Sweeper.tick() == :ok

      assert is_binary(Settings.get().state_file_error)
    end

    test "the running Sweeper, ticking every 20 ms, writes the state file", ctx do
      put_config!(:sweep_interval_ms, 20)

      start_supervised!(Sweeper)
      Process.sleep(200)
      _ = :sys.get_state(Sweeper)

      assert File.exists?(ctx.state_path)
    end
  end
end
