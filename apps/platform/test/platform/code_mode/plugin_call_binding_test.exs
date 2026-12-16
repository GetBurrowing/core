defmodule Platform.CodeMode.PluginCallBindingTest do
  @moduledoc """
  Plugin calls from code mode (task 01a249a1 stage 3), through `burrow_run`
  over `/mcp`, against the generic fixture `tool_alpha` loaded by the real
  loader.

  Mutation probes this file is built to kill:

    (a) binding `plugin.<name>` for every active plugin: "an unseated agent
        gets no burrow.plugin node ..." fails;
    (b) executing the rewritten call without `ToolCall.invoke/4`: "one
        script describes and calls twice ..." fails (no ledger rows);
    (c) inferring the space: "a run without inputs.space_id is refused
        naming it" fails;
    (d) adding plugin_call to ReplyPath's posting set: "on a runtime whose
        harness owns the reply path ..." fails.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Platform.CodeModeFixtures

  alias Platform.Chat
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Spaces, Store}
  alias Platform.Repo

  setup do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "tool_alpha")
    {:ok, _} = Loader.load(root, "tool_alpha")

    agent = insert_agent!()
    {:ok, space} = Spaces.get_or_create("tool_alpha", "item-1")
    {:ok, _} = Spaces.add_agent(space, agent.id)

    %{agent: agent, space: space}
  end

  defp run(token, script, inputs) do
    token
    |> mcp_call("burrow_run", %{"script" => script, "inputs" => inputs})
    |> result_json()
  end

  @sugar """
  const d = burrow.plugin.tool_alpha.describe();
  const a = burrow.plugin.tool_alpha.save({title: "From a script", points: ["one"]});
  const b = burrow.plugin.tool_alpha.whoami({});
  ({tools: d.tools.map(t => t.name), saved: a.result.saved, key: b.result.owner_key})
  """

  test "one script describes and calls twice; three ledger rows carry the run's parent_run_id",
       %{agent: agent, space: space} do
    {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    assert %{"ok" => true, "result" => result, "run_id" => run_id} =
             run(token, @sugar, %{"space_id" => space.id})

    assert result == %{
             "tools" => ~w(save slow boom refuse big whoami),
             "saved" => "item-1",
             "key" => "item-1"
           }

    assert {:ok, %{body: %{"title" => "From a script"}}} =
             Store.get("tool_alpha", "saved", "item-1")

    rows = inner_rows(run_id)
    assert Enum.map(rows, & &1.tool) == ["plugin_call", "plugin_call", "plugin_call"]
    assert Enum.all?(rows, &(&1.status == "ok"))
  end

  test "the explicit burrow.plugin_call form works the same", %{agent: agent, space: space} do
    {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    script = """
    const r = burrow.plugin_call({space_id: inputs.space_id, plugin: "tool_alpha", tool: "whoami", args: {}});
    r.result.owner_key
    """

    assert %{"ok" => true, "result" => "item-1", "run_id" => run_id} =
             run(token, script, %{"space_id" => space.id})

    assert [%{tool: "plugin_call", status: "ok"}] = inner_rows(run_id)
  end

  test "a run without inputs.space_id is refused naming it; nothing is written",
       %{agent: agent} do
    {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    script = """
    try { burrow.plugin.tool_alpha.save({title: "x", points: []}); "saved" }
    catch (e) { ({kind: e.kind, message: e.message}) }
    """

    assert %{"ok" => true, "result" => result} = run(token, script, %{})
    assert result["kind"] == "invalid_argument"
    assert result["message"] =~ "inputs.space_id"
    assert Store.get("tool_alpha", "saved", "item-1") == {:error, :not_found}
  end

  test "an unseated agent gets no burrow.plugin node, and the explicit form is refused",
       %{space: space} do
    stranger = insert_agent!()
    {_runtime, token} = insert_runtime!(stranger, bundles(["code_mode"]))

    script = """
    const keys = (typeof burrow.plugin === "object") ? Object.keys(burrow.plugin) : [];
    let code;
    try { burrow.plugin_call({space_id: inputs.space_id, plugin: "tool_alpha", tool: "save", args: {title: "x", points: []}}); code = "saved"; }
    catch (e) { code = e.code; }
    ({keys, code})
    """

    assert %{"ok" => true, "result" => %{"keys" => [], "code" => "not_in_plugin_space"}} =
             run(token, script, %{"space_id" => space.id})

    assert Store.get("tool_alpha", "saved", "item-1") == {:error, :not_found}
  end

  test "a seated agent sees its plugin's node", %{agent: agent, space: space} do
    {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    assert %{"ok" => true, "result" => ["tool_alpha"]} =
             run(token, "Object.keys(burrow.plugin)", %{"space_id" => space.id})
  end

  test "invalid args throw a BurrowError whose code is invalid_arguments, details naming the field",
       %{agent: agent, space: space} do
    {_runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    script = """
    try { burrow.plugin.tool_alpha.save({title: "x"}); "saved" }
    catch (e) { ({name: e.name, code: e.code, fields: e.details && e.details.fields}) }
    """

    assert %{"ok" => true, "result" => result} = run(token, script, %{"space_id" => space.id})
    assert result["name"] == "BurrowError"
    assert result["code"] == "invalid_arguments"
    assert Enum.any?(result["fields"], &String.starts_with?(&1, "#/points: "))
    assert Store.get("tool_alpha", "saved", "item-1") == {:error, :not_found}
  end

  test "on a runtime whose harness owns the reply path, plugin calls succeed and send_media is still refused",
       %{agent: agent, space: space} do
    {runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    runtime
    |> Ecto.Changeset.change(managed_by: "install", harness: "openai_compatible")
    |> Repo.update!()

    script = """
    const saved = burrow.plugin.tool_alpha.save({title: "Harness", points: []}).result.saved;
    let media;
    try { burrow.send_media({space_id: inputs.space_id, content: "x", file_base64: "aGk=", filename: "a.txt"}); media = "posted"; }
    catch (e) { media = e.kind; }
    ({saved, media})
    """

    assert %{"ok" => true, "result" => %{"saved" => "item-1", "media" => "forbidden"}} =
             run(token, script, %{"space_id" => space.id})

    assert Repo.aggregate(
             from(m in Chat.Message,
               where: m.space_id == ^space.id and m.author_participant_type == "agent"
             ),
             :count
           ) == 0
  end
end
