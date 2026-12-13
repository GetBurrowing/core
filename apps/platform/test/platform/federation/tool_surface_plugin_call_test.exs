defmodule Platform.Federation.ToolSurfacePluginCallTest do
  @moduledoc """
  `plugin_call` (task 01a249a1 stage 2), called THROUGH
  `Platform.Federation.ToolCall.invoke/4` with real runtime rows, against the
  generic fixtures `tool_alpha` and `tool_beta` loaded by the real loader.

  Mutation probes this file is built to kill:

    (a) moving the `plugin_call` execute clause below the `plugin_*`
        catch-all: "a seated agent without plugins.manage calls a declared
        tool" fails (the call reaches `Platform.Plugins.Tools` and is
        refused forbidden);
    (b) listing declared tool names in `list_tools`: "the default profile
        lists plugin_call once and no declared tool name" fails;
    (c) inferring the space when `space_id` is omitted: "a missing space_id
        is refused naming space_id" fails.

  `async: false`: the active plugin list and the plugins directory are
  node-wide.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Access
  alias Platform.Access.Scope
  alias Platform.Agents.AgentRuntime
  alias Platform.CodeModeFixtures
  alias Platform.Federation.{ToolAuthorization, ToolCall, ToolCallRecord, ToolSurface}
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Spaces, Store}
  alias Platform.Repo

  @declared ~w(save slow boom refuse big whoami)
  @sentinel "sentinel-value-2c9e"

  setup do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "tool_alpha")
    {:ok, _} = Loader.load(root, "tool_alpha")

    agent = CodeModeFixtures.insert_agent!()

    {runtime, _token} =
      CodeModeFixtures.insert_runtime!(agent, AgentRuntime.default_tool_profile())

    {:ok, space} = Spaces.get_or_create("tool_alpha", "item-1")
    {:ok, _} = Spaces.add_agent(space, agent.id)

    %{root: root, agent: agent, runtime: runtime, space: space}
  end

  defp ledger_rows(runtime) do
    Repo.all(
      from(r in ToolCallRecord,
        where: r.runtime_id == ^runtime.runtime_id and r.tool == "plugin_call",
        order_by: [asc: r.inserted_at]
      )
    )
  end

  defp save_args, do: %{"title" => @sentinel, "points" => [@sentinel]}

  test "a seated agent without plugins.manage calls a declared tool; one ledger row, no values",
       ctx do
    refute Access.can?(Scope.for_runtime(ctx.runtime), "plugins.manage")

    assert {:ok, %{plugin: "tool_alpha", tool: "save", result: %{"saved" => "item-1"}}} =
             ToolCall.invoke(
               "plugin_call",
               %{
                 "space_id" => ctx.space.id,
                 "plugin" => "tool_alpha",
                 "tool" => "save",
                 "args" => save_args()
               },
               ctx.runtime
             )

    assert {:ok, %{body: %{"title" => @sentinel}}} = Store.get("tool_alpha", "saved", "item-1")
    assert [row] = ledger_rows(ctx.runtime)
    assert row.status == "ok"
    refute inspect(row) =~ @sentinel
  end

  test "describe without a tool lists the declared shapes for a seated agent", ctx do
    assert {:ok, %{plugin: "tool_alpha", tools: tools}} =
             ToolCall.invoke(
               "plugin_call",
               %{"space_id" => ctx.space.id, "plugin" => "tool_alpha"},
               ctx.runtime
             )

    assert Enum.map(tools, & &1.name) == @declared
  end

  test "invalid args come back invalid_arguments with fields; nothing is written", ctx do
    assert {:error, %{code: "invalid_arguments", fields: fields}} =
             ToolCall.invoke(
               "plugin_call",
               %{
                 "space_id" => ctx.space.id,
                 "plugin" => "tool_alpha",
                 "tool" => "save",
                 "args" => %{"title" => "t"}
               },
               ctx.runtime
             )

    assert Enum.any?(fields, &String.starts_with?(&1, "#/points: "))
    assert Store.get("tool_alpha", "saved", "item-1") == {:error, :not_found}
  end

  test "an unseated agent is refused for call AND describe, and learns no tool name", ctx do
    stranger = CodeModeFixtures.insert_agent!()

    {runtime, _} =
      CodeModeFixtures.insert_runtime!(stranger, AgentRuntime.default_tool_profile())

    base = %{"space_id" => ctx.space.id, "plugin" => "tool_alpha"}

    for args <- [base, Map.merge(base, %{"tool" => "save", "args" => save_args()})] do
      assert {:error, %{code: "not_in_plugin_space"}} =
               envelope = ToolCall.invoke("plugin_call", args, runtime)

      text = inspect(envelope)

      for name <- @declared -- ["save"] do
        refute text =~ name, "refusal leaked #{name}: #{text}"
      end

      refute text =~ "input_schema"
      refute text =~ @sentinel
    end

    assert Store.get("tool_alpha", "saved", "item-1") == {:error, :not_found}
  end

  test "a missing space_id is refused naming space_id; the space is never inferred", ctx do
    assert {:error, error} =
             ToolCall.invoke(
               "plugin_call",
               %{"plugin" => "tool_alpha", "tool" => "save", "args" => save_args()},
               ctx.runtime
             )

    assert inspect(error) =~ "space_id"
    assert Store.get("tool_alpha", "saved", "item-1") == {:error, :not_found}
  end

  test "the default profile lists plugin_call once and no declared tool name", ctx do
    PluginFixtures.copy_fixture!(ctx.root, "tool_beta")
    {:ok, _} = Loader.load(ctx.root, "tool_beta")

    names = AgentRuntime.default_tool_profile() |> ToolSurface.list_tools() |> Enum.map(& &1.name)
    assert Enum.count(names, &(&1 == "plugin_call")) == 1

    for name <- @declared do
      refute name in names, "#{name} is listed"
    end

    all = ToolSurface.tool_definitions() |> Enum.map(& &1.name)
    assert Enum.count(all, &(&1 == "plugin_call")) == 1
    for name <- @declared, do: refute(name in all)
  end

  test "a plugin loaded after the runtime existed is callable at once, no reconnect", ctx do
    names_before = AgentRuntime.default_tool_profile() |> ToolSurface.list_tools()

    PluginFixtures.copy_fixture!(ctx.root, "tool_beta")
    {:ok, _} = Loader.load(ctx.root, "tool_beta")
    {:ok, beta_space} = Spaces.get_or_create("tool_beta", "item-2")
    {:ok, _} = Spaces.add_agent(beta_space, ctx.agent.id)

    assert {:ok, %{result: %{"by" => "beta"}}} =
             ToolCall.invoke(
               "plugin_call",
               %{
                 "space_id" => beta_space.id,
                 "plugin" => "tool_beta",
                 "tool" => "save",
                 "args" => %{"label" => "L"}
               },
               ctx.runtime
             )

    assert AgentRuntime.default_tool_profile() |> ToolSurface.list_tools() == names_before
  end

  test "a member-owned default runtime holds plugin_call; a guest-owned one never does" do
    org = Platform.TenancyFixtures.acme_org_id()
    member = owner!(org, "member")
    guest = owner!(org, "member", true)
    agent = CodeModeFixtures.insert_agent!()

    {member_rt, _} =
      CodeModeFixtures.insert_runtime!(agent, AgentRuntime.default_tool_profile(), member.id)

    {guest_rt, _} =
      CodeModeFixtures.insert_runtime!(
        CodeModeFixtures.insert_agent!(),
        ToolSurface.all_bundles(),
        guest.id
      )

    assert "plugin_call" in ToolAuthorization.tool_names(member_rt)
    refute "plugin_call" in ToolAuthorization.tool_names(guest_rt)
    refute ToolSurface.external_chat_tool?("plugin_call")

    assert {:error, :forbidden} = ToolAuthorization.authorize("plugin_call", guest_rt)
  end

  defp owner!(org_id, role, external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "plugin-call-owner-#{n}@example.com",
        name: "Plugin call owner #{n}",
        oidc_sub: "plugin-call-owner-#{n}"
      })

    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: role})
    |> Repo.insert!()

    if external?,
      do:
        Platform.Tenancy.mark_membership_external(%{user_id: user.id, org_id: org_id, role: role})

    user
  end
end
