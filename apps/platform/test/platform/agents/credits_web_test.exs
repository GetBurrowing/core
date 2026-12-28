defmodule Platform.Agents.CreditsWebTest do
  @moduledoc """
  An agent on Burrow credits is told that it can't search the web, and Claude
  Code's WebSearch is denied (task 01a2ac82). The files are read where the agent
  host gets them, `NativeAgents.start_files/1` and once the real push, and the
  text also where Burrow's tool server answers a connection.

  Mutants these name:

    * drop the `metered?/1` line of `for_start/4` (m1) -> "an own login" and
      "leaving credits" go red;
    * leave out the settings clause (m2) or the instructions clause (m3) ->
      "Claude Code", "Codex" (m3) and "leaving credits" go red;
    * replace the owner's `deny` instead of adding to it (m4) -> "the owner's
      settings" goes red;
    * give the Burrow agent's branch no section (m5) -> "the Burrow agent"
      goes red;
    * append the section without looking for it (m6) -> "a stored copy" goes
      red;
    * leave the connection's text out (m7) -> "tells an agent on credits" goes
      red;
    * send it to every agent (m8) -> the same test goes red;
    * store the rule with the disk copy (m9) -> "the rule is not stored" and
      "the screen" go red;
    * ignore the stored copy (m10) -> "a rule the owner had stored" goes red;
    * ignore the disk copy (m11) -> "a rule the owner adds while saving" goes
      red;
    * leave what was sent in the editor (m12) -> "the screen" goes red.
  """
  use Platform.DataCase, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn, only: [put_req_header: 3]

  import Platform.AgentUsageFixtures,
    only: [link_codex!: 0, metered_agent!: 2, metered_codex_agent!: 2, user!: 1]

  alias Platform.AgentHost
  alias Platform.AgentHost.FakeHost
  alias Platform.Agents.{AgentRuntime, ConfigFiles, CreditsWeb, MemoryContext, NativeAgents}
  alias Platform.Agents.ConfigFiles.Backend.WorkspaceStore
  alias Platform.FakeAgentHost

  @endpoint PlatformWeb.Endpoint
  @settings ".claude/settings.json"
  @no_search "While you run on Burrow credits, you can't search the web."

  setup do
    link_codex!()
    %{owner: user!("owner")}
  end

  defp started(agent), do: agent |> NativeAgents.start_files() |> by_key()
  defp by_key(files), do: Map.new(files, &{&1["key"], &1["content"]})
  defp stored(agent, key), do: MemoryContext.get_workspace_file(agent.id, key)

  defp save!(agent, key, content),
    do: {:ok, _} = MemoryContext.upsert_workspace_file(agent.id, key, content)

  defp count(text, part), do: length(String.split(text, part)) - 1

  defp leave_credits!(agent) do
    agent = Repo.reload!(agent)

    agent
    |> Ecto.Changeset.change(metadata: Map.delete(agent.metadata, "usage"))
    |> Repo.update!()
  end

  describe "an agent on credits" do
    test "Claude Code: the instructions say it once, WebSearch is denied, nothing is stored",
         %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      files = started(agent)

      assert count(files["CLAUDE.md"], @no_search) == 1
      assert files["CLAUDE.md"] =~ "You can open a public web page"
      assert Jason.decode!(files[@settings]) == %{"permissions" => %{"deny" => ["WebSearch"]}}

      refute stored(agent, "CLAUDE.md").content =~ @no_search
      assert stored(agent, @settings).content == "{}"
    end

    test "Codex: the instructions say it once, its settings file is not touched",
         %{owner: owner} do
      {agent, _} = metered_codex_agent!(owner, "Gpt")
      files = started(agent)

      assert count(files["AGENTS.md"], @no_search) == 1
      assert files[".codex/config.toml"] == stored(agent, ".codex/config.toml").content
    end

    test "the Burrow agent: before the owner / admins section", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Burrow")
      assert Platform.Agents.Burrow.burrow?(agent)

      [before_admins, _] =
        String.split(started(agent)["CLAUDE.md"], "## Owner and admins", parts: 2)

      assert count(before_admins, @no_search) == 1
    end

    test "a stored copy of the section is not repeated", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      save!(agent, "CLAUDE.md", "# Ada\n\n" <> CreditsWeb.section())
      assert count(started(agent)["CLAUDE.md"], @no_search) == 1
    end

    test "the owner's settings are kept, in their order", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")

      save!(
        agent,
        @settings,
        ~s({"zeta": 1, "permissions": {"defaultMode": "auto", "deny": ["Edit"], "allow": ["Read"]}, "alpha": {"b": 1, "a": 2}})
      )

      content = started(agent)[@settings]

      assert Jason.decode!(content) == %{
               "zeta" => 1,
               "permissions" => %{
                 "defaultMode" => "auto",
                 "deny" => ["Edit", "WebSearch"],
                 "allow" => ["Read"]
               },
               "alpha" => %{"b" => 1, "a" => 2}
             }

      places =
        for key <- ~w(zeta permissions defaultMode deny allow alpha),
            do: content |> :binary.match(~s("#{key}")) |> elem(0)

      assert places == Enum.sort(places)
    end

    test "settings that deny it already, or have another shape, arrive as they are",
         %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")

      for content <- [
            ~s({"permissions":{"deny":["WebSearch"]}}),
            ~s({"permissions":{"deny":"Edit"}}),
            ~s({"permissions":[]}),
            ~s([1]),
            "not json"
          ] do
        save!(agent, @settings, content)
        assert started(agent)[@settings] == content
      end
    end

    test "every other file arrives as it is", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      save!(agent, "notes/settings.json", "{}")
      save!(agent, "AGENTS.md", "# For another harness\n")

      files = started(agent)
      assert files["notes/settings.json"] == "{}"
      assert files["AGENTS.md"] == "# For another harness\n"
    end
  end

  # The agent changed its settings file, so the disk holds its change and core's
  # rule. The owner compares and saves that copy, then moves to an own login.
  describe "saving the copy from the disk" do
    setup do
      %{owner: Platform.TenancyFixtures.root_admin!()}
    end

    test "the rule is not stored, stays while on credits, and search is back on an own login",
         %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      disk = with_hook(started(agent)[@settings])
      assert disk =~ "WebSearch"
      changed_on_disk!(agent, disk)

      assert {:ok, %{content: shown, sha256: sha}} =
               ConfigFiles.read_disk(owner, agent, @settings)

      assert {:ok, _} = ConfigFiles.write(owner, agent, @settings, shown, sha)

      assert Jason.decode!(stored(agent, @settings).content) == %{"disableWorkflows" => true}
      assert NativeAgents.force_keys(agent) == [@settings]

      assert Jason.decode!(started(agent)[@settings]) == %{
               "disableWorkflows" => true,
               "permissions" => %{"deny" => ["WebSearch"]}
             }

      agent = leave_credits!(agent)
      assert Jason.decode!(started(agent)[@settings]) == %{"disableWorkflows" => true}
    end

    test "only core's rule goes: the owner's other rules stay", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      save!(agent, @settings, ~s({"permissions": {"deny": ["Edit"], "allow": ["Read"]}}))
      saved = save_from_disk!(owner, agent, with_hook(started(agent)[@settings]))

      assert saved["permissions"] == %{"deny" => ["Edit"], "allow" => ["Read"]}
    end

    test "a rule the owner had stored stays, on an own login too", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      save!(agent, @settings, ~s({"permissions": {"deny": ["WebSearch"]}}))
      saved = save_from_disk!(owner, agent, with_hook(started(agent)[@settings]))
      assert saved["permissions"] == %{"deny" => ["WebSearch"]}

      agent = leave_credits!(agent)
      assert started(agent)[@settings] =~ "WebSearch"
    end

    test "a rule the owner adds while saving stays", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      disk = ~s({"disableWorkflows": true})
      content = ~s({"disableWorkflows": true, "permissions": {"deny": ["WebSearch"]}})
      saved = save_from_disk!(owner, agent, disk, content)
      assert saved["permissions"] == %{"deny" => ["WebSearch"]}
    end

    # The next save starts from what the editor holds, so the rule can't be left in it.
    test "the screen shows what was stored", %{owner: owner} do
      {agent, _} = metered_agent!(owner, "Ada")
      disk = with_hook(started(agent)[@settings])
      changed_on_disk!(agent, disk)

      {:ok, view, _} =
        build_conn()
        |> init_test_session(current_user_id: owner.id)
        |> live("/control/#{agent.slug}/config")

      view |> element("#section-settings") |> render_click()
      view |> element("#config-toggle-raw") |> render_click()

      submit = fn content ->
        view |> form("#config-file-form", file: %{content: content}) |> render_submit()
      end

      submit.(~s({"model": "mine"}))
      view |> element("#config-compare") |> render_click()
      view |> element("#config-take-theirs") |> render_click()
      html = submit.(String.replace(disk, "{", ~s({"model": "mine",), global: false))

      [editor] =
        html |> LazyHTML.from_fragment() |> LazyHTML.query("#config-file-form") |> Enum.to_list()

      assert LazyHTML.text(editor) =~ "disableWorkflows"
      refute LazyHTML.text(editor) =~ "WebSearch"

      assert Jason.decode!(stored(agent, @settings).content) == %{
               "model" => "mine",
               "disableWorkflows" => true
             }
    end
  end

  # The agent may have changed its own instructions file, which the host then
  # leaves alone. This text arrives all the same.
  describe "the connection to Burrow's tools" do
    test "tells an agent on credits, and nobody else", %{owner: owner} do
      {claude, claude_runtime} = metered_agent!(owner, "Ada")
      {_codex, codex_runtime} = metered_codex_agent!(owner, "Gpt")

      {:ok, _, own_runtime} =
        NativeAgents.create(owner.id, %{name: "Own", harness: "claude_code"})

      assert initialize(claude_runtime)["instructions"] == CreditsWeb.section()
      assert initialize(codex_runtime)["instructions"] == CreditsWeb.section()

      own = initialize(own_runtime)
      refute Map.has_key?(own, "instructions")
      assert own["serverInfo"]["name"] == "burrow"

      # The next connection after leaving credits.
      leave_credits!(claude)
      refute Map.has_key?(initialize(claude_runtime), "instructions")
    end

    test "an unknown or missing agent gets no text" do
      assert CreditsWeb.server_instructions(nil) == nil
      assert CreditsWeb.server_instructions(Ecto.UUID.generate()) == nil
    end
  end

  describe "an own login" do
    test "neither the section nor the rule, for both harnesses", %{owner: owner} do
      for {harness, key, settings} <- [
            {"claude_code", "CLAUDE.md", @settings},
            {"codex", "AGENTS.md", ".codex/config.toml"}
          ] do
        {:ok, agent, _} =
          NativeAgents.create(owner.id, %{name: "Own #{harness}", harness: harness})

        files = started(agent)
        assert files[key] == stored(agent, key).content
        assert files[settings] == stored(agent, settings).content
        refute files[key] =~ @no_search
      end
    end

    test "leaving credits takes both away at the next start, as the host gets it",
         %{owner: owner} do
      n = System.unique_integer([:positive])
      pid = start_supervised!({FakeHost, name: :"fake_host_web_#{n}", report_after_ms: 10})
      assert_eventually(fn -> AgentHost.Reconciler.host_pid() == pid end)
      :erlang.trace(pid, true, [:receive, {:tracer, self()}])
      on_exit(fn -> if Process.alive?(pid), do: :erlang.trace(pid, false, [:receive]) end)

      {agent, _} = metered_agent!(owner, "Meter#{n}")
      :ok = AgentHost.start_agent(agent)
      files = pushed_files(pid, agent.id)
      assert files["CLAUDE.md"] =~ @no_search
      assert files[@settings] =~ "WebSearch"
      assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)

      agent = leave_credits!(agent)
      :ok = AgentHost.restart_agent(agent)
      files = pushed_files(pid, agent.id)
      refute files["CLAUDE.md"] =~ @no_search
      assert files[@settings] == "{}"
    end
  end

  # The agent's own change to its settings file.
  defp with_hook(content),
    do: content |> Jason.decode!() |> Map.put("disableWorkflows", true) |> Jason.encode!()

  # A host whose copy of the settings file is `disk`, reported as changed.
  defp changed_on_disk!(agent, disk) do
    root = Path.join(System.tmp_dir!(), "credits-web-#{System.unique_integer([:positive])}")
    path = Path.join([root, agent.id, @settings])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, disk)
    on_exit(fn -> File.rm_rf(root) end)

    host = start_supervised!({FakeAgentHost, root: root})

    :ok =
      FakeAgentHost.report(host, agent.id, "running", %{
        "files_applied" => %{@settings => stored(agent, @settings).version},
        "files_drifted" => [@settings]
      })
  end

  # The owner saves `content` on top of the `disk` copy they were shown.
  defp save_from_disk!(owner, agent, disk, content \\ nil) do
    changed_on_disk!(agent, disk)
    sha = WorkspaceStore.sha256(disk)
    {:ok, _} = ConfigFiles.write(owner, agent, @settings, content || disk, sha)
    Jason.decode!(stored(agent, @settings).content)
  end

  # MCP `initialize` through the endpoint, as this runtime.
  defp initialize(runtime) do
    token = AgentRuntime.generate_token()

    runtime
    |> Repo.reload!()
    |> Ecto.Changeset.change(auth_token_hash: AgentRuntime.hash_token(token), status: "active")
    |> Repo.update!()

    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}})
    |> json_response(200)
    |> Map.fetch!("result")
  end

  # The files of the next agent.start / agent.restart this agent's host got.
  # The payload also holds a key, so it is never printed.
  defp pushed_files(pid, agent_id) do
    receive do
      {:trace, ^pid, :receive, {:agent_host_push, event, %{"agent_id" => ^agent_id} = payload}}
      when event in ["agent.start", "agent.restart"] ->
        by_key(payload["files"])
    after
      3_000 -> flunk("no agent.start or agent.restart reached the fake host")
    end
  end
end
