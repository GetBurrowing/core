defmodule Platform.CodeMode.BurrowRunTest do
  @moduledoc """
  Task 01a114a8 stage 2: `burrow_run` over the real `/mcp` transport. The
  outer call is authorized by `ToolCall.invoke/4` like any tool, the bundle
  is off by default, and the ledger holds the run's fingerprint (never its
  script, inputs or result) plus one row per inner call.

  Task 01a14b9e-50a4 stage 1 renamed the tool from `suite_run` and the
  script global from `suite`. The old tool name is a hidden alias and the old
  global is the same object as `burrow`; "the legacy names" below pins both.
  """

  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.CodeModeFixtures

  alias Platform.Agents.AgentRuntime
  alias Platform.CodeMode.Bindings
  alias Platform.CodeMode.Limits
  alias Platform.CodeMode.Run
  alias Platform.CodeMode.Slots
  alias Platform.Federation
  alias Platform.Federation.ToolAuthorization
  alias Platform.Federation.ToolCallRecord
  alias Platform.Repo

  @sentinel "sk-live-SENTINEL"

  setup do
    %{agent: insert_agent!()}
  end

  describe "the bundle" do
    test "code_mode is grantable and not a default" do
      assert "code_mode" in Platform.Access.RuntimeProfiles.valid_modules()
      refute "code_mode" in AgentRuntime.default_tool_profile()
    end

    test "a default runtime does not see burrow_run and is refused -32001", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, AgentRuntime.default_tool_profile())

      tools = mcp(token, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"])
      refute "burrow_run" in tools

      body = mcp_call(token, "burrow_run", %{"script" => "1"})
      assert body["error"]["code"] == -32001
    end

    test "a runtime granted code_mode sees burrow_run", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      tools = mcp(token, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"])
      assert "burrow_run" in tools
    end

    test "bindings are the runtime's effective tools minus burrow_run, plus held legacy names",
         %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode", "canvas"]))

      expected = ToolAuthorization.tool_names(runtime) -- ["burrow_run"]
      assert "canvas_create" in expected

      # Task 01a14a7f stage 3: the dotted alias of every held tool is bound
      # after the listed names, and no alias of an unheld tool is.
      legacy =
        for {name, canonical} <- Enum.sort(Platform.Federation.ToolAliases.aliases()),
            canonical in expected,
            do: name

      assert "canvas.create" in legacy
      refute "prototype.publish" in legacy
      # The run tool's own legacy name is never bound (burrow_run is not),
      # the describe tool's is (burrow_run_describe is held).
      refute "suite_run" in legacy
      assert "suite_run_describe" in legacy
      assert Bindings.tool_names(runtime) == expected ++ legacy

      {:ok, body} =
        Run.execute(runtime, "[typeof burrow.canvas.create, typeof burrow.burrow_run]")

      # burrow_run is not BOUND; an unbound name still resolves to a caller
      # that the host refuses, so typeof is "function" for both.
      assert body.result == ["function", "function"]

      {:ok, body} = Run.execute(runtime, "Object.keys(burrow).includes('burrow_run')")
      assert body.result == false
    end
  end

  # Task 01a23500 stage 3: with the compact listing a small local model sees
  # only this description and burrow_run_describe. Each assertion pins one of
  # the sentences it must contain; rewording one fails this test.
  describe "the description" do
    @example "const t = burrow.task_get({task_id: inputs.id}); ({title: t.title, status: t.status})"

    test "burrow_run description teaches a small model" do
      tool =
        Enum.find(Platform.Federation.ToolSurface.tool_definitions(), &(&1.name == "burrow_run"))

      text = tool.description

      # (a) everything is reached through this tool, listed or not
      assert text =~
               "Every Burrow tool you may call is reached through burrow_run, including tools that are not in your tool list."

      # (b) discovery: query first, then types
      assert text =~ ~s|burrow_run_describe({query: "task"})|
      assert text =~ ~s|burrow_run_describe({tools: ["task_get"]})|

      # (c) one worked example, verbatim
      assert text =~ @example
      assert text =~ ~s|inputs: {id: "..."}|
      assert text =~ ~s|{ok: true, result: {title: "...", status: "..."}}|

      # (d) synchronous calls
      assert text =~ "Calls are synchronous: no await, no promises."
      assert text =~ "returns the tool's data or throws"

      # (e) the error shapes, with both kind lists
      assert text =~ "an Error with `kind`, `code` and `message`"

      assert text =~
               "forbidden | tool_error | result_too_large | invalid_args | call_limit | store_error"

      assert text =~ "{ok: false, error: {kind, message}}"

      assert text =~
               "timeout | memory | fuel | call_limit | output_limit | script_error | forbidden"

      # Limits stay in `limitations` (ToolDoc folds it into MCP); not repeated.
      refute text =~ "64 MB"
      assert tool.limitations =~ "64 MB of memory"
      assert tool.limitations =~ "store.set(key, value, {ttl: seconds})"
    end

    test "the worked example runs as written", %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode", "task"]))

      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "Example #{u()}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, task} = Platform.Tasks.create_task(%{project_id: project.id, title: "Example #{u()}"})

      assert {:ok, %{ok: true, result: result}} =
               Run.execute(runtime, @example, inputs: %{"id" => task.id})

      assert result == %{"title" => task.title, "status" => to_string(task.status)}
    end
  end

  describe "the legacy names (task 01a14b9e-50a4 stage 1)" do
    test "tools/list carries burrow_run and burrow_run_describe and neither suite name",
         %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      tools = mcp(token, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"])
      assert "burrow_run" in tools
      assert "burrow_run_describe" in tools
      refute "suite_run" in tools
      refute "suite_run_describe" in tools
    end

    test "a suite_run call whose script uses suite.task_get AND burrow.task_get succeeds, suite === burrow",
         %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode", "task"]))

      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "Legacy #{u()}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, task} =
        Platform.Tasks.create_task(%{project_id: project.id, title: "Legacy task #{u()}"})

      script = """
      const a = suite.task_get({task_id: inputs.task_id});
      const b = burrow.task_get({task_id: inputs.task_id});
      let name = null;
      try { suite.call('task_get', {task_id: 'not-a-uuid'}); } catch (e) { name = e.name; }
      [a.id === inputs.task_id, b.id === inputs.task_id, a.title === b.title, suite === burrow, name]
      """

      body =
        mcp_call(token, "suite_run", %{"script" => script, "inputs" => %{"task_id" => task.id}})

      assert %{
               "ok" => true,
               "result" => [true, true, true, true, "BurrowError"],
               "run_id" => run_id
             } =
               result_json(body)

      # The ledger records the name the caller SENT; the run is still
      # fingerprinted and attributed by its inputs, as a burrow_run row is.
      outer = Repo.get!(ToolCallRecord, run_id)
      assert outer.tool == "suite_run"
      assert outer.status == "ok"
      assert outer.script_bytes == byte_size(script)
      assert {outer.task_id, outer.attribution} == {task.id, "explicit_arg"}
      assert ["task_get", "task_get", "task_get"] == Enum.map(inner_rows(run_id), & &1.tool)
    end

    test "suite_run_describe answers as burrow_run_describe", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      legacy = result_json(mcp_call(token, "suite_run_describe", %{}))
      canonical = result_json(mcp_call(token, "burrow_run_describe", %{}))
      assert legacy == canonical
      assert legacy["docs"] =~ "burrow."
    end

    test "a nested run is refused under either name", %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode"]))

      for name <- ~w(burrow_run suite_run) do
        assert {:ok, %{ok: true, result: [kind, message]}} =
                 Run.execute(runtime, """
                 try { burrow.call('#{name}', {script: '1'}); ['none', ''] }
                 catch (e) { [e.kind, e.message] }
                 """)

        assert kind == "forbidden"
        assert message =~ "#{name} cannot be called from inside burrow_run"
      end
    end

    test "a runtime without code_mode is refused under both names with one reason",
         %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, AgentRuntime.default_tool_profile())

      legacy = mcp_call(token, "suite_run", %{"script" => "1"})
      canonical = mcp_call(token, "burrow_run", %{"script" => "1"})

      assert legacy["error"]["code"] == -32001
      assert canonical["error"]["code"] == -32001

      assert String.replace(legacy["error"]["message"], "suite_run", "burrow_run") ==
               canonical["error"]["message"]

      assert canonical["error"]["message"] =~ "requires permission"
    end
  end

  describe "attribution by inputs (task 01a114a8 stage 4)" do
    test "the run and an id-less inner call take the task from inputs; an inner call naming its own task keeps it",
         %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))
      task_id = Ecto.UUID.generate()
      other = Ecto.UUID.generate()

      script = """
      burrow.federation_status({});
      try { burrow.task_get({task_id: inputs.other}); } catch (e) {}
      1
      """

      body =
        mcp_call(token, "burrow_run", %{
          "script" => script,
          "inputs" => %{"task_id" => task_id, "other" => other}
        })

      assert %{"ok" => true, "run_id" => run_id} = result_json(body)

      outer = Repo.get!(ToolCallRecord, run_id)
      assert {outer.task_id, outer.attribution} == {task_id, "explicit_arg"}

      assert [status, get] = inner_rows(run_id)

      assert {status.tool, status.task_id, status.attribution} ==
               {"federation_status", task_id, "explicit_arg"}

      assert {get.tool, get.task_id, get.attribution} == {"task_get", other, "explicit_arg"}
    end

    test "a run with no ids in inputs attributes nothing from them", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      body =
        mcp_call(token, "burrow_run", %{
          "script" => "burrow.federation_status({}); 1",
          "inputs" => %{"task_id" => "not-a-uuid"}
        })

      assert %{"ok" => true, "run_id" => run_id} = result_json(body)
      assert Repo.get!(ToolCallRecord, run_id).attribution == "unattributed"
      assert [%{attribution: "unattributed", task_id: nil}] = inner_rows(run_id)
    end
  end

  describe "POST /mcp tools/call burrow_run" do
    test "runs, returns the result, and ledgers the run and its inner calls", %{agent: agent} do
      {runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      script = """
      const a = burrow.federation_status({});
      const b = burrow.call('federation_status', {});
      console.log('two calls');
      ({n: inputs.n + 1, same: a.length === b.length})
      """

      # The run's one log line is :info; test.exs keeps the primary level
      # higher, so raise this module's level for the capture.
      Logger.put_module_level(Platform.CodeMode.Run, :info)
      on_exit(fn -> Logger.delete_module_level(Platform.CodeMode.Run) end)

      log =
        capture_log([level: :debug], fn ->
          body = mcp_call(token, "burrow_run", %{"script" => script, "inputs" => %{"n" => 41}})
          send(self(), {:body, body})
        end)

      assert_received {:body, body}
      result = result_json(body)

      assert %{
               "ok" => true,
               "result" => %{"n" => 42, "same" => true},
               "logs" => ["two calls"],
               "calls" => 2,
               "run_id" => run_id
             } = result

      assert is_integer(result["elapsed_ms"])

      outer = Repo.get!(ToolCallRecord, run_id)
      assert outer.tool == "burrow_run"
      assert outer.status == "ok"
      assert outer.error_kind == nil
      assert outer.parent_run_id == nil
      assert outer.runtime_id == runtime.runtime_id
      assert outer.script_bytes == byte_size(script)

      assert outer.script_sha256 ==
               :crypto.hash(:sha256, script) |> Base.encode16(case: :lower)

      assert [%{tool: "federation_status"}, %{tool: "federation_status"}] = inner_rows(run_id)

      assert log =~ "[CodeMode] burrow_run run=#{run_id}"
      refute log =~ "two calls"
      refute log =~ "federation_status({})"
    end

    test "SENTINEL in the script and inputs reaches no row and no log", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      script = "const k = '#{@sentinel}'; console.log(k); [k, inputs.key]"

      log =
        capture_log([level: :debug], fn ->
          body =
            mcp_call(token, "burrow_run", %{"script" => script, "inputs" => %{"key" => @sentinel}})

          assert %{"ok" => true} = result_json(body)
        end)

      refute log =~ "SENTINEL"

      refute Repo.query!("SELECT row_to_json(d)::text FROM dispatch_tool_calls d").rows
             |> inspect()
             |> String.contains?("SENTINEL")
    end

    test "a missing script is a recoverable tool error", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      body = mcp_call(token, "burrow_run", %{"inputs" => %{}})
      assert body["result"]["isError"] == true
      assert %{"code" => "missing_script"} = result_json(body)
    end

    test "a script error is a successful call with ok:false", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      body = mcp_call(token, "burrow_run", %{"script" => "nope()"})
      assert body["result"]["isError"] == false
      assert %{"ok" => false, "error" => %{"kind" => "script_error"}} = result_json(body)
    end
  end

  describe "a failed run in the ledger (task 01a115b5 stage 1)" do
    test "a script error keeps its wire shape and is ledgered as error with its kind", %{
      agent: agent
    } do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      body = mcp_call(token, "burrow_run", %{"script" => "nope()"})
      assert body["result"]["isError"] == false

      assert %{"ok" => false, "error" => %{"kind" => "script_error"}, "run_id" => run_id} =
               result_json(body)

      row = Repo.get!(ToolCallRecord, run_id)
      assert row.tool == "burrow_run"
      assert row.status == "error"
      assert row.error_kind == "script_error"
      assert row.script_bytes == 6
    end

    test "a run stopped at the call limit is ledgered as call_limit", %{agent: agent} do
      previous = Application.get_env(:platform, Platform.CodeMode)
      Application.put_env(:platform, Platform.CodeMode, max_calls: 2)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:platform, Platform.CodeMode, previous),
          else: Application.delete_env(:platform, Platform.CodeMode)
      end)

      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      script = "for (let i = 0; i < 3; i++) burrow.federation_status({})"
      body = mcp_call(token, "burrow_run", %{"script" => script})
      assert body["result"]["isError"] == false

      assert %{"ok" => false, "error" => %{"kind" => "call_limit"}, "calls" => 2} =
               result = result_json(body)

      row = Repo.get!(ToolCallRecord, result["run_id"])
      assert row.status == "error"
      assert row.error_kind == "call_limit"
      # The inner calls that ran are still ledgered as ok.
      assert [%{status: "ok"}, %{status: "ok"}] = inner_rows(result["run_id"])
    end

    test "SENTINEL in a thrown error's message reaches no row and no log", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      Logger.put_module_level(Platform.CodeMode.Run, :info)
      on_exit(fn -> Logger.delete_module_level(Platform.CodeMode.Run) end)

      log =
        capture_log([level: :debug], fn ->
          body =
            mcp_call(token, "burrow_run", %{"script" => "throw new Error('#{@sentinel}')"})

          send(self(), {:body, body})
        end)

      assert_received {:body, body}

      assert %{"ok" => false, "error" => %{"kind" => "script_error"}, "run_id" => run_id} =
               result_json(body)

      assert Repo.get!(ToolCallRecord, run_id).status == "error"
      refute log =~ "SENTINEL"

      refute Repo.query!("SELECT row_to_json(d)::text FROM dispatch_tool_calls d").rows
             |> inspect()
             |> String.contains?("SENTINEL")
    end
  end

  describe "the runtime is reloaded per inner call" do
    test "a grant revoked between two calls refuses the second", %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode"]))
      run_id = Platform.Types.UUIDv7.generate()

      host =
        Bindings.host(%{
          runtime_pk: runtime.id,
          runtime_id: runtime.runtime_id,
          agent_id: agent.id,
          run_id: run_id,
          store_scope: "runtime:" <> runtime.runtime_id,
          limits: Limits.get(),
          counter: Bindings.new_counter()
        })

      assert %{"ok" => true} = Jason.decode!(host.("federation_status", "{}"))

      {:ok, _} = Platform.Access.RuntimeProfiles.set_tool_profile(runtime, ["code_mode", "space"])

      assert %{"ok" => false, "kind" => "forbidden"} =
               Jason.decode!(host.("federation_status", "{}"))

      assert [%{status: "ok"}, %{status: "denied"}] = inner_rows(run_id)
    end
  end

  describe "concurrency" do
    test "a third concurrent run for one runtime is refused, not queued", %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode"]))
      holders = for _ <- 1..2, do: hold_slot(runtime.runtime_id)

      assert {:error, %{code: "concurrency_limit", recoverable: true}} =
               Run.execute(runtime, "1")

      Enum.each(holders, &release_holder/1)
      assert {:ok, %{ok: true, result: 1}} = Run.execute(runtime, "1")
    end

    test "the node cap refuses a run from another runtime", %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode"]))
      holder = hold_slot("some-other-runtime-#{u()}")
      limits = %{Limits.get() | global_concurrency: 1}

      assert {:error, %{code: "concurrency_limit", error: message}} =
               Run.execute(runtime, "1", limits: limits)

      assert message =~ "the node already has 1"
      release_holder(holder)
    end
  end

  describe "store" do
    test "a value set in one run is read in the next, then expires", %{agent: agent} do
      {runtime, _token} = insert_runtime!(agent, bundles(["code_mode"]))

      assert {:ok, %{ok: true, result: true}} =
               Run.execute(runtime, "store.set('k', {v: 1}, {ttl: 60})")

      assert {:ok, %{ok: true, result: %{"v" => 1}}} = Run.execute(runtime, "store.get('k')")

      # Another session does not see it.
      assert {:ok, %{ok: true, result: nil}} =
               Run.execute(runtime, "store.get('k')", session: "elsewhere")

      Platform.CodeMode.Store.sweep(System.system_time(:millisecond) + 61_000)
      assert {:ok, %{ok: true, result: nil}} = Run.execute(runtime, "store.get('k')")
    end
  end

  defp hold_slot(runtime_id) do
    test = self()

    pid =
      spawn(fn ->
        {:ok, slot} = Slots.acquire(runtime_id)
        send(test, {:held, self()})

        receive do
          :release -> Slots.release(slot)
        end

        send(test, {:released, self()})
      end)

    assert_receive {:held, ^pid}
    pid
  end

  defp release_holder(pid) do
    send(pid, :release)
    assert_receive {:released, ^pid}
    # The cast is processed before this call returns.
    _ = Slots.held()
  end
end
