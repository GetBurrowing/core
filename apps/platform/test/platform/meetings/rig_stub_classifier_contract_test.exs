defmodule Platform.Meetings.RigStubClassifierContractTest do
  @moduledoc """
  The 01a223a2 rig's stub model must answer the classifier's REAL prompt
  (task 01a223a2 v3 stage 5, review round 2, case 2). Its classifier branch
  once keyed on the inline fallback prompt's opening line, which the live
  template does not have, so on the rig every classifier call got the plain
  chat sentence back and failed to parse.

  Two halves:

    * always: the real prompt, rendered by `IntentClassifier.render_prompt/2`
      from the migrated template, carries one of the stub's
      `CLASSIFIER_MARKS`, and every roster line in it matches the stub's
      `ROSTER_LINE` pattern (both read from the stub's own source);
    * when `python3` is on the PATH: the stub is started, the real prompt is
      posted to it through `IntentClassifier.decide/1` (the production
      provider call), and the answer is parsed by the classifier's own
      parser. The test image has no Python, so on CI this half is reported
      and skipped; the rig runs the same check (README, "classifier check").
  """

  use Platform.DataCase, async: false

  alias Platform.Agents.Agent
  alias Platform.Meetings.IntentClassifier

  @stub Path.expand("../../../priv/measurements/01a223a2/stub_model.py", __DIR__)

  defp stub_source, do: File.read!(@stub)

  defp marks do
    [_, body] = Regex.run(~r/CLASSIFIER_MARKS = \(([^)]*)\)/s, stub_source())
    Regex.scan(~r/"([^"]+)"/, body) |> Enum.map(fn [_, m] -> m end)
  end

  defp roster_line do
    [_, pattern] = Regex.run(~r/ROSTER_LINE = re\.compile\(r'([^']+)'/, stub_source())
    Regex.compile!(pattern, "m")
  end

  defp assistant_in_roster! do
    agent =
      Repo.one(
        from(a in Agent, where: a.slug == "meeting-assistant" and is_nil(a.workspace_id))
      ) ||
        %Agent{}
        |> Agent.changeset(%{slug: "meeting-assistant", name: "Burrow", status: "active"})
        |> Repo.insert!()

    {:ok, _} = Platform.Roles.assign_role("meeting_scribe", agent.id)
    agent
  end

  test "the real prompt carries the stub's classifier mark and roster shape" do
    assistant_in_roster!()
    {prompt, roster} = IntentClassifier.render_prompt("Burrow, what should we ship first?", "Ada")

    assert marks() != []
    assert Enum.any?(marks(), &String.contains?(String.downcase(prompt), String.downcase(&1))),
           "none of the stub's CLASSIFIER_MARKS #{inspect(marks())} is in the real prompt"

    assert Enum.any?(roster, &(&1.agent_slug == "meeting-assistant"))
    lines = Regex.scan(~r/^- ".*serves the .*$/m, prompt) |> List.flatten()
    assert lines != []
    for line <- lines, do: assert(Regex.match?(roster_line(), line), line)
  end

  @tag timeout: 60_000
  test "the stub answers the real prompt in a shape the classifier parses" do
    case System.find_executable("python3") do
      nil ->
        IO.puts("python3 not on PATH: the end-to-end half runs on the rig (README)")

      python ->
        port = free_port()

        stub =
          Port.open({:spawn_executable, python}, [
            :binary,
            :exit_status,
            args: [@stub, "--host", "127.0.0.1", "--port", Integer.to_string(port)]
          ])

        on_exit(fn -> if Port.info(stub), do: Port.close(stub) end)
        wait_for(port, 50)

        assistant_in_roster!()

        for {text, intent} <- [
              {"Burrow, what should we ship first?", "open_question"},
              {"Let us move on to the budget.", "off_topic"}
            ] do
          {prompt, roster} = IntentClassifier.render_prompt(text, "Ada")

          assert {:ok, decided} =
                   IntentClassifier.decide(%{
                     provider_module: Platform.Agents.Providers.Ollama,
                     agent: %Agent{base_url: "http://127.0.0.1:#{port}/v1", model: "rig-stub"},
                     prompt: prompt,
                     chunk_text: text,
                     room_id: "rig-contract",
                     roster: roster
                   })

          assert decided.intent == intent
        end
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp wait_for(_port, 0), do: flunk("stub never listened")

  defp wait_for(port, tries) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [], 100) do
      {:ok, s} ->
        :gen_tcp.close(s)

      _ ->
        Process.sleep(100)
        wait_for(port, tries - 1)
    end
  end
end
