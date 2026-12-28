defmodule Platform.DatabaseAwayTest do
  @moduledoc """
  The exact list of what counts as "the database is away" (task 01a2aa81), with
  real faults of a real connection. `Platform.Hosting.CloudLinkDatabaseTest`
  covers the shapes too.
  """
  use ExUnit.Case, async: false

  import Platform.DatabaseFaults

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.{BackgroundSweep, DatabaseAway, Repo}

  @moduletag :capture_log

  defp fault_of(fun) do
    fun.()
    :none
  catch
    kind, reason -> {kind, reason}
  end

  defp raised_by(sql) do
    :ok = Sandbox.checkout(Repo)
    fault_of(fn -> Repo.query!(sql) end)
  after
    Sandbox.checkin(Repo)
  end

  # Mutants: the exit clause removed; a code missing -> red.
  test "a refused connection, a server that shuts down, a pool that goes away" do
    assert {:error, %DBConnection.ConnectionError{} = refused} =
             with_fault!(:refused, fn -> fault_of(fn -> Repo.query!("SELECT 1") end) end)

    assert {:error, %Postgrex.Error{postgres: %{pg_code: "57P01"}} = shut_down} =
             with_fault!(:shut_down, fn -> fault_of(fn -> Repo.query!("SELECT 1") end) end)

    assert {:exit, {_, {DBConnection.Holder, :checkout, _}} = gone} =
             with_fault!(:pool_gone, fn -> fault_of(fn -> Repo.query!("SELECT 1") end) end)

    assert DatabaseAway.away?(:error, refused)
    assert DatabaseAway.away?(:error, shut_down)
    assert DatabaseAway.away?(:exit, gone)
  end

  # Mutants: every Postgrex.Error; every exit -> red.
  test "nothing else: each goes on with its own error" do
    unique = "INSERT INTO install_sharing (id) VALUES (NULL)"
    lost = "DO $$ BEGIN RAISE EXCEPTION 'x' USING ERRCODE = '08006'; END $$"

    for {sql, code} <- [{unique, "23502"}, {"SELECT * FROM not_here", "42P01"}, {lost, "08006"}] do
      assert {:error, %Postgrex.Error{postgres: %{pg_code: ^code}} = error} = raised_by(sql)
      refute DatabaseAway.away?(:error, error)
      assert ^error = catch_error(BackgroundSweep.turn(:worker, fn -> raise error end))
    end

    call = {:noproc, {GenServer, :call, [:nobody, :x, 5_000]}}

    for reason <- [:shutdown, :normal, call] do
      refute DatabaseAway.away?(:exit, reason)
      assert catch_exit(BackgroundSweep.turn(:worker, fn -> exit(reason) end)) == reason
    end

    refute DatabaseAway.away?(:error, %DBConnection.OwnershipError{message: "x"})
    refute DatabaseAway.away?(:throw, %DBConnection.ConnectionError{message: "x"})
  end
end
