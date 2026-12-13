defmodule Platform.Plugins.ToolCallsTest do
  @moduledoc """
  `Platform.Plugins.ToolCalls` (task 01a249a1 stage 1): a runtime plugin's
  declared tools, loaded through the REAL loader from the generic fixtures
  `tool_alpha` and `tool_beta` (both declare `save`).

  Mutation probes this file is built to kill:

    (a) caching declarations at load instead of reading them per call:
        "a reload with a changed schema is enforced on the very next call"
        fails;
    (b) validating after running: "invalid arguments are refused naming the
        field, and the function never runs" fails (the record exists);
    (c) skipping the seat check when the space's owner matches: "an
        unseated agent ..." fails;
    (d) a distinct message for a missing space: "every way of not being in
        the plugin's space gets the identical refusal" fails;
    (e) argument values in audit metadata: "one audit row per call, never
        holding an argument value" fails.

  `async: false`: the active plugin list and the plugins directory are
  node-wide.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Audit.Event
  alias Platform.Chat
  alias Platform.CodeModeFixtures
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Spaces, Store, ToolCalls}
  alias Platform.Repo

  @sentinel "sentinel-value-7f3a"

  setup do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "tool_alpha")
    PluginFixtures.copy_fixture!(root, "tool_beta")
    {:ok, _} = Loader.load(root, "tool_alpha")
    {:ok, _} = Loader.load(root, "tool_beta")

    agent = CodeModeFixtures.insert_agent!()
    {:ok, space} = Spaces.get_or_create("tool_alpha", "item-1")
    {:ok, _} = Spaces.add_agent(space, agent.id)

    %{root: root, agent: agent, space: space}
  end

  defp caller(agent, space_id) do
    %{
      kind: :agent,
      agent_id: agent.id,
      runtime_id: "rt-#{System.unique_integer([:positive])}",
      space_id: space_id,
      call_id: Ecto.UUID.generate()
    }
  end

  defp save_args, do: %{"title" => "A title", "points" => ["one", "two"]}

  defp saved(plugin, key), do: Store.get(plugin, "saved", key)

  defp audit_rows do
    Repo.all(
      from(e in Event,
        where: e.event_type == "platform.plugins.tool_call",
        order_by: [asc: e.inserted_at]
      )
    )
  end

  describe "a seated agent" do
    test "invokes a declared tool; the function gets the space's key", ctx do
      assert {:ok, %{plugin: "tool_alpha", tool: "save", result: %{"saved" => "item-1"}}} =
               ToolCalls.invoke(
                 "tool_alpha",
                 "save",
                 save_args(),
                 caller(ctx.agent, ctx.space.id)
               )

      assert {:ok, %{body: %{"title" => "A title", "by" => "alpha"}}} =
               saved("tool_alpha", "item-1")

      assert {:ok, %{result: who}} =
               ToolCalls.invoke("tool_alpha", "whoami", %{}, caller(ctx.agent, ctx.space.id))

      assert who["owner_key"] == "item-1"
      assert who["space_id"] == ctx.space.id
      assert who["caller_kind"] == "agent"
      assert who["tool"] == "whoami"
    end

    test "describe lists every declared tool with its shape", ctx do
      assert {:ok, %{plugin: "tool_alpha", tools: tools}} =
               ToolCalls.describe("tool_alpha", caller(ctx.agent, ctx.space.id))

      names = Enum.map(tools, & &1.name)
      assert names == ~w(save slow boom refuse big whoami)
      save = Enum.find(tools, &(&1.name == "save"))
      assert save.input_schema["required"] == ["title", "points"]
      assert save.timeout_ms == 10_000
      assert Enum.find(tools, &(&1.name == "slow")).timeout_ms == 100
    end

    test "invalid arguments are refused naming the field, and the function never runs", ctx do
      assert {:error, %{code: "invalid_arguments", fields: fields, recoverable: true}} =
               ToolCalls.invoke(
                 "tool_alpha",
                 "save",
                 %{"title" => 5},
                 caller(ctx.agent, ctx.space.id)
               )

      assert Enum.any?(fields, &String.starts_with?(&1, "#/points: ")), inspect(fields)
      assert Enum.any?(fields, &String.starts_with?(&1, "#/title: ")), inspect(fields)
      assert saved("tool_alpha", "item-1") == {:error, :not_found}
    end

    test "arguments over 256 KB are refused before validation", ctx do
      args = %{"title" => String.duplicate("y", 300_000), "points" => []}

      assert {:error, %{code: "arguments_too_large"}} =
               ToolCalls.invoke("tool_alpha", "save", args, caller(ctx.agent, ctx.space.id))

      assert saved("tool_alpha", "item-1") == {:error, :not_found}
    end

    test "a function past its timeout is stopped promptly", ctx do
      {micros, result} =
        :timer.tc(fn ->
          ToolCalls.invoke("tool_alpha", "slow", %{}, caller(ctx.agent, ctx.space.id))
        end)

      assert {:error, %{code: "plugin_tool_timeout", error: message}} = result
      assert message =~ "100 ms"
      assert micros < 2_000_000
    end

    test "a raise is plugin_tool_failed, an error is plugin_tool_error", ctx do
      c = caller(ctx.agent, ctx.space.id)

      assert {:error, %{code: "plugin_tool_failed", error: failed}} =
               ToolCalls.invoke("tool_alpha", "boom", %{}, c)

      assert failed =~ "exploded on purpose"
      assert byte_size(failed) <= 2048

      assert {:error, %{code: "plugin_tool_error", error: "cannot do that"}} =
               ToolCalls.invoke("tool_alpha", "refuse", %{}, c)
    end

    test "a result over 64 KB is result_too_large", ctx do
      assert {:error, %{code: "result_too_large", error: message}} =
               ToolCalls.invoke("tool_alpha", "big", %{}, caller(ctx.agent, ctx.space.id))

      assert message =~ "ran"
    end

    test "an undeclared tool is unknown_plugin_tool and lists nothing", ctx do
      assert {:error, %{code: "unknown_plugin_tool", error: message}} =
               ToolCalls.invoke("tool_alpha", "nope", %{}, caller(ctx.agent, ctx.space.id))

      assert message =~ "describe"
      refute message =~ "save"
    end
  end

  describe "the plugin's current code" do
    test "a reload with a changed schema is enforced on the very next call", ctx do
      file = Path.join(ctx.root, "tool_alpha/lib/tool_alpha/extension.ex")

      changed =
        file
        |> File.read!()
        |> String.replace(
          ~s("required" => ["title", "points"]),
          ~s("required" => ["title", "points", "extra"])
        )
        |> String.replace(~s(name: "whoami"), ~s(name: "whoami_now"))

      File.write!(file, changed)
      {:ok, _} = Loader.load(ctx.root, "tool_alpha")
      c = caller(ctx.agent, ctx.space.id)

      assert {:error, %{code: "invalid_arguments", fields: fields}} =
               ToolCalls.invoke("tool_alpha", "save", save_args(), c)

      assert Enum.any?(fields, &String.starts_with?(&1, "#/extra: ")), inspect(fields)

      assert {:error, %{code: "unknown_plugin_tool"}} =
               ToolCalls.invoke("tool_alpha", "whoami", %{}, c)

      assert {:ok, _} = ToolCalls.invoke("tool_alpha", "whoami_now", %{}, c)
    end

    test "a reload with an invalid declaration is refused and the running version keeps serving",
         ctx do
      module = Platform.Plugins.Registry.active_module("tool_alpha")
      file = Path.join(ctx.root, "tool_alpha/lib/tool_alpha/extension.ex")
      File.write!(file, String.replace(File.read!(file), "timeout_ms: 100", "timeout_ms: 5"))

      assert {:error, "Invalid tool declaration", detail} = Loader.load(ctx.root, "tool_alpha")
      assert detail =~ ~s(tool "slow": timeout_ms must be 100 to 30000)
      assert Platform.Plugins.Registry.active_module("tool_alpha") == module

      assert {:ok, %{tools: tools}} =
               ToolCalls.describe("tool_alpha", caller(ctx.agent, ctx.space.id))

      assert Enum.find(tools, &(&1.name == "slow")).timeout_ms == 100

      assert {:ok, _} =
               ToolCalls.invoke(
                 "tool_alpha",
                 "save",
                 save_args(),
                 caller(ctx.agent, ctx.space.id)
               )
    end

    test "after an unload the call is plugin_off naming the plugin", ctx do
      :ok = Loader.unload("tool_alpha")
      # The unload archived the space; an archived space still passes the
      # space check, so the refusal is the plugin being off.
      assert %{archived_at: %DateTime{}} = Spaces.get("tool_alpha", "item-1")

      assert {:error, %{code: "plugin_off", error: message}} =
               ToolCalls.invoke(
                 "tool_alpha",
                 "save",
                 save_args(),
                 caller(ctx.agent, ctx.space.id)
               )

      assert message =~ "Plugin tool_alpha is off"
      assert message =~ "Switched off"
    end

    test "two plugins declaring save each reach their own function", ctx do
      {:ok, beta_space} = Spaces.get_or_create("tool_beta", "item-1")
      {:ok, _} = Spaces.add_agent(beta_space, ctx.agent.id)

      assert {:ok, %{result: %{"by" => "beta"}}} =
               ToolCalls.invoke(
                 "tool_beta",
                 "save",
                 %{"label" => "L"},
                 caller(ctx.agent, beta_space.id)
               )

      assert {:ok, %{body: %{"label" => "L", "by" => "beta"}}} = saved("tool_beta", "item-1")
      assert saved("tool_alpha", "item-1") == {:error, :not_found}

      assert {:ok, _} =
               ToolCalls.invoke(
                 "tool_alpha",
                 "save",
                 save_args(),
                 caller(ctx.agent, ctx.space.id)
               )

      assert {:ok, %{body: %{"by" => "alpha"}}} = saved("tool_alpha", "item-1")
      assert {:ok, %{body: %{"by" => "beta"}}} = saved("tool_beta", "item-1")
    end
  end

  describe "the seat rule" do
    test "an unseated agent in the plugin's own space is refused, call and describe", ctx do
      stranger = CodeModeFixtures.insert_agent!()
      c = caller(stranger, ctx.space.id)

      assert {:error, %{code: "not_in_plugin_space"}} =
               ToolCalls.invoke("tool_alpha", "save", save_args(), c)

      assert {:error, %{code: "not_in_plugin_space"} = refused} =
               ToolCalls.describe("tool_alpha", c)

      refute inspect(refused) =~ "whoami"
      assert saved("tool_alpha", "item-1") == {:error, :not_found}
    end

    test "every way of not being in the plugin's space gets the identical refusal", ctx do
      unique = System.unique_integer([:positive])

      {:ok, channel} =
        Chat.create_space(%{name: "room #{unique}", slug: "room-#{unique}", kind: "channel"})

      {:ok, _} = Chat.add_agent_participant(channel.id, ctx.agent.id)
      {:ok, beta_space} = Spaces.get_or_create("tool_beta", "item-9")
      {:ok, _} = Spaces.add_agent(beta_space, ctx.agent.id)
      stranger = CodeModeFixtures.insert_agent!()

      attempts = [
        missing: caller(ctx.agent, Ecto.UUID.generate()),
        malformed: caller(ctx.agent, "not-a-uuid"),
        absent: caller(ctx.agent, nil),
        other_plugins: caller(ctx.agent, beta_space.id),
        channel: caller(ctx.agent, channel.id),
        unseated: caller(stranger, ctx.space.id)
      ]

      refusals =
        for {label, c} <- attempts do
          assert {:error, refusal} = ToolCalls.invoke("tool_alpha", "save", save_args(), c),
                 "#{label} was not refused"

          assert {:error, ^refusal} = ToolCalls.describe("tool_alpha", c)
          {label, refusal}
        end

      [{_, first} | _] = refusals
      assert first.code == "not_in_plugin_space"

      for {label, refusal} <- refusals do
        assert refusal == first, "#{label} differs: #{inspect(refusal)} vs #{inspect(first)}"
      end

      assert saved("tool_alpha", "item-1") == {:error, :not_found}
    end
  end

  describe "a person caller" do
    test "validates and runs without a seat, keyed by the page's owner_key", _ctx do
      user = CodeModeFixtures.insert_user!()
      person = %{kind: :person, user_id: user.id, owner_key: "item-7"}

      assert {:error, %{code: "invalid_arguments"}} =
               ToolCalls.invoke("tool_alpha", "save", %{"title" => ""}, person)

      assert saved("tool_alpha", "item-7") == {:error, :not_found}

      assert {:ok, _} = ToolCalls.invoke("tool_alpha", "save", save_args(), person)
      assert {:ok, %{body: %{"title" => "A title"}}} = saved("tool_alpha", "item-7")

      assert {:ok, %{result: who}} = ToolCalls.invoke("tool_alpha", "whoami", %{}, person)
      assert who["caller_kind"] == "person"
      assert who["owner_key"] == "item-7"
      assert who["space_id"] == nil
      assert {:ok, %{tools: [_ | _]}} = ToolCalls.describe("tool_alpha", person)
    end
  end

  describe "plugins and names" do
    test "runtime plugins off is plugins_off; a bad name is invalid_plugin", ctx do
      c = caller(ctx.agent, ctx.space.id)

      assert {:error, %{code: "invalid_plugin"}} =
               ToolCalls.invoke("Bad-Name", "save", save_args(), c)

      previous = Application.get_env(:platform, :plugins_dir)
      Application.put_env(:platform, :plugins_dir, "off")

      try do
        assert {:error, %{code: "plugins_off", error: message}} =
                 ToolCalls.invoke("tool_alpha", "save", save_args(), c)

        assert message =~ "PLATFORM_PLUGINS_DIR"
      after
        Application.put_env(:platform, :plugins_dir, previous)
      end
    end
  end

  describe "audit and outcome events" do
    test "one audit row per call, never holding an argument value", ctx do
      before = length(audit_rows())
      c = caller(ctx.agent, ctx.space.id)
      args = %{"title" => @sentinel, "points" => [@sentinel]}

      {:ok, _} = ToolCalls.invoke("tool_alpha", "save", args, c)
      {:error, _} = ToolCalls.invoke("tool_alpha", "save", %{"title" => @sentinel}, c)
      {:ok, _} = ToolCalls.describe("tool_alpha", c)
      {:error, _} = ToolCalls.invoke("tool_alpha", "save", args, caller(ctx.agent, nil))

      rows = audit_rows() |> Enum.drop(before)
      assert length(rows) == 4

      assert Enum.map(rows, & &1.metadata["outcome"]) ==
               ["ok", "invalid_arguments", "ok", "not_in_plugin_space"]

      assert Enum.map(rows, & &1.action) == ["save", "save", "describe", "save"]

      [ok | _] = rows
      assert ok.actor_type == "agent"
      assert ok.actor_id == ctx.agent.id
      assert ok.resource_type == "plugin_tool"
      assert ok.resource_id == "tool_alpha"
      assert ok.metadata["space_id"] == ctx.space.id
      assert ok.metadata["owner_key"] == "item-1"
      assert ok.metadata["args_bytes"] == byte_size(Jason.encode!(args))
      assert is_binary(ok.metadata["args_sha256"])
      assert is_integer(ok.metadata["result_bytes"])

      for row <- rows do
        refute inspect(row.metadata) =~ @sentinel
        refute inspect(row) =~ @sentinel
      end
    end

    test "an outcome event follows an ok call and a refused one", ctx do
      :ok = ToolCalls.subscribe("tool_alpha")
      c = caller(ctx.agent, ctx.space.id)
      space_id = ctx.space.id

      {:ok, _} = ToolCalls.invoke("tool_alpha", "save", save_args(), c)

      assert_receive {:plugin_tool_outcome,
                      %{
                        plugin: "tool_alpha",
                        tool: "save",
                        space_id: ^space_id,
                        owner_key: "item-1",
                        outcome: "ok",
                        fields: [],
                        caller_kind: :agent
                      }}

      {:error, _} = ToolCalls.invoke("tool_alpha", "save", %{"title" => @sentinel}, c)

      assert_receive {:plugin_tool_outcome,
                      %{outcome: "invalid_arguments", fields: [_ | _]} = event}

      refute inspect(event) =~ @sentinel

      {:ok, _} = ToolCalls.describe("tool_alpha", c)
      refute_receive {:plugin_tool_outcome, _}, 100
    end
  end
end
