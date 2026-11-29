defmodule Platform.Meetings.TranscriptGap do
  @moduledoc """
  The gap marker: an ENTRY in a meeting transcript's `segments` JSONB array
  saying where transcription changed source or stopped (task 01a223a2
  stage 3). It is never a second `meeting_transcripts` row and never a new
  column, so no migration.

      %{"kind" => "gap", "id" => uuid, "start_time" => ms,
        "started_at" => iso8601, "ended_at" => iso8601,
        "took_over" => "backup" | "device" | "primary" | nil}

  `ended_at == started_at` means a backup took over with nothing missed.
  `took_over: "primary"` is the primary transcriber coming back from a
  backup or the device (v3 stage 5): logged at the switch, and never worded
  as a backup taking over.

  NEVER add a `"text"`, `"participant_identity"` or `"speaker_name"` key.
  The stored `search_vector` column (migration 20260804014331) and
  `Platform.Meetings.Archive`'s query-time copy both index
  `jsonb_path_query_array(segments, '$[*].text')`; a gap entry has no
  `text`, so both skip it with no SQL change, and nobody can be attributed
  speech they never said. A missing minute is shown as missing, never
  stitched over.

  Readers go through `Platform.Meetings.Transcript.entry_kind/1` and format
  a gap with `marker_words/1` (prompts) or `marker_line/1` (exports and the
  pane, the design canvas wording).
  """

  @took_over ~w(backup device primary)

  @doc "Build a gap entry. `start_time` is ms on the transcript's own clock."
  @spec build(map()) :: map()
  def build(%{started_at: %DateTime{} = started_at, ended_at: %DateTime{} = ended_at} = attrs) do
    %{
      "kind" => "gap",
      "id" => Platform.Types.UUIDv7.generate(),
      "start_time" => max(Map.get(attrs, :start_time, 0), 0),
      "started_at" => DateTime.to_iso8601(started_at),
      "ended_at" => DateTime.to_iso8601(ended_at),
      "took_over" => took_over(Map.get(attrs, :took_over))
    }
  end

  defp took_over(value) when value in @took_over, do: value
  defp took_over(value) when is_atom(value) and not is_nil(value), do: took_over(to_string(value))
  defp took_over(_), do: nil

  @doc "True when the entry spans no time: a backup took over, nothing was missed."
  @spec no_gap?(map()) :: boolean()
  def no_gap?(entry), do: entry["started_at"] == entry["ended_at"]

  @doc """
  Prompt wording (completion and summary prompts):
  `not transcribed 19:42–19:43, a backup took over` or
  `19:42, a backup took over, nothing was missed`.
  """
  @spec marker_words(map()) :: String.t()
  def marker_words(entry), do: render(entry, ", ")

  @doc """
  The design canvas wording (exports, the transcript pane):
  `not transcribed 19:42–19:43 · a backup took over` or
  `19:42 · a backup took over · nothing was missed`.
  """
  @spec marker_line(map()) :: String.t()
  def marker_line(entry), do: render(entry, " · ")

  defp render(entry, sep) do
    from = hh_mm(entry["started_at"])
    to = hh_mm(entry["ended_at"])
    took = if entry["took_over"] in ["backup", "device"], do: "a backup took over"

    cond do
      entry["took_over"] == "primary" and no_gap?(entry) ->
        Enum.join([from, "transcription is back", "nothing was missed"], sep)

      entry["took_over"] == "primary" ->
        "not transcribed #{from}–#{to}"

      no_gap?(entry) and took ->
        Enum.join([from, took, "nothing was missed"], sep)

      took ->
        Enum.join(["not transcribed #{from}–#{to}", took], sep)

      true ->
        "not transcribed #{from}–#{to}"
    end
  end

  defp hh_mm(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> Calendar.strftime(dt, "%H:%M")
      _ -> "--:--"
    end
  end

  defp hh_mm(_), do: "--:--"
end
