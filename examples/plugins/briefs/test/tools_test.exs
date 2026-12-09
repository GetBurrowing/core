defmodule Plugins.Briefs.ToolsTest do
  use ExUnit.Case, async: true

  alias Plugins.Briefs.Tools

  defp declaration(name), do: Enum.find(Tools.declarations(), &(&1.name == name))

  defp valid?(name, args) do
    schema = declaration(name).input_schema |> ExJsonSchema.Schema.resolve()
    ExJsonSchema.Validator.validate(schema, args) == :ok
  end

  test "declares save_brief and get_brief, each with an object schema and a run of arity 2" do
    assert Enum.map(Tools.declarations(), & &1.name) == ["save_brief", "get_brief"]

    for d <- Tools.declarations() do
      assert d.input_schema["type"] == "object"
      assert is_function(d.run, 2)
      assert String.trim(d.description) != ""
    end
  end

  test "save_brief's shape: summary 1..2000, key_points 1..10, sources 0..10 {title, url}" do
    ok = %{
      "summary" => "S",
      "key_points" => ["a"],
      "sources" => [%{"title" => "T", "url" => "https://example.com"}]
    }

    assert valid?("save_brief", ok)
    assert valid?("save_brief", Map.delete(ok, "sources"))
    refute valid?("save_brief", Map.delete(ok, "key_points"))
    refute valid?("save_brief", %{ok | "summary" => 5})
    refute valid?("save_brief", %{ok | "summary" => ""})
    refute valid?("save_brief", %{ok | "summary" => String.duplicate("s", 2001)})
    refute valid?("save_brief", %{ok | "key_points" => []})
    refute valid?("save_brief", %{ok | "key_points" => List.duplicate("p", 11)})

    refute valid?("save_brief", %{
             ok
             | "sources" => List.duplicate(%{"title" => "T", "url" => "u"}, 11)
           })

    refute valid?("save_brief", %{ok | "sources" => [%{"title" => "T"}]})
  end

  test "save_brief outside a brief's space refuses instead of writing" do
    assert {:error, message} =
             Tools.save_brief(%{"summary" => "S", "key_points" => ["a"]}, %{
               owner_key: nil,
               caller: %{kind: :agent, agent_id: Ecto.UUID.generate()}
             })

    assert message =~ "background space"
  end
end
