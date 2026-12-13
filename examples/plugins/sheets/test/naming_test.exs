defmodule Plugins.Sheets.NamingTest do
  use ExUnit.Case, async: true

  alias Plugins.Sheets.Naming

  test "a new sheet is one more than the highest Sheet <n>, or Sheet 1" do
    assert Naming.next_name([]) == "Sheet 1"
    assert Naming.next_name(["Sheet 1", "Sheet 3"]) == "Sheet 4"
    assert Naming.next_name(["Budget"]) == "Sheet 1"
    assert Naming.next_name(["Rent"]) == "Sheet 1"
    assert Naming.next_name(["Sheet 2", "Budget", "Sheet 10"]) == "Sheet 11"
    assert Naming.next_name(["Sheet 1a", "My Sheet 4", "sheet 5"]) == "Sheet 1"
  end

  test "duplicate names are allowed" do
    assert Naming.next_name(["Budget", "Budget"]) == "Sheet 1"
    assert {:ok, "Budget"} = Naming.clean("Budget")
  end

  test "an empty name is refused with the line the header shows" do
    assert {:error, "A sheet needs a name."} = Naming.clean("")
    assert {:error, "A sheet needs a name."} = Naming.clean("   ")
    assert {:error, "A sheet needs a name."} = Naming.clean(nil)
  end

  test "a name is trimmed and kept to 120 characters" do
    assert {:ok, "Rent"} = Naming.clean("  Rent ")
    long = String.duplicate("x", 200)
    assert {:ok, name} = Naming.clean(long)
    assert String.length(name) == 120
  end
end
