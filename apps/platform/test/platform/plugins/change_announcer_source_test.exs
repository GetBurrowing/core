defmodule Platform.Plugins.ChangeAnnouncerSourceTest do
  # `lib/platform/plugins/change_announcer.ex` is listed in `@known_safe` in
  # test/platform/regression/supervised_task_repo_audit_test.exs on the ground
  # that its supervised task never calls `Repo`. That audit matches file paths
  # and spawn sites only; it never reads for `Repo`. This test holds the
  # ground the entry stands on.
  use ExUnit.Case, async: true

  @source_path Path.expand("../../../lib/platform/plugins/change_announcer.ex", __DIR__)

  test "change_announcer.ex never references Repo" do
    source = File.read!(@source_path)

    refute Regex.match?(~r/\bRepo\b/, source), message(source)
    refute String.contains?(source, "Platform.Repo"), message(source)
  end

  defp message(source) do
    lines =
      source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.filter(fn {line, _} -> Regex.match?(~r/\bRepo\b/, line) end)
      |> Enum.map_join("\n", fn {line, n} -> "  #{n}: #{String.trim(line)}" end)

    """
    lib/platform/plugins/change_announcer.ex references Repo:

    #{lines}

    Its supervised task is exempt from the DBConnection.OwnershipError rescue
    only because it never touches the database: see the
    "lib/platform/plugins/change_announcer.ex" entry in @known_safe in
    test/platform/regression/supervised_task_repo_audit_test.exs. Keep the
    database out of the spawned body, or add the rescue and drop that entry.
    """
  end
end
