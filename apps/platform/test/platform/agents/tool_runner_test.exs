defmodule Platform.Agents.ToolRunnerTest do
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Agents.ToolRunner
  alias Platform.Chat

  defmodule StubProvider do
    def chat(_credentials, messages, opts) do
      if pid = Application.get_env(:platform, :tool_runner_test_pid) do
        send(pid, {:provider_called, messages, opts})
      end

      case last_tool_output(messages) do
        nil ->
          {:ok,
           %{
             content: "",
             model: Keyword.fetch!(opts, :model),
             usage: %{},
             tool_calls: [
               %{
                 "name" => "canvas_create",
                 "call_id" => "call-1",
                 "arguments" =>
                   Jason.encode!(%{
                     "title" => "Fresh Dashboard",
                     "document" => %{
                       "version" => 1,
                       "revision" => 1,
                       "root" => %{
                         "id" => "root",
                         "type" => "stack",
                         "props" => %{"gap" => 12},
                         "children" => [
                           %{
                             "id" => "heading-1",
                             "type" => "heading",
                             "props" => %{"value" => "Fresh Dashboard", "level" => 2},
                             "children" => []
                           }
                         ]
                       },
                       "theme" => %{},
                       "bindings" => %{},
                       "meta" => %{}
                     }
                   })
               }
             ]
           }}

        _output ->
          {:ok,
           %{
             content: "Created the dashboard.",
             model: Keyword.fetch!(opts, :model),
             usage: %{},
             tool_calls: []
           }}
      end
    end

    defp last_tool_output(messages) do
      messages
      |> Enum.reverse()
      |> Enum.find_value(fn
        %{"type" => "function_call_output", "output" => output} -> output
        _ -> nil
      end)
    end
  end

  setup do
    previous_provider = Application.get_env(:platform, :quick_agent_provider_module)
    previous_pid = Application.get_env(:platform, :tool_runner_test_pid)
    previous_auth = Application.get_env(:platform, :codex_auth_file)
    previous_model = Application.get_env(:platform, :chat_agent_model)

    Application.put_env(:platform, :quick_agent_provider_module, StubProvider)
    Application.put_env(:platform, :tool_runner_test_pid, self())
    Application.put_env(:platform, :chat_agent_model, "gpt-5.4")

    on_exit(fn ->
      Application.put_env(:platform, :quick_agent_provider_module, previous_provider)
      Application.put_env(:platform, :tool_runner_test_pid, previous_pid)
      Application.put_env(:platform, :codex_auth_file, previous_auth)
      Application.put_env(:platform, :chat_agent_model, previous_model)
    end)

    :ok
  end

  test "canvas_create persists a canonical document" do
    Application.put_env(:platform, :codex_auth_file, write_auth_file!())

    {:ok, space} =
      Chat.create_space(%{
        name: "Canvas Test",
        slug: "canvas-test-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: Ecto.UUID.generate(),
        display_name: "Zip",
        joined_at: DateTime.utc_now()
      })

    assert {:ok, %{content: "Created the dashboard."}} =
             ToolRunner.run(
               "system prompt",
               [%{"role" => "user", "content" => "Create a dashboard canvas"}],
               tool_context: %{space_id: space.id, participant_id: participant.id}
             )

    assert_receive {:provider_called, _messages, opts}, 500
    assert opts[:model] == "gpt-5.4"

    canvases = Chat.list_canvases(space.id)
    assert length(canvases) == 1

    [canvas] = canvases
    assert canvas.document["version"] == 1
    assert canvas.document["root"]["type"] == "stack"

    [heading] = canvas.document["root"]["children"]
    assert heading["type"] == "heading"
    assert heading["props"]["value"] == "Fresh Dashboard"

    [message] = Chat.list_messages(space.id, limit: 5)
    assert message.content_type == "canvas"
    assert message.canvas_id == canvas.id
  end

  # What a tool is called with is what people and agents wrote: the log names the
  # tool and the arguments, never what is in them. `info`, as in production.
  describe "the log holds no tool arguments" do
    @sentence "Granny's pie recipe is under the blue stone"

    setup do
      Application.put_env(:platform, :codex_auth_file, write_auth_file!())
      Logger.put_module_level(ToolRunner, :info)
      on_exit(fn -> Logger.delete_module_level(ToolRunner) end)
    end

    defmodule OneCallProvider do
      @moduledoc false
      def chat(_credentials, messages, opts) do
        done? = Enum.any?(messages, &match?(%{"type" => "function_call_output"}, &1))
        calls = if done?, do: [], else: [Application.get_env(:platform, :tool_runner_test_call)]

        {:ok, %{content: "", model: opts[:model], usage: %{}, tool_calls: calls}}
      end
    end

    defp log_of(call) do
      Application.put_env(:platform, :quick_agent_provider_module, OneCallProvider)
      Application.put_env(:platform, :tool_runner_test_call, call)
      on_exit(fn -> Application.delete_env(:platform, :tool_runner_test_call) end)

      capture_log([level: :info], fn ->
        assert {:ok, _} = ToolRunner.run("s", [%{"role" => "user", "content" => "x"}], [])
      end)
    end

    test "a known tool: its name and the shape of its arguments" do
      log =
        log_of(%{
          "name" => "canvas_update",
          "call_id" => "call-7",
          "arguments" => Jason.encode!(%{"canvas_id" => @sentence, "text" => @sentence})
        })

      refute log =~ @sentence
      assert log =~ "[ToolRunner] tool=canvas_update args=map(canvas_id=string(43 bytes) "
    end

    test "an unknown tool" do
      log =
        log_of(%{
          "name" => "no_such_tool",
          "call_id" => "call-8",
          "arguments" => Jason.encode!(%{"query" => @sentence})
        })

      refute log =~ @sentence
      assert log =~ "[ToolRunner] unknown tool=no_such_tool args=map(query=string(43 bytes))"
    end

    test "a malformed call" do
      log = log_of(%{"call_id" => "call-9", "arguments" => @sentence})

      refute log =~ @sentence
      assert log =~ "[ToolRunner] malformed tool call: map(arguments=string(43 bytes) "
    end
  end

  defp write_auth_file! do
    dir = Platform.TestTemp.mkdir!("tool-runner-auth")
    on_exit(fn -> File.rm_rf(dir) end)
    path = Path.join(dir, "auth.json")

    File.write!(
      path,
      Jason.encode!(%{
        "auth_mode" => "chatgpt",
        "tokens" => %{
          "access_token" => "test-access-token",
          "refresh_token" => "test-refresh-token"
        }
      })
    )

    path
  end
end
