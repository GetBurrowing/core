defmodule Plugins.Sheets.UpgradeTest do
  use ExUnit.Case, async: true

  alias Plugins.Sheets.Data

  test "sheets is at version 2 with a 1 -> 2 step, cells at version 1" do
    collections = Map.new(Data.collections(), &{&1.name, &1})
    assert %{version: 2, upgrades: %{1 => step}} = collections["sheets"]
    assert is_function(step, 1)
    assert %{version: 1} = collections["cells"]
  end

  test "the step turns a version 1 {title} into {name, cols, rows}" do
    %{upgrades: %{1 => step}} = Enum.find(Data.collections(), &(&1.name == "sheets"))

    assert step.(%{"title" => "Budget"}) == %{"name" => "Budget", "cols" => 8, "rows" => 20}
    assert step.(%{"title" => "  "}) == %{"name" => "Untitled", "cols" => 8, "rows" => 20}

    assert %{"name" => name} = step.(%{"title" => String.duplicate("y", 300)})
    assert String.length(name) == 120
  end

  test "the upgraded body satisfies the version 2 schema" do
    %{schema: schema, upgrades: %{1 => step}} =
      Enum.find(Data.collections(), &(&1.name == "sheets"))

    resolved = ExJsonSchema.Schema.resolve(schema)
    assert :ok = ExJsonSchema.Validator.validate(resolved, step.(%{"title" => "Q1"}))
    assert {:error, _} = ExJsonSchema.Validator.validate(resolved, %{"title" => "Q1"})
  end

  test "a version 1 body with no title raises, which rolls the collection back" do
    %{upgrades: %{1 => step}} = Enum.find(Data.collections(), &(&1.name == "sheets"))
    assert_raise ArgumentError, fn -> step.(%{"other" => 1}) end
  end
end
