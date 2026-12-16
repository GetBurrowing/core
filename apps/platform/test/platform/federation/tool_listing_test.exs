defmodule Platform.Federation.ToolListingTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Platform.Federation.ToolListing

  defp tools(names), do: Enum.map(names, &%{name: &1})
  defp names(tools), do: Enum.map(tools, & &1.name)

  test "full is the identity" do
    held = tools(~w(task_get burrow_run canvas_create))
    assert ToolListing.apply(held, :full) == held
  end

  test "compact keeps only the compact names the runtime holds, in held order" do
    held = tools(~w(task_get send_media canvas_create burrow_run_describe burrow_run react))

    assert names(ToolListing.apply(held, :compact)) ==
             ~w(send_media burrow_run_describe burrow_run)
  end

  test "compact never adds a name the runtime does not hold" do
    held = tools(~w(task_get burrow_run burrow_run_describe))

    listed = names(ToolListing.apply(held, :compact))
    assert listed == ~w(burrow_run burrow_run_describe)
    refute "send_media" in listed
  end

  test "compact without burrow_run falls back to the full set and warns" do
    held = tools(~w(task_get send_media canvas_create))

    log = capture_log(fn -> assert ToolListing.apply(held, :compact, "rt-x") == held end)
    assert log =~ "burrow_run"
    assert log =~ "rt-x"
  end

  test "compact_names is the three-name set" do
    assert ToolListing.compact_names() == ~w(burrow_run burrow_run_describe send_media)
  end
end
