defmodule Platform.CodeMode.ReplyPathTest do
  @moduledoc """
  Task 01a23500 stage 3: a runtime whose harness owns the reply path (a
  managed `openai_compatible` runtime: its bridge posts the turn's one reply
  and filters posting tools by MCP tool name) must not post from inside a
  `burrow_run` script, where the bridge sees only `burrow_run`. Inside a
  script a posting tool is refused with kind `forbidden`; a direct
  `tools/call` and every other runtime are unchanged.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Platform.CodeModeFixtures

  alias Platform.Chat
  alias Platform.Repo

  @post_script """
  try {
    const r = burrow.send_media({space_id: inputs.space_id, content: "hello", file_base64: "aGk=", filename: "hi.txt"});
    ({posted: typeof r.message_id === "string"})
  } catch (e) { ({kind: e.kind, message: e.message}) }
  """

  setup do
    root = Path.join(System.tmp_dir!(), "reply_path_uploads_#{u()}")
    prev = Application.get_env(:platform, :chat_attachments_root)
    Application.put_env(:platform, :chat_attachments_root, root)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:platform, :chat_attachments_root, prev),
        else: Application.delete_env(:platform, :chat_attachments_root)

      File.rm_rf(root)
    end)

    agent = insert_agent!()

    {:ok, space} =
      Chat.create_space(%{name: "Reply path", slug: "reply-path-#{u()}", kind: "channel"})

    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: agent.id,
        display_name: "Agent",
        joined_at: DateTime.utc_now()
      })

    %{agent: agent, space: space}
  end

  # The defaults (messaging, meetings, ...) plus code_mode, as an install-
  # managed runtime on `harness`.
  defp managed_runtime!(agent, harness, metadata \\ %{}) do
    {runtime, token} = insert_runtime!(agent, bundles(["code_mode"]))

    runtime
    |> Ecto.Changeset.change(managed_by: "install", harness: harness, metadata: metadata)
    |> Repo.update!()

    token
  end

  defp openai_compatible!(agent), do: managed_runtime!(agent, "openai_compatible")

  defp claude_channel!(agent),
    do:
      managed_runtime!(agent, "claude_code", %{
        "client_info" => %{"product" => "claude_channel", "version" => "1.0.0"}
      })

  defp run(token, script, inputs) do
    token
    |> mcp_call("burrow_run", %{"script" => script, "inputs" => inputs})
    |> result_json()
  end

  defp message_count(space),
    do: Repo.aggregate(from(m in Chat.Message, where: m.space_id == ^space.id), :count)

  test "a posting tool inside burrow_run is refused on a runtime whose harness owns the reply path",
       %{agent: agent, space: space} do
    token = openai_compatible!(agent)

    assert %{"ok" => true, "result" => result} =
             run(token, @post_script, %{"space_id" => space.id})

    assert result["kind"] == "forbidden"
    assert result["message"] =~ "reply path is owned by the harness"
    assert message_count(space) == 0
  end

  test "burrow.call and meeting_say are refused the same way on that runtime",
       %{agent: agent, space: space} do
    token = openai_compatible!(agent)

    script = """
    const kinds = [];
    try { burrow.call("send_media", {space_id: inputs.space_id, content: "x", file_base64: "aGk=", filename: "a.txt"}); kinds.push("posted"); } catch (e) { kinds.push(e.kind); }
    try { burrow.meeting_say({room_name: "r", meeting_id: "00000000-0000-0000-0000-000000000000", text: "hi"}); kinds.push("spoke"); } catch (e) { kinds.push(e.kind + ":" + e.message); }
    kinds
    """

    assert %{"ok" => true, "result" => [first, second]} =
             run(token, script, %{"space_id" => space.id})

    assert first == "forbidden"
    assert second =~ "forbidden:"
    assert second =~ "reply path is owned by the harness"
    assert message_count(space) == 0
  end

  test "a non-posting tool inside burrow_run still works on that runtime", %{agent: agent} do
    token = openai_compatible!(agent)

    assert %{"ok" => true, "result" => "object"} =
             run(token, "typeof burrow.federation_status({})", %{})
  end

  test "the same script on a claude_channel runtime posts", %{agent: agent, space: space} do
    token = claude_channel!(agent)

    assert %{"ok" => true, "result" => %{"posted" => true}} =
             run(token, @post_script, %{"space_id" => space.id})

    assert message_count(space) == 1
  end

  test "a direct send_media on the openai_compatible runtime posts as today",
       %{agent: agent, space: space} do
    token = openai_compatible!(agent)

    body =
      mcp_call(token, "send_media", %{
        "space_id" => space.id,
        "content" => "hello",
        "file_base64" => "aGk=",
        "filename" => "hi.txt"
      })

    refute Map.has_key?(body, "error")
    assert body["result"]["isError"] == false
    assert %{"message_id" => message_id} = result_json(body)
    assert is_binary(message_id)
    assert message_count(space) == 1
  end

  describe "the predicate and the posting set" do
    alias Platform.Agents.AgentRuntime
    alias Platform.CodeMode.ReplyPath

    # The posting names the openai_compatible bridge filters by MCP tool name.
    @bridge_posting ~w(burrow_reply burrow_reply_with_media burrow_reply_chunk burrow_typing
                       suite_reply suite_reply_with_media suite_reply_chunk suite_typing
                       send_media meeting_say)

    test "every bridge posting name that is a core tool is in the posting set" do
      core = MapSet.new(Platform.Federation.ToolSurface.tool_definitions(), & &1.name)
      core_posting = Enum.filter(@bridge_posting, &MapSet.member?(core, &1))

      assert core_posting == ["send_media", "meeting_say"]
      assert Enum.all?(core_posting, &(&1 in ReplyPath.posting_tools()))
    end

    test "only an install-managed openai_compatible runtime owns its reply path" do
      assert ReplyPath.harness_owns_reply?(%AgentRuntime{
               managed_by: "install",
               harness: "openai_compatible"
             })

      refute ReplyPath.harness_owns_reply?(%AgentRuntime{
               managed_by: nil,
               harness: "openai_compatible"
             })

      refute ReplyPath.harness_owns_reply?(%AgentRuntime{
               managed_by: "install",
               harness: "claude_code"
             })

      refute ReplyPath.harness_owns_reply?(%AgentRuntime{managed_by: "install", harness: "codex"})
      refute ReplyPath.harness_owns_reply?(%AgentRuntime{})
      refute ReplyPath.harness_owns_reply?(nil)
    end

    test "a posting refusal is ledgered as denied under the name the script used",
         %{agent: agent, space: space} do
      token = openai_compatible!(agent)

      assert %{"ok" => true, "run_id" => run_id} =
               run(token, @post_script, %{"space_id" => space.id})

      assert [%{tool: "send_media", status: "denied"}] = inner_rows(run_id)
    end
  end
end
