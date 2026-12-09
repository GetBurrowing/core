defmodule Platform.Rollup.ToolHandlers do
  @moduledoc """
  The `rollup_search` MCP tool (ADR 0062, task 01a23287 stage 4).

  Listed ONLY while this install is rollup headquarters
  (`Platform.Rollup.Link.role/0 == :parent`): `Platform.Federation.ToolSurface`
  appends `definitions/0` to the `memory` bundle through `listed/0`, so a
  never-linked install and a location list it nowhere and
  `ToolAuthorization` denies it. `search/2` re-checks the role for any
  caller that reaches it without authorization.

  It is part of core's surface, not a `Platform.Extension` bundle: an
  extension is compiled into the image at build time and cannot be gated
  by a runtime role (stage 1, premise c).
  """

  alias Platform.Rollup.{Coverage, Link, Search}

  @tool "rollup_search"

  @doc "The tool's name."
  @spec tool_name() :: String.t()
  def tool_name, do: @tool

  @doc "The definitions to list now: the tool on headquarters, else none."
  @spec listed() :: [map()]
  def listed do
    if parent?(), do: definitions(), else: []
  end

  @doc "The tool definition, whatever the role (for reserved names)."
  @spec definitions() :: [map()]
  def definitions do
    [
      %{
        name: @tool,
        description:
          "Search what every linked location has sent to this headquarters install: the rolled-up knowledge base entries and the locations' channel messages. Each hit names the locations it came from. When you answer from these hits, name each location in your answer, end it with a line \"Sources: \" followed by the location names of the hits you used, and then give the `coverage_line` verbatim on its own line, so the reader knows which locations the answer drew on and where it may be incomplete.",
        parameters: %{
          query: %{
            type: "string",
            required: true,
            description: "Words to find in entry titles, entry text and messages"
          },
          limit: %{
            type: "integer",
            required: false,
            description: "Max hits to return (default 10, max 50)"
          }
        },
        returns:
          "{hits: [{kind: \"entry\" | \"message\", id, title, snippet, as_of, sources: [{location_name, location_url, item_url}]}], total, has_more, coverage_line, coverage: {locations: [{name, base_url}], lines: [{kind, mark, text, which}]}}. `total` counts every match before the limit.",
        limitations:
          "Headquarters installs only; the tool is not listed anywhere else. A case-insensitive substring match over what this install already holds; it calls no outside service, so it answers even while curation is paused. A location's limited categories and spaces were never sent here, and the coverage line says so.",
        when_to_use:
          "When someone at headquarters asks what the locations know, do or said about something, across locations."
      }
    ]
  end

  @doc "Run `rollup_search`. Refuses unless this install is headquarters."
  @spec search(map(), map()) :: {:ok, map()} | {:error, map()}
  def search(args, _context) do
    if parent?() do
      query = args |> Map.get("query", Map.get(args, :query)) |> to_string() |> String.trim()

      if query == "" do
        {:error,
         %{error: "rollup_search: `query` is required", code: :invalid_args, recoverable: true}}
      else
        result = Search.search(query: query, limit: Map.get(args, "limit", Map.get(args, :limit)))

        {:ok,
         %{
           hits: Enum.map(result.hits, &hit/1),
           total: result.total,
           has_more: length(result.hits) < result.total,
           coverage_line: result.coverage_line,
           coverage: Coverage.to_map(result.coverage)
         }}
      end
    else
      {:error,
       %{
         error: "rollup_search: this install is not a rollup headquarters",
         code: :not_available,
         recoverable: false
       }}
    end
  end

  defp hit(hit) do
    %{
      kind: hit.kind,
      id: hit.id,
      title: hit.title,
      snippet: hit.snippet,
      as_of: hit.as_of && DateTime.to_iso8601(hit.as_of),
      sources: hit.sources
    }
  end

  defp parent? do
    Link.role() == :parent
  rescue
    _ -> false
  end
end
