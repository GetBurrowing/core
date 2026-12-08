defmodule Platform.CiJobTimeoutsTest do
  @moduledoc """
  A drift alarm on `.github/workflows/ci.yml`: every job must carry a
  job-level `timeout-minutes` that is an integer between 1 and 60.

  Without the key GitHub lets a job run for 360 minutes. One hung compile step
  held a `Test (with Play)` job for 83 minutes before it was cancelled by hand,
  so the ceiling here is 60: under that hang and far under the default. The
  values themselves are measured (the comment block above `jobs:` in ci.yml
  gives the window and the rule); this test does not pin each number, only
  that every job has a bounded one, so a raise from a fresh measurement does
  not need a test edit.

  Like `Platform.CiNoSelfHostedRunnersTest`, this reads the workflow text, it
  does not run it, and it does not prove GitHub enforced anything. The
  execution evidence is a CI run in which a job overran a deliberately small
  limit and GitHub stopped it.

  The positive controls at the bottom plant a job with no key, one with
  `timeout-minutes: 360`, and one with an expression string, and assert the
  same checker reports each, so a parser change that stops seeing a form is
  caught.
  """

  use ExUnit.Case, async: true

  @max_minutes 60

  @test_root Path.expand("..", __DIR__)
  @workflows_dir Path.expand("../../../.github/workflows", @test_root)
  @ci_path Path.join(@workflows_dir, "ci.yml")

  defp parse!(text), do: YamlElixir.read_from_string!(text)

  defp jobs(doc), do: Map.get(doc, "jobs") || %{}

  # [{job_id, reason}] for every job in `doc` without a bounded integer limit.
  defp violations(doc) do
    for {job_id, job} <- jobs(doc),
        reason <- job_violations(job),
        do: {job_id, reason}
  end

  defp job_violations(job) when is_map(job) do
    case Map.fetch(job, "timeout-minutes") do
      :error ->
        ["has no `timeout-minutes` (GitHub's default is 360 minutes)"]

      {:ok, minutes} when is_integer(minutes) and minutes >= 1 and minutes <= @max_minutes ->
        []

      {:ok, minutes} when is_integer(minutes) ->
        ["`timeout-minutes: #{minutes}` is outside 1..#{@max_minutes}"]

      {:ok, other} ->
        ["`timeout-minutes: #{inspect(other)}` is not an integer this guard can check"]
    end
  end

  defp job_violations(job), do: ["is not a map: #{inspect(job)}"]

  test "ci.yml has jobs to check" do
    assert File.exists?(@ci_path), "#{@ci_path} is missing; this guard would pass vacuously."

    assert map_size(jobs(parse!(File.read!(@ci_path)))) > 0,
           "ci.yml parsed with no jobs; this guard would pass vacuously."
  end

  test "every job in ci.yml has an integer timeout-minutes between 1 and #{@max_minutes}" do
    found =
      for {job_id, reason} <- violations(parse!(File.read!(@ci_path))),
          do: "job `#{job_id}` #{reason}"

    assert found == [],
           "ci.yml jobs without a bounded job-level `timeout-minutes`. Set one from a " <>
             "measurement of green runs (at least 2x the slowest, floor 10), as the " <>
             "comment above `jobs:` describes; never remove one:\n  " <>
             Enum.join(found, "\n  ")
  end

  describe "positive controls: the checker reports every unbounded form" do
    @planted [
      missing_key: """
      jobs:
        a:
          runs-on: ubuntu-latest
      """,
      over_ceiling: """
      jobs:
        a:
          runs-on: ubuntu-latest
          timeout-minutes: 360
      """,
      expression_string: """
      jobs:
        a:
          runs-on: ubuntu-latest
          timeout-minutes: ${{ vars.CI_TIMEOUT }}
      """
    ]

    for {form, yaml} <- @planted do
      @yaml yaml
      test "#{form} is reported" do
        assert [{"a", _reason}] = violations(parse!(@yaml))
      end
    end

    test "a bounded integer passes, and each planted job is reported by name" do
      yaml = """
      jobs:
        ok:
          runs-on: ubuntu-latest
          timeout-minutes: 10
        bare:
          runs-on: ubuntu-latest
        zero:
          runs-on: ubuntu-latest
          timeout-minutes: 0
      """

      assert violations(parse!(yaml)) |> Enum.map(&elem(&1, 0)) |> Enum.sort() == [
               "bare",
               "zero"
             ]
    end
  end
end
