defmodule Plugins.Digest.Extension do
  @moduledoc false
  # A generic Digest plugin with two scheduled jobs. Each run hands its job
  # name and context to the function a test put in
  # `Application.get_env(:platform, :digest_fixture_hook)`, and returns what
  # that function returns (`:ok` when none is set).
  @behaviour Platform.Extension

  @impl true
  def version, do: "1.0.0"

  @impl true
  def children, do: []

  @impl true
  def jobs do
    [
      %{
        name: "nightly_digest",
        schedule: "0 2 * * *",
        label: "every day at 02:00",
        run: &run(:nightly_digest, &1)
      },
      %{
        name: "fails",
        schedule: "0 2 * * *",
        label: "every day at 02:00",
        timeout_ms: 1_000,
        run: &run(:fails, &1)
      }
    ]
  end

  defp run(job, ctx) do
    case Application.get_env(:platform, :digest_fixture_hook) do
      hook when is_function(hook, 2) -> hook.(job, ctx)
      _ -> :ok
    end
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
