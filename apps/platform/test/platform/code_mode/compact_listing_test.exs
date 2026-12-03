defmodule Platform.CodeMode.CompactListingTest do
  @moduledoc """
  Task 01a23500 stage 2: a runtime whose `tool_listing` is `:compact` is
  ADVERTISED only `burrow_run`, `burrow_run_describe` and `send_media`, while
  what it may CALL is unchanged. Listing is advertising; authorization is
  `Platform.Access.Tools.authorize/2`. The three "does not narrow" tests below
  are the ones that go red if the filter is moved into
  `Platform.Access.Tools.effective_tools/1`.
  """

  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.CodeModeFixtures

  alias Platform.Access.RuntimeProfiles
  alias Platform.Federation.ToolAuthorization

  @usual ~w(code_mode task memory canvas messaging)
  @compact ~w(burrow_run burrow_run_describe send_media)

  setup do
    agent = insert_agent!()
    {runtime, token} = insert_runtime!(agent, bundles(@usual))
    %{agent: agent, runtime: runtime, token: token}
  end

  defp listed(token),
    do: mcp(token, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"])

  defp compact!(runtime) do
    {:ok, _} = RuntimeProfiles.set_tool_listing(runtime, :compact)
    :ok
  end

  defp insert_task! do
    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Compact #{u()}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, task} =
      Platform.Tasks.create_task(%{project_id: project.id, title: "Compact task #{u()}"})

    task
  end

  test "compact listing: tools/list returns only the compact set", ctx do
    compact!(ctx.runtime)

    assert Enum.sort(listed(ctx.token)) == Enum.sort(@compact)
  end

  test "full listing: tools/list returns every effective tool, unchanged", ctx do
    expected = ToolAuthorization.tool_names(ctx.runtime)

    assert listed(ctx.token) == expected
    assert length(expected) > length(@compact)
    assert "task_get" in expected
  end

  test "compact listing does not narrow authorization: a direct call to unlisted task_get succeeds",
       ctx do
    compact!(ctx.runtime)
    task = insert_task!()

    refute "task_get" in listed(ctx.token)

    body = mcp_call(ctx.token, "task_get", %{"task_id" => task.id})
    refute Map.has_key?(body, "error")
    assert body["result"]["content"] |> hd() |> Map.fetch!("text") =~ task.id
  end

  test "compact listing does not narrow authorization: burrow_run calls unlisted task_get",
       ctx do
    compact!(ctx.runtime)
    task = insert_task!()

    script = "const t = burrow.task_get({task_id: inputs.id}); ({id: t.id, title: t.title})"

    body =
      mcp_call(ctx.token, "burrow_run", %{"script" => script, "inputs" => %{"id" => task.id}})

    assert %{"ok" => true, "result" => %{"id" => id, "title" => title}} = result_json(body)
    assert {id, title} == {task.id, task.title}
  end

  test "compact listing does not narrow describe: burrow_run_describe still indexes every held tool",
       ctx do
    compact!(ctx.runtime)

    %{"docs" => docs} = result_json(mcp_call(ctx.token, "burrow_run_describe", %{}))

    held = ToolAuthorization.tool_names(ctx.runtime) -- ["burrow_run", "burrow_run_describe"]
    assert "task_get" in held
    assert "canvas_create" in held

    for name <- held do
      assert docs =~ "burrow.#{name}(args)", "describe index dropped held tool #{name}"
    end
  end

  test "a tool the runtime does not hold is still refused, in a script and directly", ctx do
    compact!(ctx.runtime)
    refute "plan_approve" in ToolAuthorization.tool_names(ctx.runtime)

    script = """
    try { burrow.plan_approve({plan_id: "00000000-0000-0000-0000-000000000000"}); "none" }
    catch (e) { e.kind }
    """

    assert %{"ok" => true, "result" => "forbidden"} =
             result_json(mcp_call(ctx.token, "burrow_run", %{"script" => script}))

    body =
      mcp_call(ctx.token, "plan_approve", %{"plan_id" => "00000000-0000-0000-0000-000000000000"})

    assert body["error"]["code"] == -32001
  end

  test "compact on a runtime without code_mode falls back to the full list", ctx do
    {runtime, token} = insert_runtime!(ctx.agent, bundles(~w(task canvas)))
    compact!(runtime)

    {names, log} = with_log(fn -> listed(token) end)

    refute "burrow_run" in names
    assert names == ToolAuthorization.tool_names(runtime)
    assert log =~ "burrow_run"
    assert log =~ runtime.runtime_id
  end

  test "flipping the setting is reflected by the next tools/list with no restart", ctx do
    full = listed(ctx.token)

    compact!(ctx.runtime)
    assert Enum.sort(listed(ctx.token)) == Enum.sort(@compact)

    {:ok, _} = RuntimeProfiles.set_tool_listing(ctx.runtime, :full)
    assert listed(ctx.token) == full

    compact!(ctx.runtime)
    assert Enum.sort(listed(ctx.token)) == Enum.sort(@compact)
  end
end
