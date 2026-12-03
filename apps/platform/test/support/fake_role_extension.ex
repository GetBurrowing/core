defmodule Platform.FakeRoleExtension do
  @moduledoc """
  A test-only `Platform.Extension` that contributes an agent role (task
  01a22de1 stage 4): role `test_curator`, the cron responsibility
  `test_curator.tick` (declared by `Handler`, dispatched through `Provider`)
  and the prompt template `test_curator.tick.v1`.

  `register/0` puts it in `:platform, :extensions` until the calling test
  exits; `async: false` only. `Provider.gather_context/2` sends
  `{:test_curator_fired, key, trigger_meta}` to the pid in
  `:fake_role_extension_test_pid` and answers `{:handled, _}`, so a fire is
  observable without dispatching to any agent.
  """

  @behaviour Platform.Extension

  import ExUnit.Callbacks, only: [on_exit: 1]

  @role_key "test_curator"
  @key "test_curator.tick"
  @feature "test_curator"
  @slug "test_curator.tick.v1"

  def role_key, do: @role_key
  def key, do: @key
  def feature, do: @feature
  def slug, do: @slug

  @doc """
  Sets `:platform, :extensions` to `extensions` until the calling test exits,
  then restores the previous value. Also returns a function that removes
  the extensions mid-test (the "absent" half), with the same restore.
  """
  def register(extensions \\ [__MODULE__]) do
    previous = Application.fetch_env(:platform, :extensions)
    Application.put_env(:platform, :extensions, extensions)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, :extensions, value)
        :error -> Application.delete_env(:platform, :extensions)
      end

      Application.delete_env(:platform, :fake_role_extension_test_pid)
    end)

    :ok
  end

  @impl true
  def roles do
    [
      %{
        key: @role_key,
        name: "Test Curator",
        description: "A role contributed by a test-only extension.",
        icon: "hero-sparkles",
        responsibilities: [@key]
      }
    ]
  end

  @impl true
  def responsibility_providers do
    [%{feature: @feature, provider: __MODULE__.Provider, handlers: [__MODULE__.Handler]}]
  end

  @impl true
  def prompt_templates do
    [
      %{
        slug: @slug,
        name: "Test Curator Tick",
        description: "Test-only template contributed by Platform.FakeRoleExtension.",
        variables: [],
        content: "Curate."
      }
    ]
  end

  @impl true
  def canvas_kinds, do: []
  @impl true
  def mcp_tool_bundles, do: []
  @impl true
  def runtime_channel_events, do: []
  @impl true
  def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
  @impl true
  def runtime_disconnected(_runtime_id), do: :ok
  @impl true
  def live_hooks, do: []
  @impl true
  def experiment_surfaces, do: []
  @impl true
  def experiment_metrics, do: %{}
  @impl true
  def migrations_path, do: nil

  defmodule Handler do
    @moduledoc "Declares `test_curator.tick` (test only)."
    @behaviour Platform.Responsibilities.Provider

    @impl true
    def register do
      [
        %{
          key: Platform.FakeRoleExtension.key(),
          feature: Platform.FakeRoleExtension.feature(),
          trigger_kind: "cron",
          trigger_config: %{"expression" => "0 * * * *"},
          scope: "global",
          context_provided: [],
          output_contract: %{"summary" => "string"},
          default_prompt_template: Platform.FakeRoleExtension.slug(),
          cost_profile: "low_freq_capable",
          metadata: %{"owner" => "test", "role" => Platform.FakeRoleExtension.role_key()}
        }
      ]
    end

    @impl true
    def gather_context(responsibility, trigger_meta),
      do: Platform.FakeRoleExtension.Provider.gather_context(responsibility, trigger_meta)

    @impl true
    def handle_output(_responsibility, _output), do: :ok
  end

  defmodule Provider do
    @moduledoc "The `test_curator` feature's dispatch shim (test only)."

    def gather_context(responsibility, trigger_meta) do
      if pid = Application.get_env(:platform, :fake_role_extension_test_pid),
        do: send(pid, {:test_curator_fired, responsibility.key, trigger_meta})

      {:handled, %{status: :recorded}}
    end
  end

  defmodule Twin do
    @moduledoc "Claims the same role, feature and slug as its parent (test only)."
    @behaviour Platform.Extension

    @impl true
    defdelegate roles(), to: Platform.FakeRoleExtension
    @impl true
    defdelegate responsibility_providers(), to: Platform.FakeRoleExtension
    @impl true
    defdelegate prompt_templates(), to: Platform.FakeRoleExtension
    @impl true
    def canvas_kinds, do: []
    @impl true
    def mcp_tool_bundles, do: []
    @impl true
    def runtime_channel_events, do: []
    @impl true
    def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
    @impl true
    def runtime_disconnected(_runtime_id), do: :ok
    @impl true
    def live_hooks, do: []
    @impl true
    def experiment_surfaces, do: []
    @impl true
    def experiment_metrics, do: %{}
    @impl true
    def migrations_path, do: nil
  end

  defmodule Colliding do
    @moduledoc "Contributes a role whose key is core's `designer` (test only)."
    @behaviour Platform.Extension

    @impl true
    def roles do
      [
        %{
          key: "designer",
          name: "Impostor",
          description: "Collides with a core role key.",
          icon: "hero-sparkles",
          responsibilities: []
        }
      ]
    end

    @impl true
    def canvas_kinds, do: []
    @impl true
    def mcp_tool_bundles, do: []
    @impl true
    def runtime_channel_events, do: []
    @impl true
    def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
    @impl true
    def runtime_disconnected(_runtime_id), do: :ok
    @impl true
    def live_hooks, do: []
    @impl true
    def experiment_surfaces, do: []
    @impl true
    def experiment_metrics, do: %{}
    @impl true
    def migrations_path, do: nil
  end
end
