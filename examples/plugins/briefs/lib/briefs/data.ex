defmodule Plugins.Briefs.Data do
  @moduledoc """
  The Briefs collections and every store call.

    * `briefs`: the saved result, one record per brief id, written ONLY by
      the declared tool `save_brief` (`Plugins.Briefs.Tools`).
    * `asks`: one record per brief id: the topic, which agent was asked,
      when, and the ask's status (`asked`, `working`, `done`, `failed`,
      `unusable`). The page writes these.
    * `settings`: which agent this install chose (record id `"agent"`).
  """

  alias Platform.Plugins.Store

  @plugin "briefs"

  @source %{
    "type" => "object",
    "required" => ["title", "url"],
    "properties" => %{
      "title" => %{"type" => "string", "minLength" => 1, "maxLength" => 300},
      "url" => %{"type" => "string", "minLength" => 1, "maxLength" => 2000}
    }
  }

  @doc "The JSON Schema of one source: `{title, url}`."
  def source_schema, do: @source

  def collections do
    [
      %{
        name: "briefs",
        version: 1,
        schema: %{
          "type" => "object",
          "required" => ["summary", "key_points", "sources", "saved_at"],
          "properties" => %{
            "summary" => %{"type" => "string"},
            "key_points" => %{"type" => "array", "items" => %{"type" => "string"}},
            "sources" => %{"type" => "array", "items" => @source},
            "saved_at" => %{"type" => "string"}
          }
        },
        upgrades: %{}
      },
      %{
        name: "asks",
        version: 1,
        schema: %{
          "type" => "object",
          "required" => ["topic", "status"],
          "properties" => %{
            "topic" => %{"type" => "string", "minLength" => 1},
            "status" => %{"enum" => ["asked", "working", "done", "failed", "unusable"]}
          }
        },
        upgrades: %{}
      },
      %{
        name: "settings",
        version: 1,
        schema: %{"type" => "object", "required" => ["agent_id"]},
        upgrades: %{}
      }
    ]
  end

  def plugin, do: @plugin

  def brief(id), do: body(Store.get(@plugin, "briefs", id))
  def put_brief(id, body), do: Store.put(@plugin, "briefs", id, body)

  def ask(id), do: body(Store.get(@plugin, "asks", id))
  def put_ask(id, body), do: Store.put(@plugin, "asks", id, body)

  def list_asks do
    case Store.list(@plugin, "asks", order_by: {:desc, :inserted_at}, limit: 50) do
      {:ok, rows} -> {:ok, Enum.map(rows, &{&1.id, &1.body})}
      {:error, _} = error -> error
    end
  end

  def list_briefs do
    case Store.list(@plugin, "briefs", limit: 50) do
      {:ok, rows} -> {:ok, Map.new(rows, &{&1.id, &1.body})}
      {:error, _} = error -> error
    end
  end

  def agent_id, do: get_in(body(Store.get(@plugin, "settings", "agent")) || %{}, ["agent_id"])
  def put_agent(id), do: Store.put(@plugin, "settings", "agent", %{"agent_id" => id})

  defp body({:ok, %{body: body}}), do: body
  defp body(_), do: nil
end
