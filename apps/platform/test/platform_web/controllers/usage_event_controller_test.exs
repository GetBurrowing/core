defmodule PlatformWeb.UsageEventControllerTest do
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Analytics.UsageEvent
  alias Platform.Repo

  @valid_body %{
    "model" => "anthropic/claude-sonnet-4-6",
    "provider" => "anthropic",
    "session_key" => "sess-test-001",
    "input_tokens" => 1500,
    "output_tokens" => 800,
    "cost_usd" => 0.023,
    "latency_ms" => 3200,
    "tool_calls" => ["read", "exec"]
  }

  # An active runtime bound to an agent, unless `attrs` says otherwise
  # (`status:`, or `agent: false` for an agentless row).
  defp create_runtime_with_token(attrs \\ []) do
    {raw_token, _runtime} = create_runtime(attrs)
    raw_token
  end

  defp create_runtime(attrs) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "usage_test_#{n}@example.com",
        name: "Usage Test User",
        oidc_sub: "oidc-usage-test-#{n}"
      })

    agent_id =
      if Keyword.get(attrs, :agent, true) do
        %Agent{}
        |> Agent.changeset(%{
          slug: "usage-agent-#{n}",
          name: "Usage Agent #{n}",
          status: "active"
        })
        |> Repo.insert!()
        |> Map.fetch!(:id)
      end

    raw_token = AgentRuntime.generate_token()
    hashed = AgentRuntime.hash_token(raw_token)

    {:ok, runtime} =
      %AgentRuntime{}
      |> AgentRuntime.changeset(%{
        runtime_id: "usage-rt-#{n}",
        owner_user_id: user.id,
        agent_id: agent_id,
        auth_token_hash: hashed,
        status: Keyword.get(attrs, :status, "active")
      })
      |> Repo.insert()

    {raw_token, runtime}
  end

  defp post_usage(conn, token) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/internal/usage-events", @valid_body)
  end

  defp post_usage(conn, token, body) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/internal/usage-events", body)
  end

  defp usage_rows(session_key) do
    Repo.all(from(e in UsageEvent, where: e.session_key == ^session_key))
  end

  describe "POST /api/internal/usage-events" do
    test "returns 201 with valid token and data", %{conn: conn} do
      token = create_runtime_with_token()

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/internal/usage-events", @valid_body)

      assert %{"id" => id} = json_response(conn, 201)
      assert is_binary(id)
    end

    test "returns 401 with missing authorization header", %{conn: conn} do
      conn =
        conn
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/internal/usage-events", @valid_body)

      assert %{"error" => "missing authorization header"} = json_response(conn, 401)
    end

    test "returns 401 with invalid token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer invalid-token-value")
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/internal/usage-events", @valid_body)

      assert %{"error" => "invalid token"} = json_response(conn, 401)
    end

    # Scope added by Dalton (task 01a1b34b stage 4): the token must belong to
    # an active runtime bound to an agent, as on every other runtime auth path.
    test "returns 401 for a suspended runtime's token", %{conn: conn} do
      token = create_runtime_with_token(status: "suspended")
      assert %{"error" => "invalid token"} = json_response(post_usage(conn, token), 401)
    end

    test "returns 401 for a revoked runtime's token", %{conn: conn} do
      # Inserted directly with its hash kept: revoke_runtime/1 clears the hash,
      # so this is the row a status check alone must refuse.
      token = create_runtime_with_token(status: "revoked")
      assert %{"error" => "invalid token"} = json_response(post_usage(conn, token), 401)
    end

    test "returns 401 for an active runtime with no agent", %{conn: conn} do
      token = create_runtime_with_token(agent: false)
      assert %{"error" => "invalid token"} = json_response(post_usage(conn, token), 401)
    end

    test "returns 201 for an active runtime bound to an agent", %{conn: conn} do
      token = create_runtime_with_token()
      assert %{"id" => _} = json_response(post_usage(conn, token), 201)
    end

    test "returns 422 with invalid data", %{conn: conn} do
      token = create_runtime_with_token()

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("content-type", "application/json")
        |> post(~p"/api/internal/usage-events", %{})

      assert %{"errors" => errors} = json_response(conn, 422)
      assert Map.has_key?(errors, "model")
      assert Map.has_key?(errors, "provider")
      assert Map.has_key?(errors, "session_key")
    end
  end

  # Task 01a2acfd stage 1: a value the integer column cannot hold is a 422
  # naming the field, not a DBConnection.EncodeError and a 500; each row says
  # which runtime sent it; and a refused token's sender is named in the log.
  describe "column range, sender and request log" do
    setup do
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "cache_read_tokens past the column: 422 naming it, no row", %{conn: conn} do
      token = create_runtime_with_token()

      body =
        Map.merge(@valid_body, %{
          "session_key" => "sess-rt-0001",
          "cache_read_tokens" => 2_924_641_294
        })

      assert %{"errors" => errors} = json_response(post_usage(conn, token, body), 422)
      assert errors["cache_read_tokens"] == ["must be less than or equal to 2147483647"]
      assert usage_rows("sess-rt-0001") == []
    end

    test "parts that fit but sum past the column: 422 naming total_tokens", %{conn: conn} do
      token = create_runtime_with_token()

      body =
        Map.merge(@valid_body, %{
          "session_key" => "sess-rt-0002",
          "input_tokens" => 600_000_000,
          "output_tokens" => 600_000_000,
          "cache_read_tokens" => 600_000_000,
          "cache_write_tokens" => 600_000_000
        })

      assert %{"errors" => errors} = json_response(post_usage(conn, token, body), 422)
      assert errors["total_tokens"] == ["must be less than or equal to 2147483647"]
      refute Map.has_key?(errors, "input_tokens")
      refute Map.has_key?(errors, "cache_read_tokens")
      assert usage_rows("sess-rt-0002") == []
    end

    test "a client-sent metadata.runtime_id is replaced by the token's runtime", %{conn: conn} do
      {token, runtime} = create_runtime([])

      body =
        Map.merge(@valid_body, %{
          "session_key" => "sess-rt-0003",
          "metadata" => %{"runtime_id" => "spoofed", "harness" => "claude-code"}
        })

      log =
        capture_log([level: :info], fn ->
          assert %{"id" => _} = json_response(post_usage(conn, token, body), 201)
        end)

      assert [event] = usage_rows("sess-rt-0003")
      assert event.metadata["runtime_id"] == runtime.runtime_id
      assert event.metadata["harness"] == "claude-code"

      assert log =~ "status=201"
      assert log =~ "runtime_id=#{runtime.runtime_id}"
      assert log =~ ~s(harness="claude-code")
      assert log =~ "running_total_present=false"
      assert log =~ ~s(session_key="sess-rt-0003")
      refute log =~ "spoofed"
      refute log =~ token
    end

    test "a body without metadata is stored with the token's runtime id", %{conn: conn} do
      {token, runtime} = create_runtime([])
      body = Map.put(@valid_body, "session_key", "sess-rt-0004")

      assert %{"id" => _} = json_response(post_usage(conn, token, body), 201)
      assert [event] = usage_rows("sess-rt-0004")
      assert event.metadata["runtime_id"] == runtime.runtime_id
    end

    test "401 for a revoked token names its runtime, never the token", %{conn: conn} do
      {token, runtime} = create_runtime(status: "revoked")

      log =
        capture_log([level: :info], fn ->
          assert %{"error" => "invalid token"} = json_response(post_usage(conn, token), 401)
        end)

      assert log =~ "status=401"
      assert log =~ "runtime_id=#{runtime.runtime_id}"
      assert log =~ "revoked"
      refute log =~ token
      refute log =~ AgentRuntime.hash_token(token)
    end

    test "a 401 for a suspended or agentless runtime's token names why", %{conn: conn} do
      {suspended, suspended_rt} = create_runtime(status: "suspended")
      {agentless, agentless_rt} = create_runtime(agent: false)

      log =
        capture_log([level: :info], fn ->
          assert json_response(post_usage(conn, suspended), 401)
          assert json_response(post_usage(conn, agentless), 401)
        end)

      assert log =~ "runtime_id=#{suspended_rt.runtime_id} reason=suspended"
      assert log =~ "runtime_id=#{agentless_rt.runtime_id} reason=agentless"
    end

    test "a 401 for a token of no runtime says so", %{conn: conn} do
      log =
        capture_log([level: :info], fn ->
          assert json_response(post_usage(conn, "tok-matches-nothing-0001"), 401)
        end)

      assert log =~ "status=401"
      assert log =~ "matches no runtime"
      refute log =~ "tok-matches-nothing-0001"
    end
  end

  # Task 01a2acfd stage 2: over HTTP a running total stores only what is new
  # against the session's last reported total (Platform.Analytics.UsageReport).
  describe "running totals" do
    defp running_total(key, values) do
      Map.merge(
        %{
          "model" => "claude-opus-4-6",
          "provider" => "anthropic",
          "session_key" => key,
          "running_total" => true,
          "metadata" => %{"harness" => "claude-code"}
        },
        values
      )
    end

    defp base_row!(key, reported, inserted_at) do
      Repo.insert!(%UsageEvent{
        model: "claude-opus-4-6",
        provider: "anthropic",
        session_key: key,
        cache_read_tokens: 10,
        total_tokens: 10,
        metadata: %{"harness" => "claude-code", "reported_total" => reported},
        inserted_at: inserted_at
      })
    end

    test "T2: past the column as a total, the difference fits: 201, one row", %{conn: conn} do
      token = create_runtime_with_token()
      key = "sess-rt-t2-0001"
      base_row!(key, %{"cache_read_tokens" => 2_900_000_000}, DateTime.utc_now())

      body = running_total(key, %{"cache_read_tokens" => 2_924_641_294})

      assert %{"id" => id, "ids" => [id]} = json_response(post_usage(conn, token, body), 201)
      assert %UsageEvent{} = row = Repo.get!(UsageEvent, id)
      assert row.cache_read_tokens == 24_641_294
      assert row.metadata["reported_total"]["cache_read_tokens"] == 2_924_641_294
      assert length(usage_rows(key)) == 2
    end

    test "T3: the same total twice: the second is 200 stored false", %{conn: conn} do
      token = create_runtime_with_token()
      key = "sess-rt-t3-0001"
      body = running_total(key, %{"input_tokens" => 1_000})

      assert %{"id" => _} = json_response(post_usage(conn, token, body), 201)

      assert %{"id" => nil, "stored" => false} = json_response(post_usage(conn, token, body), 200)

      assert length(usage_rows(key)) == 1
    end

    test "T4e: a recent base and a difference past the column: 422 naming it", %{conn: conn} do
      token = create_runtime_with_token()
      key = "sess-rt-t4e-0101"
      base_row!(key, %{"cache_read_tokens" => 1_000}, DateTime.add(DateTime.utc_now(), -1, :hour))
      body = running_total(key, %{"cache_read_tokens" => 3_000_001_000})

      log =
        capture_log([level: :warning], fn ->
          assert %{"errors" => errors} = json_response(post_usage(conn, token, body), 422)
          assert errors["cache_read_tokens"] == ["must be less than or equal to 2147483647"]
        end)

      assert log =~ ~s(session_key="#{key}")
      assert length(usage_rows(key)) == 1
    end

    test "T12: a decreasing segment list: 422 naming segments", %{conn: conn} do
      token = create_runtime_with_token()
      key = "sess-rt-t12-0101"

      segments = [
        %{"model" => "claude-opus-4-6", "input_tokens" => 150},
        %{"model" => "claude-sonnet-4-6", "input_tokens" => 140}
      ]

      body = running_total(key, %{"input_tokens" => 140, "segments" => segments})

      assert %{"errors" => %{"segments" => [_]}} =
               json_response(post_usage(conn, token, body), 422)

      assert usage_rows(key) == []
    end

    test "T9: a client-sent reported_total is discarded on a plain report", %{conn: conn} do
      token = create_runtime_with_token()
      key = "sess-rt-t9-0101"

      body =
        Map.merge(@valid_body, %{
          "session_key" => key,
          "metadata" => %{"reported_total" => %{"input_tokens" => 1}}
        })

      assert %{"id" => _} = json_response(post_usage(conn, token, body), 201)
      assert [event] = usage_rows(key)
      refute Map.has_key?(event.metadata, "reported_total")
    end

    # Architect, 2 Jan 2027: a marked running total whose metadata is not a map
    # would otherwise be stored without the server-set runtime_id.
    test "a running total whose metadata is not a map: 422 naming metadata, no row", %{
      conn: conn
    } do
      token = create_runtime_with_token()
      key = "sess-rt-meta-0101"
      body = running_total(key, %{"input_tokens" => 100, "metadata" => "not-a-map"})

      assert %{"errors" => %{"metadata" => [_]}} =
               json_response(post_usage(conn, token, body), 422)

      plain = Map.merge(@valid_body, %{"session_key" => key, "metadata" => "not-a-map"})

      assert %{"errors" => %{"metadata" => [_]}} =
               json_response(post_usage(conn, token, plain), 422)

      assert usage_rows(key) == []
    end

    # The payload the stage-3 hook sends for its two-task fixture
    # (scripts/agent-hooks/fixtures/claude-code-transcript-two-tasks.jsonl):
    # an untasked first segment, cumulative values, integer wall_ms, and a top
    # level equal to the last segment.
    test "the hook's segmented payload is accepted, one row per segment", %{conn: conn} do
      token = create_runtime_with_token()
      key = "sess-rt-hook-0101"
      t1 = "0aaa1111-1111-7111-8111-111111111111"
      s1 = "0aaa1111-5555-7555-8555-555555555555"
      t2 = "0bbb2222-2222-7222-8222-222222222222"
      s2 = "0bbb2222-6666-7666-8666-666666666666"
      a = "claude-opus-5-5"
      b = "claude-sonnet-4-6"

      segment = fn task, stage, model, [i, o, cr, cw, turns, tools, wall] ->
        %{
          "task_id" => task,
          "stage_id" => stage,
          "model" => model,
          "input_tokens" => i,
          "output_tokens" => o,
          "cache_read_tokens" => cr,
          "cache_write_tokens" => cw,
          "turns" => turns,
          "client_tool_calls" => tools,
          "wall_ms" => wall
        }
      end

      segments = [
        segment.(nil, nil, a, [1, 10, 100, 5, 1, 0, 5000]),
        segment.(t1, s1, a, [3, 30, 300, 5, 2, 1, 70_000]),
        segment.(t1, s1, b, [6, 60, 600, 5, 3, 1, 90_000]),
        segment.(t1, s1, a, [10, 100, 1000, 15, 4, 1, 110_000]),
        segment.(t2, s2, a, [15, 150, 1500, 15, 5, 2, 191_000]),
        segment.(nil, nil, a, [21, 210, 2100, 15, 6, 2, 250_000])
      ]

      body = %{
        "model" => a,
        "provider" => "anthropic",
        "session_key" => key,
        "task_id" => nil,
        "input_tokens" => 21,
        "output_tokens" => 210,
        "cache_read_tokens" => 2100,
        "cache_write_tokens" => 15,
        "tool_calls" => ["Bash", "Read"],
        "running_total" => true,
        "started_at" => DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.to_iso8601(),
        "segments" => segments,
        "metadata" => %{
          "turns" => 6,
          "client_tool_calls" => 2,
          "wall_ms" => 250_000,
          "harness" => "claude-code"
        }
      }

      assert %{"ids" => ids} = json_response(post_usage(conn, token, body), 201)
      assert length(ids) == 6
      rows = usage_rows(key)
      assert Enum.sum(Enum.map(rows, & &1.input_tokens)) == 21
      assert Enum.sum(Enum.map(rows, & &1.cache_read_tokens)) == 2100
      assert Enum.count(rows, &is_nil(&1.task_id)) == 2
      assert Enum.count(rows, &(&1.model == b)) == 1
    end
  end
end
