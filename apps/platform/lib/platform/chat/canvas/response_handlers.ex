defmodule Platform.Chat.Canvas.ResponseHandlers do
  @moduledoc """
  Tool handler for `canvas_responses_list` (task 01a2b8c9): every vote and
  every piece of written feedback people left on a canvas's `vote` nodes,
  each with its author and time.

  Authorization is `Platform.Chat.Canvas.ToolAccess.fetch_for_read/3`, the
  same call `canvas_get` makes with the same runtime access options, so this
  tool reads exactly the canvases `canvas_get` reads. Like `VersionHandlers`,
  it never refers back to `Platform.Federation.ToolSurface`.
  """

  alias Platform.Chat.Canvas.ToolAccess
  alias Platform.Chat.CanvasResponses
  alias Platform.Federation.ResultBound

  @doc """
  canvas_responses_list — `%{"canvas_id" => string}`.

  Returns

      %{
        canvas_id: String.t(),
        proposals: %{proposal_key => %{tallies: %{choice => count}, votes, feedback}},
        responses: [%{id, proposal_key, kind: "vote" | "feedback", choice, body,
                      author_id, author_name, inserted_at, updated_at}],
        total: integer, has_more: false
      }

  `responses` is every row, oldest first. A vote row is the author's CURRENT
  choice (`updated_at` moves when they change it); feedback rows are
  append-only, so `updated_at == inserted_at`. Timestamps are ISO 8601 UTC.
  """
  @spec list(map(), map(), keyword()) :: {:ok, map()} | {:error, map()}
  def list(args, context, opts \\ []) do
    with {:ok, canvas} <- ToolAccess.fetch_for_read(Map.get(args, "canvas_id"), context, opts) do
      rows = CanvasResponses.list_for_canvas(canvas.id)

      {:ok,
       ResultBound.whole(:responses, Enum.map(rows, &serialize/1), %{
         canvas_id: canvas.id,
         proposals: proposals(rows)
       })}
    end
  end

  defp serialize(row) do
    %{
      id: row.id,
      proposal_key: row.proposal_key,
      kind: row.kind,
      choice: row.choice,
      body: row.body,
      author_id: row.author_id,
      author_name: row.author_name,
      inserted_at: DateTime.to_iso8601(row.inserted_at),
      updated_at: DateTime.to_iso8601(row.updated_at)
    }
  end

  # One summary per proposal key. A MAP, not a list: `responses` must stay
  # the envelope's only list-valued key, because that is the key
  # `ResultBound.fit/2`'s payload backstop shrinks.
  defp proposals(rows) do
    rows
    |> Enum.group_by(& &1.proposal_key)
    |> Map.new(fn {key, group} ->
      votes = Enum.filter(group, &(&1.kind == "vote"))

      {key,
       %{
         tallies: Enum.frequencies_by(votes, & &1.choice),
         votes: length(votes),
         feedback: Enum.count(group, &(&1.kind == "feedback"))
       }}
    end)
  end
end
