defmodule Platform.Regression.FunctionExportedLoadsFirstTest do
  @moduledoc """
  `function_exported?/3` says no for a module that isn't loaded, and a release loads a
  module when it is first used (`Platform.CodeLoading`). So a question asked before that
  gets the wrong answer, and an optional function is skipped without a word (task
  01a2ad41).

  Every use in the apps' `lib/` has `ensure_loaded` in the same statement, at most eight
  lines above, or is one of those counted in `@known`, each with its reason.
  """

  use ExUnit.Case, async: true

  @mix "a command for development; Mix is in no release, loaded or not"
  @plugin "a plugin's module: it was just compiled into this VM"
  @surface "`Surfaces.get/1` or `list/0` with `key/0` called the module just before"

  @known %{
    "platform/lib/mix/tasks/burrow.deploy.scope_gate.ex" => {1, @mix},
    "platform/lib/mix/tasks/platform.voice_latency_report.ex" => {1, @mix},
    "platform/lib/mix/tasks/platform/backfill_stack_deploy_cascade.ex" => {1, @mix},
    "platform/lib/mix/tasks/platform/cleanup_ghost_tasks.ex" => {1, @mix},
    "platform/lib/mix/tasks/platform/runtime_wake_report.ex" => {1, @mix},
    "platform/lib/mix/tasks/platform/stacks_reprocess_rollup_pr.ex" => {1, @mix},
    "platform/lib/mix/tasks/platform/tasks/embed.ex" => {1, @mix},
    "platform/lib/platform/plugins/api.ex" => {1, @plugin},
    "platform/lib/platform/plugins/jobs.ex" => {1, @plugin},
    "platform/lib/platform/plugins/loader.ex" => {2, @plugin},
    "platform/lib/platform/plugins/loader/checks.ex" => {5, @plugin},
    "platform/lib/platform/plugins/store.ex" => {1, @plugin},
    "platform/lib/platform/plugins/tool_calls.ex" => {1, @plugin},
    "platform/lib/platform/experiments/promotion.ex" => {1, @surface},
    "platform/lib/platform/experiments/surfaces.ex" => {2, @surface},
    "platform/lib/platform/experiments/tools.ex" => {2, @surface},
    "platform/lib/platform/orchestration/heartbeat_scheduler.ex" => {1, @surface},
    "platform/lib/platform/responsibilities/handlers/experiments_scientist.ex" => {1, @surface},
    "platform/lib/platform/external_agents.ex" => {1, "asks about itself, so it is running"},
    "platform/lib/platform_web/live/shell_live.ex" => {2, "the view whose process this is"},
    "platform/lib/platform/security/scanners/code_audit/pattern_loader.ex" =>
      {1, "both answers lead to the same result"},
    "platform/lib/platform/tasks/stack_deployer.ex" => {5, "`git_runner/0` loads the runner"}
  }

  @root Path.expand("../../../..", __DIR__)

  # Mutant: the scan finds nothing, or takes a comment for a use -> red.
  test "every use loads the module first or is known" do
    files = Path.wildcard(Path.join(@root, "*/lib/**/*.ex"))
    assert length(files) > 1_000

    found =
      for file <- files,
          count = file |> File.read!() |> unloaded_uses(),
          count > 0,
          into: %{},
          do: {Path.relative_to(file, @root), count}

    known = Map.new(@known, fn {file, {count, _why}} -> {file, count} end)

    assert found == known, """
    `function_exported?/3` says no for a module that isn't loaded, and a release loads a
    module only when it is first used. Write

        Code.ensure_loaded?(module) and function_exported?(module, :fun, 1)

    or, if the module is certainly loaded there, add the file and the reason to @known.
    A use that is gone goes out of @known as well.

    More than known: #{inspect(Enum.reject(found, &(&1 in known)))}
    Fewer than known: #{inspect(Enum.reject(known, &(&1 in found)))}
    """
  end

  test "the scan tells them apart" do
    assert unloaded_uses("if function_exported?(m, :f, 1), do: m.f(1)") == 1
    assert unloaded_uses("if Code.ensure_loaded?(m) and\n  function_exported?(m, :f, 1) do") == 0
    assert unloaded_uses("Code.ensure_loaded(m)\n\nif function_exported?(m, :f, 1) do") == 0
    assert unloaded_uses("# function_exported?/3 is no use here") == 0
    far = String.duplicate("x = 1\n", 9)
    assert unloaded_uses("Code.ensure_loaded(m)\n#{far}function_exported?(m, :f, 1)") == 1
  end

  defp unloaded_uses(source) do
    lines =
      source |> String.split("\n") |> Enum.map(&String.replace(&1, ~r/^\s*#.*$/, ""))

    lines
    |> Enum.with_index()
    |> Enum.count(fn {line, i} ->
      line =~ ~r/(^|[^`\w.])function_exported\?\(/ and
        not (lines
             |> Enum.slice(max(i - 8, 0)..i)
             |> Enum.join("\n")
             |> String.contains?("ensure_loaded"))
    end)
  end
end
