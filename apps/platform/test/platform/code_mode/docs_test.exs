defmodule Platform.CodeMode.DocsTest do
  @moduledoc """
  Task 01a114a8 stage 3: `burrow_run_describe` / `Platform.CodeMode.Docs`
  declare exactly the caller's effective tools. The central case is
  negative: a runtime without the `plan` bundle is never shown a `plan_*`
  declaration, because docs that advertise an uncallable tool send a script
  into a `forbidden` it could not have avoided.
  """

  use PlatformWeb.ConnCase, async: false

  import Platform.CodeModeFixtures

  alias Platform.CodeMode.Docs
  alias Platform.Federation.ReturnSchemas
  alias Platform.Federation.ToolAuthorization
  alias Platform.Federation.ToolSurface

  setup do
    %{agent: insert_agent!()}
  end

  # A declaration line for a top-level binding: `  plan_get(args...`.
  # Only inside `declare const burrow`, and not the generic `call`.
  defp declared(docs) do
    [_preamble, burrow] = String.split(docs, "declare const burrow: {", parts: 2)

    ~r/^  ([a-z_.]+)\(/m
    |> Regex.scan(burrow)
    |> Enum.map(&List.last/1)
    |> Enum.reject(&(&1 == "call"))
  end

  defp indexed(docs), do: Regex.scan(~r/^burrow\.([a-z_.]+)\(/m, docs) |> Enum.map(&List.last/1)

  describe "the effective surface, and nothing else" do
    test "a runtime without `plan` gets no plan_* tool in the index or the declarations",
         %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode", "task"]))

      index = Docs.render(runtime)
      assert "task_get" in indexed(index)
      assert Enum.filter(indexed(index), &String.starts_with?(&1, "plan_")) == []

      {:ok, described} =
        Docs.describe(runtime, %{"tools" => ["task_get", "plan_get", "plan_create"]})

      assert described.tools == ["task_get"]
      assert described.not_available == ["plan_get", "plan_create"]
      assert declared(described.docs) == ["task_get"]

      # A bundle the runtime does not hold declares nothing.
      {:ok, by_bundle} = Docs.describe(runtime, %{"bundle" => "plan"})
      assert by_bundle.tools == []
      assert declared(by_bundle.docs) == []
      refute "plan" in by_bundle.bundles
    end

    test "POSITIVE CONTROL: a runtime WITH `plan` is shown plan_get", %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode", "task", "plan"]))

      assert "plan_get" in indexed(Docs.render(runtime))

      {:ok, described} = Docs.describe(runtime, %{"tools" => ["plan_get"]})
      assert described.tools == ["plan_get"]
      assert described.not_available == []
      assert declared(described.docs) == ["plan_get"]
    end

    test "the index lists exactly the effective tools minus burrow_run", %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode", "canvas"]))

      expected = ToolAuthorization.tool_names(runtime) -- ["burrow_run"]
      {:ok, index} = Docs.describe(runtime, %{})

      assert Enum.sort(index.tools) == Enum.sort(expected)
      assert Enum.sort(indexed(index.docs)) == Enum.sort(expected)
      refute "burrow_run" in index.tools
      assert "burrow_run_describe" in index.tools
    end

    test "an external principal's docs hold only chat tools" do
      %{runtime: runtime} = external_runtime!(bundles(["code_mode", "task", "plan"]))

      {:ok, index} = Docs.describe(runtime, %{})
      assert index.tools != []
      assert Enum.all?(index.tools, &ToolSurface.external_chat_tool?/1)
    end
  end

  describe "declarations" do
    setup %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode", "task", "canvas"]))
      %{runtime: runtime}
    end

    test "a typed tool renders its argument and return types", %{runtime: runtime} do
      docs = Docs.render(runtime, tools: ["task_get"])

      assert docs =~ "  task_get(args: {\n"
      assert docs =~ "    task_id: string;"
      assert docs =~ "    blocked_reason_at: string | null;"
      assert docs =~ "    inserted_at: string;"
      assert docs =~ "    sponsor: {\n"
      # The return type is declared, so the prose `Returns:` is not repeated.
      refute docs =~ "Returns:"

      # Usage prose is behind detail: "full" (task 01a115b5 stage 2).
      assert Docs.render(runtime, tools: ["task_get"], detail: "full") =~ "When to use:"
    end

    test "an untyped tool returns unknown and carries its prose Returns", %{runtime: runtime} do
      docs = Docs.render(runtime, tools: ["task_create"])
      assert docs =~ ~r/^  task_create\(args\??: \{$/m
      assert docs =~ ~r/^  \}\): unknown;$/m
      assert docs =~ "Returns:"
    end

    # Task 01a14a7f stage 3: the canvas tools lost their dots. Their legacy
    # dotted names are still BOUND (`burrow.canvas.create`), but are never
    # described, so nothing nests under `canvas` any more.
    test "canvas tools render flat by their underscore names", %{runtime: runtime} do
      docs = Docs.render(runtime, bundle: "canvas")
      assert docs =~ ~r/^  canvas_create\(args/m
      refute docs =~ "\n  canvas: {\n"
      assert docs =~ "call(name: string, args?: Record<string, unknown>): unknown;"
    end

    test "federation_status declares its filters and its union-free row", %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode"]))
      docs = Docs.render(runtime, tools: ["federation_status"])

      assert docs =~ "args?: {"
      assert docs =~ "    online?: boolean;"
      assert docs =~ "    runtime_ids?: Array<string>;"
      assert docs =~ "    fields?: Array<string>;"

      assert docs =~
               ~s(client_build_status?: "reported" | "unresolved" | "not_reported" | "no_client_info";)
    end

    test "a malformed argument is refused recoverably", %{runtime: runtime} do
      assert {:error, %{code: "invalid_tools", recoverable: true}} =
               Docs.describe(runtime, %{"tools" => "task_get"})

      assert {:error, %{code: "invalid_bundle"}} = Docs.describe(runtime, %{"bundle" => 3})
    end
  end

  describe "detail (task 01a115b5 stage 2)" do
    @three ["task_list", "stage_list", "execution_lease_list"]

    setup %{agent: agent} do
      {runtime, token} = insert_runtime!(agent, bundles(["code_mode", "task", "plan"]))
      %{runtime: runtime, token: token}
    end

    # Measured on test-host with this test's runtime (bundles default + code_mode +
    # task + plan), byte_size of `docs` and of the /mcp tools/call text block:
    #
    #   before this stage (= detail "full" now): docs 11,479 B, text 11,875 B
    #     (the 01a114a8 rig measured 12,208 B; -2.7%)
    #   summary, types only:                     docs  4,218 B, text  4,560 B
    #
    # The plan's ceiling was 4,096 B for both. Types alone miss it, and no
    # whitespace-only compaction reaches it for the text block without
    # breaking an existing assertion (one-lining closed objects of <= 4
    # scalars: ~4,474 B, and it collapses task_get's `sponsor: {`; capping
    # indentation at depth 2: ~4,366 B). So, per the plan's fallback, the
    # ceiling is the measured value rounded up to the next 256 B, and both
    # stay under 6,164 B (6,439 B tool-by-tool minus the 275 B burrow_run
    # result).
    #
    # Re-measured by task 01a11ec3 stage 1, whose task item schema gained four
    # provenance fields (origin, trust, external_repository_identity,
    # external_issue_number) that task_list's summary types now print:
    # docs 4,421 B (was <= 4,352). Re-pinned by the same rule, measured value
    # rounded up to the next 256 B; the text ceiling moves by the same 256 B.
    # Both remain under 6,164 B. The alternative, shortening unrelated return
    # schema descriptions to fit the old ceiling, was tried at 2e607e870 and
    # reverted: it deleted the tie-break order and the phase_assignees shape
    # from the docs to make room.
    @docs_ceiling 4_608
    @text_ceiling 4_864

    test "CEILING: three tools in summary detail fit the measured ceiling",
         %{runtime: runtime, token: token} do
      {:ok, described} = Docs.describe(runtime, %{"tools" => @three})
      assert Enum.sort(described.tools) == Enum.sort(@three)
      assert byte_size(described.docs) <= @docs_ceiling

      %{"result" => %{"content" => [%{"text" => text} | _]}} =
        mcp_call(token, "burrow_run_describe", %{"tools" => @three})

      assert byte_size(text) <= @text_ceiling
      assert @text_ceiling < 6_164

      %{"result" => %{"content" => [%{"text" => full} | _]}} =
        mcp_call(token, "burrow_run_describe", %{"tools" => @three, "detail" => "full"})

      assert byte_size(full) > byte_size(text)
      assert Jason.decode!(full)["docs"] =~ "Limitations:"
    end

    test "full carries Limitations and When to use; summary carries neither",
         %{runtime: runtime} do
      {:ok, full} = Docs.describe(runtime, %{"tools" => ["task_list"], "detail" => "full"})
      assert full.docs =~ "Limitations:"
      assert full.docs =~ "When to use:"

      for args <- [
            %{"tools" => ["task_list"]},
            %{"tools" => ["task_list"], "detail" => "summary"}
          ] do
        {:ok, summary} = Docs.describe(runtime, args)
        refute summary.docs =~ "Limitations:"
        refute summary.docs =~ "When to use:"
        # One summary line per tool: the first sentence of its description.
        assert summary.docs =~
                 "  /** List tasks with optional filters. */\n  task_list(args?: {\n"
      end
    end

    test "summary keeps the types: same declarations, a property NAMED description survives",
         %{runtime: runtime} do
      summary = Docs.render(runtime, tools: @three)
      full = Docs.render(runtime, tools: @three, detail: :full)

      strip = fn docs ->
        docs
        |> String.split("\n")
        |> Enum.reject(&String.match?(&1, ~r/^\s*(\/\*\*|\*)/))
      end

      assert strip.(summary) == strip.(full)
      assert summary =~ ~r/^      description: string \| null;$/m
    end

    test "an unknown detail is refused recoverably", %{runtime: runtime} do
      assert {:error, %{code: "invalid_detail", recoverable: true}} =
               Docs.describe(runtime, %{"tools" => ["task_list"], "detail" => "bogus"})
    end
  end

  describe "ts_type/2" do
    test "covers nullable, enums, unions, arrays, open and closed objects" do
      assert Docs.ts_type(%{"type" => ["string", "null"]}) == "string | null"
      assert Docs.ts_type(%{"type" => "string", "enum" => ["a", "b"]}) == ~s("a" | "b")

      assert Docs.ts_type(%{"type" => "array", "items" => %{"type" => "integer"}}) ==
               "Array<number>"

      assert Docs.ts_type(%{"type" => "object"}) == "Record<string, unknown>"

      assert Docs.ts_type(%{"oneOf" => [%{"type" => "boolean"}, %{"type" => "null"}]}) ==
               "boolean | null"

      closed = %{
        "type" => "object",
        "properties" => %{"a" => %{"type" => "string"}, "b-c" => %{"type" => "number"}},
        "required" => ["a"],
        "additionalProperties" => false
      }

      assert Docs.ts_type(closed) == "{\n  a: string;\n  \"b-c\"?: number;\n}"
      assert Docs.ts_type(%{}) == "unknown"
    end
  end

  describe "burrow_run_describe over /mcp" do
    test "is in the code_mode bundle, conforms to its schema, and is ledgered", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

      tools = mcp(token, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"])
      assert "burrow_run_describe" in tools

      body =
        mcp_call(token, "burrow_run_describe", %{"tools" => ["federation_status", "plan_get"]})

      json = result_json(body)

      schema = ExJsonSchema.Schema.resolve(ReturnSchemas.for_tool("burrow_run_describe"))
      assert :ok = ExJsonSchema.Validator.validate(schema, json)
      assert json["tools"] == ["federation_status"]
      assert json["not_available"] == ["plan_get"]
    end

    test "a default runtime cannot call it", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles([]))
      assert mcp_call(token, "burrow_run_describe", %{})["error"]["code"] == -32001
    end
  end

  describe "the global's name (task 01a14b9e-50a4 stage 1)" do
    test "the index and the declarations name burrow and BurrowError, never suite",
         %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode", "task", "canvas"]))

      {:ok, index} = Docs.describe(runtime, %{})
      {:ok, described} = Docs.describe(runtime, %{"tools" => ["task_get", "canvas_create"]})

      # Positive control: the docs are not empty, so "no `suite`" is not vacuous.
      assert "task_get" in indexed(index.docs)
      assert declared(described.docs) |> Enum.sort() == ["canvas_create", "task_get"]

      assert described.docs =~ "declare const burrow: {"
      assert described.docs =~ "interface BurrowError extends Error"
      assert described.docs =~ "same result or BurrowError"
      assert index.docs =~ "bound on `burrow`"

      for docs <- [index.docs, described.docs] do
        # The legacy global is never listed: no `suite.` call path, no
        # `declare const suite`, no `SuiteError`, no "bound on `suite`".
        refute docs =~ ~r/(^|[^A-Za-z_])suite\./m
        refute docs =~ "const suite"
        refute docs =~ "`suite`"
        refute docs =~ "SuiteError"
      end
    end
  end

  describe "query (task 01a23500 stage 3)" do
    setup %{agent: agent} do
      {runtime, _} = insert_runtime!(agent, bundles(["code_mode", "task", "canvas", "memory"]))
      %{runtime: runtime}
    end

    # name, bundle and first description sentence: the three fields a query
    # searches, lowercased.
    defp haystack(runtime, name) do
      tool = Enum.find(ToolAuthorization.effective_tools(runtime), &(&1.name == name))
      first = tool[:description] |> to_string() |> String.split(~r/(?<=\.)\s/, parts: 2) |> hd()
      String.downcase("#{tool.name} #{tool.bundle} #{first}")
    end

    test "query canvas returns only tools matching canvas, every canvas tool among them",
         %{runtime: runtime} do
      {:ok, result} = Docs.describe(runtime, %{"query" => "canvas"})

      canvas_bundle =
        runtime
        |> ToolAuthorization.effective_tools()
        |> Enum.filter(&(&1.bundle == "canvas"))
        |> Enum.map(& &1.name)

      assert canvas_bundle != []
      assert Enum.all?(canvas_bundle, &(&1 in result.tools))
      assert Enum.all?(result.tools, &(haystack(runtime, &1) =~ "canvas"))
      refute "task_get" in result.tools
      refute "memory_search" in result.tools
      assert result.matched == length(result.tools)
      assert Enum.sort(indexed(result.docs)) == Enum.sort(result.tools)
      refute Map.has_key?(result, :hint)
    end

    test "a query is case-insensitive", %{runtime: runtime} do
      {:ok, lower} = Docs.describe(runtime, %{"query" => "canvas"})
      {:ok, upper} = Docs.describe(runtime, %{"query" => "CANVAS"})
      assert upper.tools == lower.tools
    end

    test "a multi-term query ANDs its terms", %{runtime: runtime} do
      {:ok, task} = Docs.describe(runtime, %{"query" => "task"})
      {:ok, get} = Docs.describe(runtime, %{"query" => "get"})
      {:ok, both} = Docs.describe(runtime, %{"query" => "task get"})

      assert "task_get" in both.tools
      assert both.matched < task.matched
      assert both.matched < get.matched
      assert Enum.all?(both.tools, &(&1 in task.tools and &1 in get.tools))

      assert Enum.all?(both.tools, fn name ->
               hay = haystack(runtime, name)
               hay =~ "task" and hay =~ "get"
             end)
    end

    test "a query naming an unheld tool returns nothing for it", %{agent: agent, runtime: runtime} do
      {:ok, result} = Docs.describe(runtime, %{"query" => "plan_approve"})
      assert result.tools == []
      assert result.matched == 0

      # Positive control: the same query on a runtime holding `plan` finds it.
      {with_plan, _} = insert_runtime!(agent, bundles(["code_mode", "plan"]))
      {:ok, held} = Docs.describe(with_plan, %{"query" => "plan_approve"})
      assert "plan_approve" in held.tools
    end

    test "query plus bundle narrows within the bundle", %{runtime: runtime} do
      {:ok, result} = Docs.describe(runtime, %{"query" => "get", "bundle" => "task"})
      {:ok, whole} = Docs.describe(runtime, %{"bundle" => "task"})

      assert "task_get" in result.tools
      assert length(result.tools) < length(whole.tools)

      bundles =
        runtime
        |> ToolAuthorization.effective_tools()
        |> Map.new(&{&1.name, &1.bundle})

      assert Enum.all?(result.tools, &(bundles[&1] == "task"))
      assert Enum.all?(result.tools, &(haystack(runtime, &1) =~ "get"))
      assert result.matched == length(result.tools)
      assert Enum.sort(declared(result.docs)) == Enum.sort(result.tools)
    end

    test "zero matches is an empty index plus a hint naming bundles, not an error",
         %{runtime: runtime} do
      assert {:ok, result} = Docs.describe(runtime, %{"query" => "zzqqxx nothing"})
      assert result.tools == []
      assert result.matched == 0
      assert indexed(result.docs) == []
      assert result.hint =~ "bundles"
      assert result.bundles != []
    end

    test "a non-string query is refused recoverably", %{runtime: runtime} do
      assert {:error, %{code: "invalid_query", recoverable: true}} =
               Docs.describe(runtime, %{"query" => 3})

      assert {:error, %{code: "invalid_query"}} = Docs.describe(runtime, %{"query" => ["a"]})
    end

    test "the default no-argument index is unchanged", %{runtime: runtime} do
      {:ok, index} = Docs.describe(runtime, %{})
      expected = ToolAuthorization.tool_names(runtime) -- ["burrow_run"]

      assert Enum.sort(index.tools) == Enum.sort(expected)
      assert index.matched == length(expected)
      assert index.docs == Docs.render(runtime)
      assert index.docs =~ "// #{length(expected)} tools are bound on `burrow` for this runtime."
      refute Map.has_key?(index, :hint)
    end

    test "a query result over /mcp conforms to the return schema", %{agent: agent} do
      {_runtime, token} = insert_runtime!(agent, bundles(["code_mode", "canvas"]))
      schema = ExJsonSchema.Schema.resolve(ReturnSchemas.for_tool("burrow_run_describe"))

      hit = result_json(mcp_call(token, "burrow_run_describe", %{"query" => "canvas"}))
      assert :ok = ExJsonSchema.Validator.validate(schema, hit)
      assert hit["matched"] > 0

      miss = result_json(mcp_call(token, "burrow_run_describe", %{"query" => "zzqqxx"}))
      assert :ok = ExJsonSchema.Validator.validate(schema, miss)
      assert miss["matched"] == 0
      assert miss["hint"] =~ "bundles"
    end

    test "burrow_run_describe declares its query parameter" do
      tool = Enum.find(ToolSurface.tool_definitions(), &(&1.name == "burrow_run_describe"))
      assert %{type: "string", required: false} = tool.parameters.query
      assert tool.description =~ "query"
      assert tool.returns =~ "matched"
    end
  end

  defp external_runtime!(bundles) do
    org = Platform.Tenancy.get_org_by_slug!("globex")
    external = Platform.ExternalUserFixtures.create_user!()

    {:ok, _} =
      Platform.Tenancy.mark_membership_external(%{user_id: external.id, org_id: org.id})

    {runtime, token} = insert_runtime!(insert_agent!(), bundles, external.id)
    %{runtime: runtime, token: token}
  end
end
