defmodule Goals.ScratchFirstPassFailureTest do
  # Scratch control only: a deliberate first-pass failure. Never merged.
  use ExUnit.Case, async: true

  test "scratch control: deliberate first-pass failure" do
    assert false
  end
end
