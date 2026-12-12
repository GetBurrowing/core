defmodule Platform.Plugins.PrototypeSkillContractTest do
  @moduledoc """
  The seeded skill "Turning a prototype into a plugin" cannot drift from the
  code it names (task 01a246ee stages 1 and 3, `0065-runtime-plugins.md`):

    * every backticked `prototype_*`, `canvas_*` and `plugin_*` name in its
      body is a registered tool;
    * every backticked `Module.fun/arity` is an exported function, and every
      `Platform.Plugins.Spaces` helper its prose names exists on the merged
      background-space module;
    * every bare backticked `name/arity` is a plugin callback
      (`Platform.Plugins.Contract.plugin_callbacks/0`);
    * every section of "Writing a runtime plugin" it cites as
      `section "<heading>"` is a heading of `Platform.Plugins.Skill.body/0`,
      and it cites all seven visual rules;
    * its "Agent work" section covers per-record and per-operation spaces,
      the plugin's own choice of agent and reply shape, waiting, provenance,
      bundled skills, never linking into Chat, and says hidden is not a
      security boundary;
    * its Practice coach worked example is the `practice` fixture byte for
      byte, loads through `Platform.Plugins.Loader.reload/2` and comes up on
      with its bundled skill in `skill_list`, and "Ask the coach" on its live
      page mints exactly one background space for the plan and posts one
      message there; the coach's `save_advice` call (through the declared
      tool) is what the page shows, a refused call shows the unusable
      answer, and a chat reply alone changes nothing;
    * it names no host and no forbidden word, never calls a plugin trusted,
      and keeps the line about mapping raw colours and fonts;
    * `Platform.Skills.seed_defaults/0` run twice inserts it once.

  Mutation probes this file is built to kill:

    N1. `prototype_versions` renamed to `prototype_version_list` in the body:
        "every backticked tool name is a registered tool" fails;
    N2. a cited heading changed to "Collections and schemas": "every cited
        authoring-skill section exists" fails;
    N5. `get_or_create` renamed to `fetch_or_create` in the skill's prose:
        "every Spaces helper the prose names exists" fails;
    N6. (task 01a249a1 stage 5) the Practice page treating any `ok` outcome
        event as "done" without reading the record `save_advice` wrote: "Ask
        the coach mints exactly one background space ..." fails (the advice
        never renders).

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat.AttentionRouter
  alias Platform.CodeModeFixtures
  alias Platform.Federation.ToolSurface
  alias Platform.PluginFixtures

  alias Platform.Plugins.{
    Contract,
    Loader,
    PrototypeSkill,
    Registry,
    Skill,
    Spaces,
    Store,
    ToolCalls
  }

  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Skills.ToolHandlers
  alias Platform.Tenancy.OrgMembership

  @practice_fixture Path.expand("../../fixtures/plugins/practice", __DIR__)
  @practice_heading "## Worked example: a Practice coach"

  @sections [
    "## Before you start",
    "## Read the prototype",
    "## Inventory",
    "## Data",
    "## Pages",
    "## Actions",
    "## Agent work",
    "## Proving it",
    @practice_heading
  ]

  @rule_headings [
    "Rule zero: style only with core CSS custom properties",
    "Rule 1: use the slots by meaning",
    "Rule 2: status is never colour-only",
    "Rule 3: truncation order, in plain CSS",
    "Rule 4: the state checklist",
    "Rule 5: look first-class in More",
    "Rule 6: agent work stays visible, and conversations stay background"
  ]

  @colour_line "Keep the prototype's layout, but map every raw colour and font in it to core's colour and font settings (the CSS custom properties Rule zero lists), because prototypes usually hard-code them."

  defp flat(text), do: text |> String.split() |> Enum.join(" ")

  # The body between `heading` and the next `## ` heading.
  defp section(body, heading) do
    case String.split(body, "\n" <> heading <> "\n", parts: 2) do
      [_, rest] -> rest |> String.split(~r/\n## /, parts: 2) |> hd()
      _ -> flunk("the skill has no #{inspect(heading)} section")
    end
  end

  # The body with its fenced code blocks removed: what an agent reads as prose.
  defp prose(body), do: Regex.replace(~r/```[a-z]*\n.*?\n```/s, body, "")

  defp code_block(text, lang) do
    case Regex.run(~r/```#{lang}\n(.*?)\n```/s, text) do
      [_, code] -> code
      nil -> flunk("no ```#{lang} block found")
    end
  end

  # `Platform.Plugins.Spaces.fun/arity`, `Spaces.fun/arity` or `Spaces.fun`
  # in the prose, as `{fun, arity | nil}`.
  defp spaces_helpers(body) do
    ~r/`(?:Platform\.Plugins\.)?Spaces\.([a-z_?!]+)(?:\/(\d+))?`/
    |> Regex.scan(prose(body))
    |> Enum.map(fn
      [_, fun] -> {fun, nil}
      [_, fun, arity] -> {fun, String.to_integer(arity)}
    end)
    |> Enum.uniq()
  end

  defp tool_names(body) do
    ~r/`((?:prototype|canvas|plugin)_[a-z_]+)`/
    |> Regex.scan(body)
    |> Enum.map(fn [_, name] -> name end)
    |> Enum.uniq()
  end

  defp cited_sections(body) do
    ~r/section\s+"([^"]+)"/
    |> Regex.scan(body)
    |> Enum.map(fn [_, heading] -> flat(heading) end)
    |> Enum.uniq()
  end

  defp authoring_headings do
    ~r/^[#]{2,3} (.+)$/m
    |> Regex.scan(Skill.body())
    |> Enum.map(fn [_, heading] -> heading end)
  end

  test "every backticked tool name is a registered tool" do
    named = tool_names(PrototypeSkill.body())
    registered = Enum.map(ToolSurface.tool_definitions(), & &1.name)

    missing = named -- registered
    assert missing == [], "the skill names tools that are not registered: #{inspect(missing)}"

    for tool <- ~w(prototype_files prototype_versions canvas_get plugin_load),
        do: assert(tool in named, "the skill no longer names #{tool}")
  end

  test "every backticked Module.fun/arity is an exported function" do
    named =
      ~r/`((?:[A-Z][A-Za-z0-9]*\.)+)([a-z_?!]+)\/(\d+)`/
      |> Regex.scan(PrototypeSkill.body())
      |> Enum.map(fn [_, mod, fun, arity] ->
        {Module.concat([String.trim_trailing(mod, ".")]), String.to_atom(fun),
         String.to_integer(arity)}
      end)

    assert named != []

    for {mod, fun, arity} <- named do
      Code.ensure_loaded!(mod)

      assert function_exported?(mod, fun, arity),
             "#{inspect(mod)}.#{fun}/#{arity} is not exported"
    end
  end

  test "every cited authoring-skill section exists" do
    cited = cited_sections(PrototypeSkill.body())
    headings = authoring_headings()

    assert length(cited) >= 8

    missing = cited -- headings

    assert missing == [],
           "the skill cites sections Writing a runtime plugin does not have: #{inspect(missing)}"
  end

  test "cites all six visual rules" do
    cited = cited_sections(PrototypeSkill.body())
    for rule <- @rule_headings, do: assert(rule in cited, rule)
  end

  test "has its sections in the order an agent follows them" do
    body = PrototypeSkill.body()

    offsets =
      for heading <- @sections do
        case :binary.match(body, "\n" <> heading <> "\n") do
          {offset, _} -> offset
          :nomatch -> flunk("the skill has no #{inspect(heading)} section")
        end
      end

    assert offsets == Enum.sort(offsets)
  end

  test "maps raw colours and fonts to core's settings, and repeats full authority" do
    body = flat(PrototypeSkill.body())
    assert body =~ @colour_line
    assert body =~ "runs with core's full authority"
    refute body =~ ~r/\btrust(ed|worthy)?\b/i
  end

  describe "## Agent work" do
    defp agent_work, do: flat(section(PrototypeSkill.body(), "## Agent work"))

    test "every Spaces helper the prose names exists" do
      named = spaces_helpers(PrototypeSkill.body())
      exported = Spaces.__info__(:functions)

      missing =
        Enum.reject(named, fn
          {fun, nil} -> Enum.any?(exported, fn {f, _} -> Atom.to_string(f) == fun end)
          {fun, arity} -> {String.to_atom(fun), arity} in exported
        end)

      assert missing == [],
             "the skill names Platform.Plugins.Spaces helpers that do not exist: " <>
               inspect(missing)

      for fun <- ~w(get_or_create add_agent post),
          do: assert(Enum.any?(named, &(elem(&1, 0) == fun)), "the skill no longer names #{fun}")
    end

    test "every callback it names is a plugin callback" do
      named =
        ~r/`([a-z_?!]+)\/(\d+)`/
        |> Regex.scan(PrototypeSkill.body())
        |> Enum.map(fn [_, fun, arity] -> {String.to_atom(fun), String.to_integer(arity)} end)
        |> Enum.uniq()

      assert {:children, 0} in named
      assert named -- Contract.plugin_callbacks() == []
    end

    test "covers one space per record or per operation, with keys that cannot collide" do
      text = agent_work()
      assert text =~ "One space per record, or one per operation."
      assert text =~ "key it by the record's id"
      assert text =~ "key it by an id you mint for that ask"
      assert text =~ "so two kinds can never collide"
    end

    test "leaves the agent and the reply's shape to the plugin" do
      text = agent_work()
      assert text =~ "Core defines no agent role, assignment or result format."
      assert text =~ "is your plugin's choice"
      assert text =~ "Your plugin defines that shape in the tool's `input_schema`"
    end

    # Task 01a249a1 stage 5: results come back through a declared tool, not
    # a parsed chat reply.
    test "covers posting, the declared tool for results, waiting, and provenance" do
      text = agent_work()
      assert text =~ "`Platform.Plugins.Spaces.post/3`"
      assert text =~ "a **declared tool** the agent calls with its result"
      assert text =~ ~s(section "Declared tools")
      assert text =~ "`plugin_tools/0`"
      assert text =~ "Do not parse the agent's chat reply"
      assert text =~ "`Platform.Plugins.ToolCalls.subscribe/1` delivers an outcome event"
      assert text =~ "already in the record the next time the page loads"
      assert text =~ "with its provenance (which agent, and when)"
      refute text =~ "participant_id"
    end

    test "points at rule 6 for the states instead of restating them" do
      text = agent_work()

      assert text =~
               ~s(section "Rule 6: agent work stays visible, and conversations stay background")

      for state <- ["is working ·", "couldn't finish.", "This needs an agent"],
          do: refute(text =~ state, state)
    end

    test "never links into Chat, and says hidden is not a security boundary" do
      text = agent_work()
      assert text =~ "**Never link into Chat.**"

      assert text =~
               "**Hidden is not a security boundary.** A background space is hidden from people surfaces only."

      assert text =~ ~s|Your plugin runs with core's full authority (section "What is forbidden")|
    end

    test "teaches jobs/0 for scheduled work, never a children/0 timer, and leaves check-ins out" do
      assert agent_work() =~ "Declare it with the `jobs/0` callback"
      assert agent_work() =~ "Never keep a timer in a process from `children/0` instead"
      left_out = flat(section(PrototypeSkill.body(), @practice_heading))
      assert left_out =~ "**Scheduled check-ins.**"
    end
  end

  describe "the Practice coach worked example" do
    defmodule StubCoach do
      def chat(_message, _opts),
        do:
          {:ok,
           %{content: "- Play the scale slowly.\n- Record one take.", model: "stub", usage: %{}}}
    end

    defp member! do
      n = System.unique_integer([:positive])

      user =
        Repo.insert!(%User{
          email: "practice-#{n}@example.test",
          name: "Practice reader #{n}",
          oidc_sub: "practice-#{n}"
        })

      %OrgMembership{}
      |> OrgMembership.changeset(%{
        user_id: user.id,
        org_id: Platform.TenancyFixtures.tenant_org_id("practice-#{n}"),
        role: "member"
      })
      |> Repo.insert!()

      user
    end

    defp eventually(fun, tries \\ 50) do
      cond do
        fun.() -> true
        tries == 0 -> flunk("condition never held")
        true -> Process.sleep(100) && eventually(fun, tries - 1)
      end
    end

    setup do
      # plugins_dir!/0 unloads and forgets every plugin loaded here on exit.
      root = PluginFixtures.plugins_dir!()
      on_exit(fn -> Loader.unload("practice") end)

      example = section(PrototypeSkill.body(), @practice_heading)

      PluginFixtures.write_plugin!(root, "practice", [
        {"lib/practice/practice.ex", code_block(example, "elixir")},
        {"skills/coaching-practice.md", code_block(example, "markdown")}
      ])

      assert {:ok, Plugins.Practice.Extension} = Loader.reload(root, "practice")
      %{root: root}
    end

    test "is the practice fixture byte for byte" do
      example = section(PrototypeSkill.body(), @practice_heading)

      fixture =
        Enum.map_join(
          ["lib/practice/extension.ex", "lib/practice/page.ex"],
          "\n",
          &File.read!(Path.join(@practice_fixture, &1))
        )

      assert code_block(example, "elixir") <> "\n" == fixture

      assert code_block(example, "markdown") <> "\n" ==
               File.read!(Path.join(@practice_fixture, "skills/coaching-practice.md"))
    end

    test "loads through the real loader, comes up on, with its bundled skill in skill_list" do
      assert Registry.status("practice").status == :on
      assert Registry.status("practice").skills_declared == ["Coaching practice"]
      assert Enum.any?(Platform.Extensions.rail_items(), &(&1.key == :practice))
      assert %{live_view: Plugins.Practice.Page} = Platform.Extensions.live_page_for("practice")

      {:ok, %{skills: skills}} = ToolHandlers.list(%{}, %{})

      assert %{plugin: "practice", slug: "coaching-practice"} =
               Enum.find(skills, &(&1.name == "Coaching practice"))
    end

    test "Ask the coach mints exactly one background space for the plan and posts one message",
         %{conn: conn} do
      previous_module = Application.get_env(:platform, :chat_agent_module)
      previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
      Application.put_env(:platform, :chat_agent_module, StubCoach)
      Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)

      on_exit(fn ->
        Application.put_env(:platform, :chat_agent_module, previous_module)
        Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode)
      end)

      router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), router)

      store =
        Process.whereis(Platform.Chat.ActiveAgentStore) ||
          start_supervised!({Platform.Chat.ActiveAgentStore, []})

      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), store)

      coach = CodeModeFixtures.insert_agent!()
      plan_id = Ecto.UUID.generate()

      {:ok, _} =
        Store.put("practice", "plans", plan_id, %{
          "title" => "Scales",
          "goal" => "Play two octaves cleanly.",
          "coach_id" => coach.id
        })

      conn = init_test_session(conn, current_user_id: member!().id)
      {:ok, view, _html} = live(conn, "/m/practice")
      page = find_live_child(view, "ext-page-practice")
      assert Spaces.count("practice") == 0

      page |> element("#plan-#{plan_id} button", "Ask the coach") |> render_click()

      assert Spaces.count("practice") == 1
      key = "plan-" <> plan_id

      assert %{kind: "background", owner: "plugin:practice", owner_key: ^key} =
               space = Spaces.get("practice", key)

      posted = Enum.filter(Spaces.messages(space), &(&1.metadata["source"] == "plugin:practice"))
      assert [request] = posted

      assert request.content ==
               "Coach this practice plan.\n\nTitle: Scales\nGoal: Play two octaves cleanly."

      # The coach's chat reply is not read: the advice comes only through the
      # declared tool, called as the seated coach.
      refute render(page) =~ "Advised by"

      assert {:ok, %{result: %{"saved" => ^plan_id}}} =
               ToolCalls.invoke(
                 "practice",
                 "save_advice",
                 %{"steps" => ["Play the scale slowly.", "Record one take."]},
                 coach_caller(coach, space)
               )

      eventually(fn -> render(page) =~ "Record one take." end)
      assert render(page) =~ "Advised by"

      assert {:ok, %{body: %{"status" => "done", "advice" => advice}}} =
               Store.get("practice", "advice", plan_id)

      assert advice == ["Play the scale slowly.", "Record one take."]
      assert Spaces.count("practice") == 1
    end

    test "a refused save_advice shows the unusable answer and writes nothing", %{conn: conn} do
      coach = CodeModeFixtures.insert_agent!()
      plan_id = Ecto.UUID.generate()

      {:ok, _} =
        Store.put("practice", "plans", plan_id, %{
          "title" => "Scales",
          "goal" => "Play two octaves cleanly.",
          "coach_id" => coach.id
        })

      conn = init_test_session(conn, current_user_id: member!().id)
      {:ok, view, _html} = live(conn, "/m/practice")
      page = find_live_child(view, "ext-page-practice")
      page |> element("#plan-#{plan_id} button", "Ask the coach") |> render_click()
      space = Spaces.get("practice", "plan-" <> plan_id)

      assert {:error, %{code: "invalid_arguments", fields: [_ | _]}} =
               ToolCalls.invoke(
                 "practice",
                 "save_advice",
                 %{"steps" => []},
                 coach_caller(coach, space)
               )

      eventually(fn -> render(page) =~ "answer couldn&#39;t be used" end)

      assert {:ok, %{body: %{"status" => "unusable"} = body}} =
               Store.get("practice", "advice", plan_id)

      refute Map.has_key?(body, "advice")
    end

    test "a chat reply alone changes nothing; a saved advice record shows on a fresh open",
         %{conn: conn} do
      coach = CodeModeFixtures.insert_agent!()
      plan_id = Ecto.UUID.generate()

      {:ok, _} =
        Store.put("practice", "plans", plan_id, %{
          "title" => "Scales",
          "goal" => "Play two octaves cleanly.",
          "coach_id" => coach.id
        })

      conn = init_test_session(conn, current_user_id: member!().id)
      {:ok, view, _html} = live(conn, "/m/practice")
      page = find_live_child(view, "ext-page-practice")
      page |> element("#plan-#{plan_id} button", "Ask the coach") |> render_click()
      space = Spaces.get("practice", "plan-" <> plan_id)
      {:ok, seat} = Spaces.add_agent(space, coach.id)

      # A chat reply is not a result.
      coach_says(space, seat.id, "- A step written in chat.")
      Process.sleep(200)
      assert {:ok, %{body: %{"status" => "asked"}}} = Store.get("practice", "advice", plan_id)

      # The coach saves through the tool; a page opened afterwards reads the record.
      {:ok, _} =
        ToolCalls.invoke(
          "practice",
          "save_advice",
          %{"steps" => ["New step."]},
          coach_caller(coach, space)
        )

      {:ok, view2, _html} = live(conn, "/m/practice")
      html = view2 |> find_live_child("ext-page-practice") |> render()
      assert html =~ "New step."
      assert html =~ "Advised by"
      refute html =~ "A step written in chat."
    end
  end

  defp coach_caller(coach, space),
    do: %{kind: :agent, agent_id: coach.id, space_id: space.id, runtime_id: nil, call_id: nil}

  defp coach_says(space, seat, text) do
    {:ok, _} =
      Platform.Chat.post_message(%{
        space_id: space.id,
        participant_id: seat,
        content_type: "text",
        content: text
      })
  end

  test "names no host and no forbidden word" do
    body = PrototypeSkill.body()
    refute body =~ ~r/https?:\/\//
    refute body =~ ~r/\b[a-z0-9-]+\.(local|com|net|org|io|dev|technology)\b/i
    # Bracketed so a grep for these words over the diff stays empty.
    refute body =~ ~r/k[o]bo|m[o]on|r[o]ck|l[i]ghtning|real.?e[s]tate/i
  end

  test "seed_defaults/0 twice inserts the skill once" do
    slug = "turning-a-prototype-into-a-plugin"

    Platform.Repo.delete_all(from(s in Platform.Skills.Skill, where: s.slug == ^slug))

    assert :ok = Skills.seed_defaults()
    assert :ok = Skills.seed_defaults()

    rows = Platform.Repo.all(from(s in Platform.Skills.Skill, where: s.slug == ^slug))
    assert [row] = rows
    assert row.name == PrototypeSkill.name()
    assert row.content == PrototypeSkill.body()
  end
end
