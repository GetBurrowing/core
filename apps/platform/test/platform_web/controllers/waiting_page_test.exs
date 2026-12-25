defmodule PlatformWeb.WaitingPageTest do
  @moduledoc """
  The page a person gets while the database is away (task 01a2aa81 stage 4), and the
  small address it asks, `GET /ready`. What the page's script does is tested in
  `assets/test/lib/page_retry.test.js`.

  NOT async: takes the database away from a process of the running application.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.DatabaseFaults

  alias Platform.DatabaseAway.Check
  alias Platform.Repo

  @text "Burrow isn't available right now. This page will come back by itself."
  @plain "Internal Server Error"

  defp page(kind, reason, method \\ "GET") do
    Phoenix.Template.render_to_string(PlatformWeb.ErrorHTML, "500", "html",
      kind: kind,
      reason: reason,
      conn: %Plug.Conn{method: method}
    )
  end

  defp postgres(code), do: %Postgrex.Error{postgres: %{pg_code: code}}

  describe "the page" do
    test "waits when the database was away, in each shape of that" do
      lost = {:noproc, {DBConnection.Holder, :checkout, [self(), []]}}

      for {kind, reason} <- [
            {:error, %DBConnection.ConnectionError{message: "secret"}},
            {:error, postgres("57P01")},
            {:exit, lost}
          ] do
        html = page(kind, reason)
        doc = LazyHTML.from_document(html)
        assert html =~ ~r/\A\s*<!DOCTYPE html>/
        assert doc |> LazyHTML.query("body") |> LazyHTML.text() |> String.trim() == @text
        assert doc |> LazyHTML.query(~s(head script[src="/page_retry.js"])) |> Enum.count() == 1
        dark = ~s(head meta[name="color-scheme"][content="light dark"])
        assert doc |> LazyHTML.query(dark) |> Enum.count() == 1
        assert doc |> LazyHTML.query("meta[name=viewport]") |> Enum.count() == 1
        refute html =~ @plain
        refute html =~ "secret"
      end
    end

    # Mutants: every 500 waits, a POST waits -> red.
    test "is today's plain text for a real fault, and for a form that was sent" do
      away = %DBConnection.ConnectionError{message: "x"}

      for {kind, reason, method} <- [
            {:error, %RuntimeError{}, "GET"},
            {:error, postgres("23505"), "GET"},
            {:error, postgres("08006"), "GET"},
            {:exit, :noproc, "GET"},
            {:error, away, "POST"},
            {:error, away, "DELETE"}
          ] do
        assert page(kind, reason, method) == @plain
      end

      render =
        &Phoenix.Template.render_to_string(PlatformWeb.ErrorHTML, &1, "html",
          kind: :error,
          reason: away,
          conn: %Plug.Conn{}
        )

      assert render.("404") == "Not Found"
    end

    test "is what a request gets that meets no database, and its script loads", %{conn: conn} do
      conn = init_test_session(conn, current_user_id: Ecto.UUID.generate())

      with_fault!(:refused, fn ->
        {500, headers, body} = assert_error_sent(500, fn -> get(conn, "/tasks") end)
        assert {_, "text/html" <> _} = List.keyfind(headers, "content-type", 0)
        assert body =~ @text

        script = get(build_conn(), "/page_retry.js")
        assert script.status == 200

        assert script.resp_body ==
                 File.read!(Application.app_dir(:platform, "priv/static/page_retry.js"))
      end)
    end

    test "is not what an API gets", %{conn: conn} do
      conn =
        conn
        |> init_test_session(current_user_id: Ecto.UUID.generate())
        |> put_req_header("accept", "application/json")

      with_fault!(:refused, fn ->
        {500, _headers, body} =
          assert_error_sent(500, fn -> get(conn, "/files/blob/#{Ecto.UUID.generate()}") end)

        refute body =~ "page_retry"
      end)
    end
  end

  describe "GET /ready" do
    # Every answer is kept for a second.
    setup do
      Process.sleep(1_050)
      on_exit(fn -> use_repo!(Process.whereis(Check), Repo) end)
    end

    test "is 204 with a database and 503 without, and nothing else", %{conn: conn} do
      ready = get(conn, "/ready")
      assert {ready.status, ready.resp_body} == {204, ""}
      assert get_resp_header(ready, "cache-control") == ["no-store"]
      assert get_resp_header(ready, "set-cookie") == []

      use_repo!(Process.whereis(Check), away_repo!())
      # Mutant: the answer is asked for each time -> red.
      assert get(build_conn(), "/ready").status == 204
      Process.sleep(1_050)
      away = get(build_conn(), "/ready")
      assert {away.status, away.resp_body} == {503, ""}
      # `/health` can't say it.
      assert get(build_conn(), "/health").status == 200
    end

    test "costs one query however many pages ask at the same moment" do
      check = Process.whereis(Check)
      test = self()
      id = {:ready_queries, make_ref()}

      :telemetry.attach(
        id,
        [:platform, :repo, :query],
        fn _, _, _, _ -> send(test, {:query, self()}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      answers =
        1..30 |> Enum.map(fn _ -> Task.async(fn -> Check.answers?() end) end) |> Task.await_many()

      assert Enum.uniq(answers) == [true]
      assert_received {:query, ^check}
      refute_received {:query, ^check}
    end

    # Mutant: the check ends with it -> red.
    for fault <- faults() do
      test "the check outlives #{fault} and says no" do
        check = start_supervised!({Check, name: :check_for_a_fault}, id: :check_for_a_fault)
        test = self()
        ask = fn pid -> spawn(fn -> send(test, {:answer, Check.answers?(pid)}) end) end
        turn = turn!(check, ask, unquote(fault))
        assert turn.down == nil
        assert_receive {:answer, false}, 5_000
      end
    end

    test "is 503 when the check is gone or gives no answer" do
      refute Check.answers?(:nobody_here)
    end

    test "runs no pipeline: no session and no user is read" do
      assert %{pipe_through: []} =
               Phoenix.Router.route_info(PlatformWeb.Router, "GET", "/ready", "any.example.com")
    end
  end
end
