defmodule Plugins.Briefs.Tools do
  @moduledoc """
  The two tools Briefs declares (`plugin_tools/0`). Core validates every
  call's arguments against `input_schema` BEFORE the function runs, so a
  function here only ever sees arguments of the declared shape.

    * `save_brief`: stores the brief for the background space the call came
      from (`ctx.owner_key` is the brief id), stamped with who saved it and
      when. An agent's save stamps the agent; a person's edit (the page
      calls the same tool with a person caller) keeps the agent's stamp and
      adds `edited by <person>` to the trail.
    * `get_brief`: returns the saved brief for that space, or `nil`.

  Both are idempotent per brief: calling `save_brief` twice with the same
  arguments leaves the same record.
  """

  alias Plugins.Briefs.Data

  def declarations do
    [
      %{
        name: "save_brief",
        description:
          "Save the brief for the topic of this background space: a short summary, the key points and the sources you used. Saving again replaces the brief.",
        input_schema: %{
          "type" => "object",
          "required" => ["summary", "key_points"],
          "properties" => %{
            "summary" => %{"type" => "string", "minLength" => 1, "maxLength" => 2000},
            "key_points" => %{
              "type" => "array",
              "minItems" => 1,
              "maxItems" => 10,
              "items" => %{"type" => "string", "minLength" => 1, "maxLength" => 500}
            },
            "sources" => %{"type" => "array", "maxItems" => 10, "items" => Data.source_schema()}
          }
        },
        run: &__MODULE__.save_brief/2
      },
      %{
        name: "get_brief",
        description:
          "Read the brief saved for this background space, or null when none is saved.",
        input_schema: %{"type" => "object"},
        run: &__MODULE__.get_brief/2
      }
    ]
  end

  @doc false
  def save_brief(_args, %{owner_key: nil}),
    do: {:error, "save_brief needs a brief: call it from a brief's background space"}

  def save_brief(args, %{owner_key: id, caller: caller}) do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    previous = Data.brief(id) || %{}

    stamp =
      case caller do
        %{kind: :agent, agent_id: agent_id} ->
          %{
            "agent_id" => agent_id,
            "agent_name" => agent_name(agent_id),
            "researched_at" => now
          }

        %{kind: :person, user_id: user_id} ->
          previous
          |> Map.take(["agent_id", "agent_name", "researched_at"])
          |> Map.merge(%{"edited_by" => person_name(user_id), "edited_at" => now})
      end

    body =
      Map.merge(stamp, %{
        "summary" => args["summary"],
        "key_points" => args["key_points"],
        "sources" => args["sources"] || [],
        "saved_at" => now
      })

    case Data.put_brief(id, body) do
      {:ok, _} -> {:ok, %{"saved" => id, "saved_at" => now}}
      {:error, reason} -> {:error, "the brief could not be stored: #{inspect(reason)}"}
    end
  end

  @doc false
  def get_brief(_args, %{owner_key: nil}), do: {:ok, %{"brief" => nil}}
  def get_brief(_args, %{owner_key: id}), do: {:ok, %{"brief" => Data.brief(id)}}

  defp agent_name(id) do
    case Platform.Agents.get_agent(id) do
      %{name: name} when is_binary(name) -> name
      _ -> "An agent"
    end
  end

  defp person_name(id) do
    case Platform.Accounts.get_user(id) do
      %{name: name} when is_binary(name) and name != "" -> name
      _ -> "a person"
    end
  end
end
