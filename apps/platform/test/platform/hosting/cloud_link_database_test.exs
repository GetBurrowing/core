defmodule Platform.Hosting.CloudLinkDatabaseTest do
  @moduledoc """
  `CloudLink` and `GatewayRoute` while the database is away, or the stored row can't be
  read (task 01a29583): what is stored stays, nothing is acknowledged, one line is
  logged, and the next poll stores the answer. `CloudLink` must not end: restarted, it
  polls at once, and the application's supervisor gives up after a few rounds.

  Connections of its own instead of `DataCase`'s, because a test takes them away.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Platform.AsyncAssertions

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.DatabaseAway
  alias Platform.Hosting.{CloudLink, GatewayRoute}
  alias Platform.Repo

  @slug "hosting.gateway_route"
  @url "https://cloud.db.test/v1"
  @old "bgw_cloud-link-database-test-old"
  @new "bgw_cloud-link-database-test-new"
  @config [url: "https://cloud.db.test", token: "link-token-db-test"]

  setup context do
    Req.Test.set_req_test_to_shared(context)
    test = self()

    # Each answer waits for the test, so that it decides what the database does then.
    Req.Test.stub(CloudLink, fn conn ->
      if conn.request_path == "/api/installs/v1/link" do
        send(test, {:asked, self()})

        receive do
          {:answer, %{} = link} -> Req.Test.json(conn, link)
          {:answer, token} -> Req.Test.json(conn, link(token))
        end
      else
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:ack, Jason.decode!(body)})
        if Application.get_env(:platform, :hold_ack_db_test), do: hold(test)
        Req.Test.json(conn, %{ok: true})
      end
    end)

    GatewayRoute.reset_cache()
    on_exit(fn -> GatewayRoute.reset_cache() end)
    :ok
  end

  defp link(token) do
    %{
      "agent_credits" => true,
      "ai_usage_suspended" => false,
      "gateway" => %{"base_url" => @url, "token" => token}
    }
  end

  # With a sender for the install's mail in the same answer.
  defp link_with_mail(token) do
    Map.put(link(token), "system_mail", %{
      "smtp_host" => "smtp.db.test",
      "from" => "burrow@db.test",
      "username" => "u",
      "password" => "mail-password-db-test"
    })
  end

  defp hold(test) do
    send(test, {:acking, self()})

    receive do
      :go -> :ok
    end
  end

  defp connect! do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> if Process.alive?(owner), do: Sandbox.stop_owner(owner) end)
    owner
  end

  defp start! do
    start_supervised!({CloudLink, name: :link_db_test, config: @config, poll_ms: 3_600_000})
  end

  defp answer!(pid, token) do
    assert_receive {:asked, asker}, 5_000
    send(asker, {:answer, token})
    _ = :sys.get_state(pid)
  end

  defp poll!(pid, token) do
    send(pid, :poll)
    answer!(pid, token)
  end

  # The vault's row fails: `:write` refuses a changed value, `:read` the note of its use
  # that every read makes, so that a write after it would work.
  defp fail!(what, code) do
    on =
      case what do
        :write -> "INSERT OR UPDATE OF encrypted_data"
        :read -> "UPDATE OF last_used_at"
      end

    Repo.query!(
      "CREATE FUNCTION away_01a29583() RETURNS trigger LANGUAGE plpgsql AS " <>
        "$$ BEGIN RAISE EXCEPTION 'away' USING ERRCODE = '#{code}'; END $$"
    )

    Repo.query!(
      "CREATE TRIGGER away_01a29583 BEFORE #{on} ON vault_credentials " <>
        "FOR EACH ROW EXECUTE FUNCTION away_01a29583()"
    )
  end

  defp back!, do: Repo.query!("DROP FUNCTION away_01a29583() CASCADE")

  defp row! do
    %{rows: [[value]]} =
      Repo.query!("SELECT encrypted_data FROM vault_credentials WHERE slug = $1", [@slug])

    value
  end

  # Somebody else has the connection; the link waits for it.
  defp lose!(pid, go) do
    spawn(fn -> Repo.query("SELECT pg_sleep(30)") end)
    Process.sleep(300)
    go.()

    assert_eventually(
      fn ->
        {:current_stacktrace, trace} = Process.info(pid, :current_stacktrace)
        Enum.any?(trace, &match?({DBConnection.Holder, _, _, _}, &1))
      end,
      5_000
    )
  end

  # What a restart would find.
  defp stored do
    GatewayRoute.reset_cache()
    {GatewayRoute.resolve(), GatewayRoute.last_refusal()}
  end

  defp store_old! do
    {:ok, _} = GatewayRoute.apply_link(link(@old))
    GatewayRoute.record_refusal(:out_of_credits, %{})
    assert {{:gateway, @url, @old}, %{code: :out_of_credits}} = held = stored()
    held
  end

  describe "the link outlives" do
    # Mutant: the exit isn't one of the database -> red.
    test "a connection lost while the first answer after a start is stored" do
      owner = connect!()

      log =
        capture_log(fn ->
          pid = start!()
          assert_receive {:asked, asker}, 5_000

          lose!(pid, fn -> send(asker, {:answer, @new}) end)
          Sandbox.stop_owner(owner)
          _ = :sys.get_state(pid)
          assert Process.whereis(:link_db_test) == pid

          connect!()
          poll!(pid, @new)
          assert Process.whereis(:link_db_test) == pid
          assert {{:gateway, @url, @new}, nil} = stored()
        end)

      assert [_one] = Regex.scan(~r/\[hosting\] \w+ \w+/, log)
      refute log =~ @new
    end

    # Mutant: the exit let through there -> red.
    test "a connection lost after the token was stored, before the mail's sender is" do
      Application.put_env(:platform, :hold_ack_db_test, true)
      on_exit(fn -> Application.delete_env(:platform, :hold_ack_db_test) end)
      owner = connect!()

      log =
        capture_log(fn ->
          pid = start!()
          assert_receive {:asked, asker}, 5_000
          send(asker, {:answer, link_with_mail(@new)})
          assert_receive {:acking, acker}, 5_000
          lose!(pid, fn -> send(acker, :go) end)
          Sandbox.stop_owner(owner)
          _ = :sys.get_state(pid)
          assert Process.whereis(:link_db_test) == pid
        end)

      assert log =~ "cloud_link system_mail_failed"
      refute log =~ "mail-password-db-test"
    end

    # Mutant: the exit let through there -> red.
    test "a connection lost after the rollup part was read, before it is stored" do
      owner = connect!()
      test = self()

      log =
        capture_log(fn ->
          pid = start!()
          assert_receive {:asked, asker}, 5_000
          hold_after_read!(pid, "hosting.rollup_link", test)
          rollup = %{"role" => "child", "hq" => %{"token" => "brl_db-test"}}
          send(asker, {:answer, Map.put(link(@new), "rollup", rollup)})
          assert_receive {:read, ^pid}, 5_000
          lose!(pid, fn -> send(pid, :go) end)
          Sandbox.stop_owner(owner)
          _ = :sys.get_state(pid)
          assert Process.whereis(:link_db_test) == pid
        end)

      assert log =~ "cloud_link rollup_database_away"
      refute log =~ "brl_db-test"
    end

    # `pid` stops after its query for `slug`, until it hears `:go`.
    defp hold_after_read!(pid, slug, test) do
      id = {__MODULE__, slug}

      :telemetry.attach(
        id,
        [:platform, :repo, :query],
        fn _event, _times, meta, _config ->
          if self() == pid and slug in List.wrap(meta.params) and meta.query =~ ~r/^SELECT/ do
            :telemetry.detach(id)
            send(test, {:read, pid})

            receive do
              :go -> :ok
            end
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    # As measured: the server ends the connection while the token is written. Mutants:
    # each code missing; the token acknowledged all the same -> red.
    for code <- ["57P01", "57P02", "57P03"] do
      test "a database that stops with #{code}: a new token waits, then is acknowledged" do
        connect!()
        pid = start!()
        answer!(pid, @old)
        assert_receive {:ack, %{"token_sha256_prefix" => old_print}}, 5_000
        fail!(:write, unquote(code))

        # One line, though the answer holds more to store.
        log = capture_log(fn -> poll!(pid, link_with_mail(@new)) end)
        assert [_one] = Regex.scan(~r/\[hosting\] \w+ \w+/, log)
        refute log =~ @new
        assert Process.whereis(:link_db_test) == pid
        refute_received {:ack, _}
        back!()
        assert {{:gateway, @url, @old}, nil} = stored()

        poll!(pid, @new)
        assert_receive {:ack, %{"status" => "token_applied", "token_sha256_prefix" => print}}
        assert print == GatewayRoute.fingerprint(@new) and print != old_print
        assert {{:gateway, @url, @new}, nil} = stored()
      end
    end

    # Mutant: every error of the database is taken for an outage -> red.
    test "nothing else: another fault of the database still shows" do
      connect!()

      for code <- ["42501", "08006"] do
        fail!(:write, code)
        {:ok, pid} = GenServer.start(CloudLink, settings(), name: :link_db_test)
        ref = Process.monitor(pid)
        assert_receive {:asked, asker}, 5_000

        capture_log(fn ->
          send(asker, {:answer, @new})
          assert_receive {:DOWN, ^ref, _, _, {%Postgrex.Error{}, _}}, 5_000
        end)

        back!()
      end
    end

    defp settings, do: Map.new([poll_ms: 3_600_000] ++ @config)
  end

  describe "a stored row that couldn't be read" do
    # Mutant: the change is made to an empty state -> red.
    test "is left alone, though the write after it would work" do
      connect!()
      held = store_old!()
      fail!(:read, "57P03")

      log =
        capture_log(fn ->
          GatewayRoute.reset_cache()
          assert GatewayRoute.record_refusal(:monthly_cap_reached, %{}) == :ok
        end)

      back!()
      assert stored() == held
      assert log =~ "refusal_not_stored database_away"
      fail!(:read, "57P03")

      _log =
        capture_log(fn ->
          assert GatewayRoute.apply_link(link(@new)) == {:error, :database_away}
          assert GatewayRoute.apply_link(link(nil)) == {:error, :database_away}
          assert GatewayRoute.apply_link(%{}) == {:error, :database_away}
        end)

      back!()
      assert stored() == held

      # The refusal is held in memory, so clearing it goes on to the row.
      fail!(:read, "57P03")
      assert capture_log(fn -> GatewayRoute.clear_refusal() end) =~ "refusal_not_stored"
      back!()
      assert stored() == held
    end

    # Mutant: acknowledged after a failed read -> red.
    test "acknowledges nothing: neither a new token nor a missing one" do
      connect!()
      held = store_old!()
      pid = start!()
      answer!(pid, @old)
      assert_receive {:ack, %{"status" => "token_applied"}}, 5_000
      fail!(:read, "57P01")

      capture_log(fn ->
        poll!(pid, nil)
        poll!(pid, @new)
      end)

      back!()
      assert stored() == held
      refute_received {:ack, _}

      poll!(pid, @new)
      print = GatewayRoute.fingerprint(@new)
      assert_receive {:ack, %{"token_sha256_prefix" => ^print}}
    end

    test "because it can't be decrypted is left alone too, and the link lives" do
      connect!()
      _held = store_old!()
      Repo.query!("UPDATE vault_credentials SET encrypted_data = '\\x00ff'")
      GatewayRoute.reset_cache()

      log =
        capture_log(fn ->
          assert GatewayRoute.apply_link(link(@new)) == {:error, :unreadable}
          assert GatewayRoute.record_refusal(:monthly_cap_reached, %{}) == :ok
          pid = start!()
          answer!(pid, @new)
          assert Process.whereis(:link_db_test) == pid
        end)

      assert log =~ "cloud_link unreadable"
      refute log =~ @new
      refute_received {:ack, _}
      assert row!() == <<0, 255>>
      assert GatewayRoute.current() == :none
    end

    # Mutant: every answer of the vault but a value means nothing is stored -> red.
    test "is never remembered as nothing stored" do
      connect!()
      held = store_old!()
      GatewayRoute.reset_cache()
      fail!(:read, "57P01")
      capture_log(fn -> assert GatewayRoute.current() == :none end)
      back!()
      assert {GatewayRoute.resolve(), GatewayRoute.last_refusal()} == held

      # The vault refuses a name that it holds twice.
      GatewayRoute.reset_cache()
      twin = Ecto.UUID.generate()
      {:ok, _} = Platform.Vault.put(@slug, :api_key, "x", scope: {:workspace, twin})

      capture_log(fn ->
        assert GatewayRoute.current() == :none
        assert GatewayRoute.apply_link(link(@new)) == {:error, :unreadable}
      end)

      Repo.query!("DELETE FROM vault_credentials WHERE scope_type = 'workspace'")
      assert {GatewayRoute.resolve(), GatewayRoute.last_refusal()} == held
    end
  end

  test "what counts as the database being away" do
    checkout = {DBConnection.Holder, :checkout, [self(), []]}

    assert DatabaseAway.away?(:exit, {:noproc, checkout})
    assert DatabaseAway.away?(:exit, {{:shutdown, :x}, checkout})
    assert DatabaseAway.away?(:error, %DBConnection.ConnectionError{message: "x"})

    refute DatabaseAway.away?(:exit, {:noproc, {GenServer, :call, [self(), :x, 1]}})
    refute DatabaseAway.away?(:exit, :shutdown)
    refute DatabaseAway.away?(:error, %Postgrex.Error{message: "x"})
    refute DatabaseAway.away?(:error, %RuntimeError{message: "x"})
  end
end
