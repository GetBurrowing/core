defmodule Platform.Agents.CarriedInstructionsTest do
  @moduledoc """
  A native agent that gets another harness keeps what its owner wrote into its
  instructions file (task 01a29f4c). Through `NativeAgents.set_harness/2`, on
  stored files, as an operator switches an agent.

  Mutants these name:

    * N1 take today's template off the front instead of block by block, N2 drop
      the list of earlier wordings -> C3;
    * N3 don't recognise our own heading -> C7;
    * N4 carry the character section -> C4;
    * N5 always write the heading -> C5;
    * N6 leave `@` lines as they are -> C6;
    * N7 drop what isn't known -> C1;
    * N8 no limit on what is copied in -> C10;
    * N9 bring the `@` line back beside the copy, or copy twice -> C12;
    * N10 look a file up in every agent's store -> C13;
    * N11 `reinline_character/2` replaces everything below the character -> C4.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Accounts.User

  alias Platform.Agents.{
    AgentRuntime,
    Burrow,
    CarriedInstructions,
    Character,
    MemoryContext,
    NativeAgents
  }

  @heading "## Your owner's instructions"
  @oldest File.read!("test/fixtures/native_instructions/seed-2026-10-14.md")
  @harnesses ["claude_code", "codex", "openai_compatible"]

  # ── The owner's text moves along ────────────────────────────────────

  test "C1 a rule the owner added is in the new file exactly once, under the Codex header" do
    agent = agent!("claude_code", &(&1 <> "\nCustom rule X: ask before you deploy.\n"))
    switch!(agent, "codex")

    text = file(agent, "AGENTS.md")
    assert text =~ "You run Codex CLI on this\nserver"
    refute text =~ "Claude Code"
    assert times(text, "Custom rule X: ask before you deploy.") == 1

    assert text ==
             seed(agent, "codex") <> "\n#{@heading}\n\nCustom rule X: ask before you deploy.\n"
  end

  test "C2 the same from Codex to Claude Code, and to an endpoint" do
    for harness <- ["claude_code", "openai_compatible"] do
      agent = agent!("codex", &(&1 <> "\n## House rules\n\nCustom rule X.\n"))
      switch!(agent, harness)

      assert file(agent, NativeAgents.instructions_key(harness)) ==
               seed(agent, harness) <> "\n#{@heading}\n\n## House rules\n\nCustom rule X.\n"
    end
  end

  test "C3 a file seeded by an older release carries the owner's text and no old template line" do
    owners = owners_page()
    assert byte_size(owners) > 4_500
    agent = agent!("claude_code", fn _seed -> @oldest <> "\n" <> owners end)
    switch!(agent, "codex")

    text = file(agent, "AGENTS.md")
    refute text =~ "Suite"
    assert text == seed(agent, "codex") <> "\n#{@heading}\n\n" <> owners
  end

  test "C3 the owner's lines inside and around an older template are found" do
    old =
      @oldest
      |> String.replace("## Other agents\n", "## Other agents\n\nMira answers for billing.\n")
      |> String.replace("work folder.\n", "work folder.\nAnswer in German.\n")

    agent = agent!("claude_code", fn _seed -> "Read this first.\n\n" <> old end)
    switch!(agent, "codex")

    {before, carried} = CarriedInstructions.split(file(agent, "AGENTS.md"))
    assert String.trim(before) == String.trim(seed(agent, "codex"))

    # The title is not followed by Burrow's line at the top any more: in doubt it stays.
    assert carried ==
             "#{@heading}\n\nRead this first.\n\n# Sam\n\nAnswer in German.\n\n" <>
               "## Other agents\n\nMira answers for billing.\n"
  end

  describe "C4 a character agent" do
    test "gets no doubled text, and extra text of its owner's is kept" do
      agent = character!("claude_code", &(&1 <> "\nCustom rule X.\n\n@SOUL.md\n"))
      switch!(agent, "codex")

      # The character section ends in a blank line already.
      text = file(agent, "AGENTS.md")
      seed = String.trim_trailing(seed(agent, "codex"))
      assert text == seed <> "\n\n#{@heading}\n\nCustom rule X.\n"
      assert times(text, "## Who you are") == 1
      assert times(text, "## Voice") == 1
    end

    test "unedited, gets today's file" do
      agent = character!("claude_code", & &1)
      switch!(agent, "codex")
      assert file(agent, "AGENTS.md") == seed(agent, "codex")
    end

    test "keeps the owner's text when the character is saved again" do
      agent = character!("claude_code", &(&1 <> "\nCustom rule X.\n"))
      switch!(agent, "codex")

      changed = %{"IDENTITY.md" => "# Who\n\nA new face.\n", "SOUL.md" => "# Soul\n\nCalm.\n"}
      :ok = NativeAgents.reinline_character(agent, changed)

      text = file(agent, "AGENTS.md")
      assert times(text, "A new face.") == 1
      assert times(text, "## Who you are") == 1
      assert String.ends_with?(text, "\n\n#{@heading}\n\nCustom rule X.\n")

      # Saved again without a change: the file stays as it is.
      :ok = NativeAgents.reinline_character(agent, changed)
      assert file(agent, "AGENTS.md") == text
    end
  end

  test "C5 an unedited file gives today's file byte for byte, for every pair and Burrow" do
    for name <- ["Sam", "Burrow"], from <- @harnesses, to <- @harnesses, from != to do
      agent = agent!(from, & &1, name)
      switch!(agent, to)
      key = NativeAgents.instructions_key(to)
      assert {from, to, file(agent, key)} == {from, to, seed(agent, to)}
    end
  end

  test "C5 an untouched file of the oldest release gives today's file too" do
    agent = agent!("claude_code", fn _seed -> @oldest end)
    switch!(agent, "codex")
    assert file(agent, "AGENTS.md") == seed(agent, "codex")
  end

  # ── Imports ─────────────────────────────────────────────────────────

  describe "C6 import lines" do
    test "a stored file is copied in, the conventions go, an unknown path is named" do
      agent =
        agent!("claude_code", fn seed ->
          seed <>
            """

            @SOUL.md
            @BURROW_CONVENTIONS.md
            - @docs/style.md
            @docs/missing.md
            @~/private.md
            @../outside.md
            @.claude/settings.json

            Write to @mira, or see mail@example.com.
            @mira
            - @acme/toolkit

            ```
            @SOUL.md
            ```
            """
        end)

      store!(agent, "SOUL.md", "Be kind.\n\n@docs/style.md\n@SOUL.md\n")
      store!(agent, "docs/style.md", "Short words.\n\n@more.md\n")
      store!(agent, "docs/more.md", "No jargon.\n\n@../SOUL.md\n@style.md\n")
      store!(agent, ".claude/settings.json", ~s({"secretish": true}))
      switch!(agent, "codex")

      text = carried(agent, "AGENTS.md")

      assert text |> String.split("\n", trim: true) == [
               @heading,
               "Be kind.",
               "Short words.",
               "No jargon.",
               "Also read the file `docs/missing.md`.",
               "Also read the file `~/private.md`.",
               "Also read the file `../outside.md`.",
               "Also read the file `.claude/settings.json`.",
               "Write to @mira, or see mail@example.com.",
               "@mira",
               "- @acme/toolkit",
               "```",
               "@SOUL.md",
               "```"
             ]
    end

    test "end five files deep" do
      agent = agent!("claude_code", &(&1 <> "\n@f1.md\n"))
      for n <- 1..7, do: store!(agent, "f#{n}.md", "Level #{n}.\n\n@f#{n + 1}.md\n")
      switch!(agent, "codex")

      text = carried(agent, "AGENTS.md")
      for n <- 1..5, do: assert(times(text, "Level #{n}.") == 1)
      refute text =~ "Level 6."
      assert text =~ "Also read the file `f6.md`."
    end

    test "stay for Claude Code, but not the conventions" do
      agent = agent!("codex", &(&1 <> "\n@SOUL.md\n@./BURROW_CONVENTIONS.md\n"))
      store!(agent, "SOUL.md", "Be kind.\n")
      switch!(agent, "claude_code")
      assert carried(agent, "CLAUDE.md") == "#{@heading}\n\n@SOUL.md\n"
    end

    test "of the new harness's own file bring only what the owner wrote there" do
      agent = agent!("claude_code", &(&1 <> "\n@AGENTS.md\n@CLAUDE.md\n"))
      store!(agent, "AGENTS.md", seed(agent, "codex") <> "\nShared rule.\n")
      switch!(agent, "codex")
      assert file(agent, "AGENTS.md") == seed(agent, "codex") <> "\n#{@heading}\n\nShared rule.\n"
    end
  end

  test "C12 there and back with a copied file: its text once, no line beside it, each way" do
    agent = agent!("claude_code", &(&1 <> "\nRule one.\n\n@SOUL.md\n\n@SOUL.md\n"))
    store!(agent, "SOUL.md", "Be kind.\n")

    switch!(agent, "codex")
    assert times(file(agent, "AGENTS.md"), "Be kind.") == 1

    # A copy: the original changes, the agent's text doesn't.
    store!(agent, "SOUL.md", "Be strict.\n")

    for {harness, key} <- [
          {"claude_code", "CLAUDE.md"},
          {"codex", "AGENTS.md"},
          {"claude_code", "CLAUDE.md"}
        ] do
      switch!(agent, harness)
      text = file(agent, key)
      assert {key, times(text, "Be kind.")} == {key, 1}
      assert {key, times(text, "Rule one.")} == {key, 1}
      refute text =~ "Be strict."
      refute text =~ "@SOUL.md"
    end
  end

  test "C13 only this agent's stored files are copied in" do
    neighbour = agent!("claude_code", & &1, "Neighbour")
    store!(neighbour, "notes.md", "The neighbour's secret.\n")
    store!(neighbour, "SOUL.md", "The neighbour's soul.\n")

    # On the disk under that name, and outside the work folder.
    disk = Path.join(System.tmp_dir!(), "carried-#{System.unique_integer([:positive])}.md")
    File.write!(disk, "From the disk.\n")
    on_exit(fn -> File.rm(disk) end)

    agent =
      agent!("claude_code", fn seed ->
        seed <>
          "\n@notes.md\n@SOUL.md\n@mix.exs\n@README.md\n@#{disk}\n@../#{neighbour.id}/notes.md\n"
      end)

    store!(agent, "SOUL.md", "My own soul.\n")
    switch!(agent, "codex")

    text = file(agent, "AGENTS.md")
    refute text =~ "neighbour's"
    refute text =~ "From the disk."
    refute text =~ "defmodule"
    assert times(text, "My own soul.") == 1
    assert text =~ "Also read the file `notes.md`."
    assert text =~ "Also read the file `README.md`."
  end

  # ── There and back ──────────────────────────────────────────────────

  test "C7 there and back three times: every line of the owner's once" do
    owners = """
    Rule one.

    ## House rules

    - Never on Fridays.
    - Ask Mira first.

    ```sh
    ## not a heading
    ```
    """

    edited =
      &(String.replace(&1, "- Keep your work", "- Use the blue printer.\n- Keep your work") <>
          "\n" <> owners)

    agent = agent!("claude_code", edited)

    texts =
      for _ <- 1..3, {harness, key} <- [{"codex", "AGENTS.md"}, {"claude_code", "CLAUDE.md"}] do
        switch!(agent, harness)
        text = file(agent, key)

        for line <- String.split(owners <> "- Use the blue printer.", "\n", trim: true),
            do: assert({harness, line, times(text, line <> "\n")} == {harness, line, 1})

        assert times(text, @heading) == 1
        carried(agent, key)
      end

    assert [_same_every_time] = Enum.uniq(texts)
  end

  test "C7 what the owner adds later, above and below the heading, comes along" do
    agent = agent!("claude_code", &(&1 <> "\nRule one.\n"))
    switch!(agent, "codex")

    text = String.replace(file(agent, "AGENTS.md"), @heading, "Rule zero.\n\n" <> @heading)
    store!(agent, "AGENTS.md", text <> "\nRule two.\n")
    switch!(agent, "claude_code")

    assert carried(agent, "CLAUDE.md") ==
             "#{@heading}\n\nRule zero.\n\nRule one.\n\nRule two.\n"
  end

  test "C8 the owner's text inside a template section keeps its heading" do
    agent =
      agent!("claude_code", fn seed ->
        seed
        |> String.replace("- Keep your work", "- Use the blue printer.\n- Keep your work")
        |> String.replace("agents' files alone.\n", "agents' files alone.\nMira may read ours.\n")
      end)

    switch!(agent, "codex")

    assert carried(agent, "AGENTS.md") == """
           #{@heading}

           ## What you can do here

           - Use the blue printer.

           ## Other agents

           Mira may read ours.
           """
  end

  # ── The store ───────────────────────────────────────────────────────

  test "C9 the old file stays in the store, and the switch is all or nothing" do
    agent = agent!("claude_code", &(&1 <> "\nRule one.\n"))
    before = file(agent, "CLAUDE.md")
    switch!(agent, "codex")
    assert file(agent, "CLAUDE.md") == before

    # The new file can't be written: neither the harness nor a file has changed.
    agent = agent!("claude_code", &(&1 <> "\nRule one.\n"), "Other")
    before = NativeAgents.list_files(agent)

    Repo.query!("""
    ALTER TABLE agent_workspace_files ADD CONSTRAINT no_agents_md
    CHECK (file_key <> 'AGENTS.md') NOT VALID
    """)

    assert_raise Ecto.ConstraintError, fn -> NativeAgents.set_harness(agent, "codex") end
    assert %AgentRuntime{harness: "claude_code"} = NativeAgents.get_managed_runtime(agent)
    assert NativeAgents.list_files(agent) == before
  end

  test "an agent without a stored file gets today's file" do
    agent = agent!("claude_code", & &1)
    Repo.delete_all(from(f in Platform.Agents.WorkspaceFile, where: f.agent_id == ^agent.id))
    switch!(agent, "codex")
    assert file(agent, "AGENTS.md") == seed(agent, "codex")
  end

  describe "C10 a long file" do
    test "copies files in only up to the limit and names the rest" do
      agent = agent!("claude_code", &(&1 <> "\n@one.md\n@two.md\n@three.md\n"))
      store!(agent, "one.md", "One.\n" <> String.duplicate("a line of one\n", 1_000))
      store!(agent, "two.md", "Two.\n" <> String.duplicate("a line of two\n", 2_000))
      store!(agent, "three.md", "Three.\n")
      switch!(agent, "codex")

      text = file(agent, "AGENTS.md")
      assert byte_size(text) <= CarriedInstructions.max_bytes()
      assert text =~ "One."
      refute text =~ "Two."
      assert text =~ "Also read the file `two.md`."
      assert text =~ "Three."
    end

    test "never loses the owner's own text, and says how long it is" do
      owners = String.duplicate("A rule that matters.\n", 2_000) <> "The last rule.\n"
      agent = agent!("claude_code", &(&1 <> "\n" <> owners <> "\n@one.md\n"))
      store!(agent, "one.md", "One.\n")

      log = capture_log(fn -> switch!(agent, "codex") end)

      text = file(agent, "AGENTS.md")
      assert times(text, "A rule that matters.") == 2_000
      assert text =~ "The last rule."
      assert text =~ "Also read the file `one.md`."
      assert log =~ "agent=#{agent.id} instructions file is #{byte_size(text)} bytes"
      refute log =~ "rule"
    end
  end

  # ── The list of wordings ────────────────────────────────────────────

  test "C11 today's templates are known" do
    missing =
      for harness <- @harnesses,
          text <- [
            NativeAgents.identity_template("Sam", harness),
            Burrow.identity_template("Burrow", harness)
          ],
          {hash, block} <- CarriedInstructions.block_hashes(text),
          block not in ["# Sam", "# Burrow"],
          not CarriedInstructions.names_agent?(block),
          not CarriedInstructions.known?(hash),
          uniq: true,
          do: "#{hash}\n    #{block |> String.split("\n") |> hd()}"

    assert missing == [],
           """
           The text of a seeded instructions file has changed. Agents will be seeded with these
           blocks, so a later switch of harness must not take them for their owner's. Add the
           hashes to priv/agent_templates/known_blocks.sha256 and keep the ones that are there:
           files seeded before today still have the old wording.

           #{Enum.join(missing, "\n")}
           """
  end

  # ── Fixtures ────────────────────────────────────────────────────────

  defp owner! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "carried-#{n}@example.com",
      name: "Carried #{n}",
      oidc_sub: "oidc-carried-#{n}"
    })
  end

  defp agent!(harness, edit, name \\ "Sam") do
    # One agent at a time has a slug; these tests make several of one name.
    from(a in Platform.Agents.Agent, where: a.name == ^name)
    |> Repo.all()
    |> Enum.each(&Repo.update!(Ecto.Changeset.change(&1, slug: "was-" <> &1.id)))

    {:ok, agent, _runtime} = NativeAgents.create(owner!().id, %{name: name, harness: harness})
    key = NativeAgents.instructions_key(harness)
    store!(agent, key, edit.(file(agent, key)))
    agent
  end

  defp character!(harness, edit) do
    {:ok, %{agent: agent}} =
      Character.create(%{Character.new("scout") | n: "Wren"}, owner!(), way: :native)

    if harness != "claude_code", do: switch!(agent, harness)
    key = NativeAgents.instructions_key(harness)
    store!(agent, key, edit.(file(agent, key)))
    agent
  end

  defp store!(agent, key, text),
    do: {:ok, _} = MemoryContext.upsert_workspace_file(agent.id, key, text)

  defp switch!(agent, harness),
    do: {:ok, %AgentRuntime{harness: ^harness}} = NativeAgents.set_harness(agent, harness)

  defp file(agent, key), do: MemoryContext.get_workspace_file(agent.id, key).content

  defp carried(agent, key), do: agent |> file(key) |> CarriedInstructions.split() |> elem(1)

  defp times(text, part), do: length(String.split(text, part)) - 1

  # What a new agent of that name is seeded with today.
  defp seed(agent, harness) do
    files = Map.new(NativeAgents.list_files(agent), &{&1.file_key, &1.content})

    cond do
      Character.from_agent(agent) ->
        NativeAgents.identity_template(agent.name, harness) <>
          "\n" <> NativeAgents.character_section(files)

      agent.name == "Burrow" ->
        Burrow.identity_template("Burrow", harness)

      true ->
        NativeAgents.identity_template(agent.name, harness)
    end
  end

  defp owners_page do
    rules =
      for n <- 1..40,
          do: "- Rule #{n}: when the build of part #{n} fails, say so in the thread and wait.\n"

    """
    ## How we work

    You look after the build for the whole team, and you answer for it.

    #{rules}
    ### Tone

    Plain words. One line on what happened, one on what you need.

    | When | Who |
    | --- | --- |
    | mornings | Mira |
    | nights | nobody; it can wait |

    ```sh
    ./build --all   # never with --force
    ```

    #{String.duplicate("The release calendar is in the planning space, and it wins over what anyone says in chat. ", 15)}

    Never deploy on a Friday.
    """
  end
end
