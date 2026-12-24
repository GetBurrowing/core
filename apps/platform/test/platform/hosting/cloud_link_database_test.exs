defmodule Platform.Hosting.CloudLinkDatabaseTest do
  @moduledoc """
  `CloudLink` while the database is away (task 01a29583): the answer is dropped, one
  line is logged, and the next poll stores it. It must not end: restarted, it polls at
  once, and the application's supervisor gives up after a few rounds.

  Connections of its own instead of `DataCase`'s, because the test takes them away.
  Mutants: the exit not caught; the exception not rescued -> red.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Platform.AsyncAssertions

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Hosting.{CloudLink, GatewayRoute}
  alias Platform.Repo

  @token "bgw_cloud-link-database-test"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    test = self()

    # Each answer waits for the test, so that it decides what the database does then.
    Req.Test.stub(CloudLink, fn conn ->
      if conn.request_path == "/api/installs/v1/link" do
        send(test, {:asked, self()})

        receive do
          :answer -> :ok
        end
      end

      Req.Test.json(conn, %{
        agent_credits: true,
        ai_usage_suspended: false,
        gateway: %{base_url: "https://cloud.db.test/v1", token: @token}
      })
    end)

    GatewayRoute.reset_cache()
    on_exit(fn -> GatewayRoute.reset_cache() end)
    :ok
  end

  defp connect! do
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> if Process.alive?(owner), do: Sandbox.stop_owner(owner) end)
    owner
  end

  defp start! do
    config = [url: "https://cloud.db.test", token: "link-token-db-test"]
    start_supervised!({CloudLink, name: :link_db_test, config: config, poll_ms: 3_600_000})
  end

  # The next regular poll, with the database there.
  defp stored_by_the_next_poll!(pid) do
    send(pid, :poll)
    assert_receive {:asked, asker}, 5_000
    send(asker, :answer)
    _ = :sys.get_state(pid)
    assert {:gateway, "https://cloud.db.test/v1", @token} = GatewayRoute.resolve()
  end

  test "the connection is lost while the first answer after a start is stored" do
    owner = connect!()

    log =
      capture_log(fn ->
        pid = start!()
        assert_receive {:asked, asker}, 5_000

        # Somebody else has the connection; the link waits for it; it is gone.
        spawn(fn -> Repo.query("SELECT pg_sleep(30)") end)
        Process.sleep(300)
        send(asker, :answer)

        assert_eventually(
          fn ->
            {:current_stacktrace, trace} = Process.info(pid, :current_stacktrace)
            Enum.any?(trace, &match?({DBConnection.Holder, _, _, _}, &1))
          end,
          5_000
        )

        Sandbox.stop_owner(owner)
        _ = :sys.get_state(pid)
        assert Process.whereis(:link_db_test) == pid

        connect!()
        stored_by_the_next_poll!(pid)
        assert Process.whereis(:link_db_test) == pid
      end)

    assert [_one] = Regex.scan(~r/cloud_link not_stored/, log)
    refute log =~ @token
  end

  test "the database refuses to store an answer" do
    connect!()

    Repo.query!(
      "CREATE FUNCTION refuse_01a29583() RETURNS trigger LANGUAGE plpgsql AS " <>
        "$$ BEGIN RAISE EXCEPTION 'away' USING ERRCODE = '57P03'; END $$"
    )

    Repo.query!(
      "CREATE TRIGGER refuse_01a29583 BEFORE INSERT ON vault_credentials " <>
        "FOR EACH ROW EXECUTE FUNCTION refuse_01a29583()"
    )

    log =
      capture_log(fn ->
        pid = start!()
        assert_receive {:asked, asker}, 5_000
        send(asker, :answer)
        _ = :sys.get_state(pid)
        assert Process.whereis(:link_db_test) == pid

        Repo.query!("DROP TRIGGER refuse_01a29583 ON vault_credentials")
        stored_by_the_next_poll!(pid)
      end)

    assert [_one] = Regex.scan(~r/cloud_link not_stored/, log)
  end
end
