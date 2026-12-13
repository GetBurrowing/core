defmodule Platform.Meetings.TranscriptGapTest do
  @moduledoc """
  Gap markers as ENTRIES in a meeting transcript's `segments` JSONB (task
  01a223a2 stage 3): one transcript row before and after, old entries read
  as segments, each reader's one clause, and the search vectors skip the
  marker with no SQL change.
  """

  use Platform.DataCase, async: false

  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.CompletionPrompt
  alias Platform.Meetings.SummaryPrompt
  alias Platform.Meetings.Transcript
  alias Platform.Meetings.TranscriptGap
  alias Platform.Repo
  alias PlatformWeb.TranscriptController

  @t0 ~U[2026-11-28 19:40:00.000000Z]

  defp gap(started_at, ended_at, took_over) do
    TranscriptGap.build(%{
      started_at: started_at,
      ended_at: ended_at,
      took_over: took_over,
      start_time: DateTime.diff(started_at, @t0, :millisecond)
    })
  end

  defp space! do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Gap #{n}", slug: "gap-#{n}", kind: "channel"})
    space
  end

  defp transcript! do
    space = space!()
    room_name = Meetings.room_name_for_space(space.id)
    {:ok, t} = Meetings.ensure_transcript(%{room_id: room_name, space_id: space.id})
    t
  end

  describe "the entry" do
    test "has no text or speaker key, and a no-gap entry has equal times" do
      entry = gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:42:00Z], :backup)
      assert entry["kind"] == "gap"
      assert entry["took_over"] == "backup"
      refute Map.has_key?(entry, "text")
      refute Map.has_key?(entry, "participant_identity")
      refute Map.has_key?(entry, "speaker_name")
      assert TranscriptGap.no_gap?(entry)
      assert gap(@t0, @t0, "anything else")["took_over"] == nil
    end

    test "entry_kind: gap only for kind gap; every older entry reads as a segment" do
      assert Transcript.entry_kind(gap(@t0, @t0, :device)) == "gap"

      assert Transcript.entry_kind(%{"text" => "hello", "participant_identity" => "user:x"}) ==
               "segment"

      assert Transcript.entry_kind(%{"kind" => "something"}) == "segment"
      assert Transcript.entry_kind(nil) == "segment"
    end

    test "both wordings, in prompt and canvas forms" do
      with_gap = gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:43:10Z], :device)
      no_gap = gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:42:00Z], :backup)

      assert TranscriptGap.marker_line(with_gap) ==
               "not transcribed 19:42–19:43 · a backup took over"

      assert TranscriptGap.marker_line(no_gap) ==
               "19:42 · a backup took over · nothing was missed"

      assert TranscriptGap.marker_words(with_gap) ==
               "not transcribed 19:42–19:43, a backup took over"

      assert TranscriptGap.marker_words(no_gap) == "19:42, a backup took over, nothing was missed"

      nothing = gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:45:00Z], nil)
      assert TranscriptGap.marker_line(nothing) == "not transcribed 19:42–19:45"
    end
  end

  describe "readers" do
    setup do
      segment = %{
        "id" => "seg-1",
        "participant_identity" => "user:a",
        "speaker_name" => "Ada",
        "text" => "ship it on Tuesday",
        "start_time" => 61_000
      }

      %{segment: segment, gap: gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:43:00Z], :backup)}
    end

    test "completion prompt: the gap line has an EMPTY id column", %{segment: seg, gap: g} do
      [first, second] = String.split(CompletionPrompt.format_transcript([seg, g]), "\n")
      assert first == "seg-1 | 00:01:01 | Ada: ship it on Tuesday"
      assert second == " | 00:02:00 | (not transcribed 19:42–19:43, a backup took over)"
      assert [id | _] = String.split(second, " | ")
      assert id == ""
    end

    test "summary prompt carries the marker", %{segment: seg, gap: g} do
      assert SummaryPrompt.format_segments([seg, g]) ==
               "[00:01:01] Ada: ship it on Tuesday\n" <>
                 "[00:02:00] (not transcribed 19:42–19:43, a backup took over)"
    end

    test "the export renders the canvas marker line", %{segment: seg, gap: g} do
      assert TranscriptController.format_transcript(%{segments: [seg, g]}) ==
               "[00:01:01] Ada: ship it on Tuesday\n" <>
                 "[00:02:00] not transcribed 19:42–19:43 · a backup took over"
    end
  end

  describe "append_segment/2 with a gap entry" do
    test "one transcript row before and after; no speaker enrichment" do
      t = transcript!()

      {:ok, _} =
        Meetings.append_segment(t.id, %{
          "participant_identity" => "user:a",
          "speaker_name" => "Ada",
          "text" => "we decided to ship",
          "start_time" => 0
        })

      count = fn ->
        Repo.aggregate(from(x in Transcript, where: x.room_id == ^t.room_id), :count)
      end

      assert count.() == 1
      entry = gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:43:00Z], :device)
      {:ok, updated} = Meetings.append_segment(t.id, entry)
      assert count.() == 1

      stored = List.last(updated.segments)
      assert stored["kind"] == "gap"
      refute Map.has_key?(stored, "text")
      refute Map.has_key?(stored, "speaker_name")
      assert length(updated.segments) == 2
    end

    test "the stored search_vector does not change, and the archive vector skips the marker" do
      t = transcript!()

      {:ok, _} =
        Meetings.append_segment(t.id, %{
          "participant_identity" => "user:a",
          "text" => "the onboarding funnel review",
          "start_time" => 0
        })

      vector = fn ->
        %{rows: [[v]]} =
          Repo.query!("SELECT search_vector::text FROM meeting_transcripts WHERE id = $1", [
            Ecto.UUID.dump!(t.id)
          ])

        v
      end

      before = vector.()

      {:ok, _} =
        Meetings.append_segment(
          t.id,
          gap(~U[2026-11-28 19:42:00Z], ~U[2026-11-28 19:43:00Z], :backup)
        )

      assert vector.() == before

      # `Platform.Meetings.Archive`'s query-time transcript vector, the same
      # expression it builds (archive.ex type_vector(:transcripts)).
      %{rows: [[matches_marker, matches_speech]]} =
        Repo.query!(
          """
          SELECT
            to_tsvector('english', coalesce(jsonb_path_query_array(segments, '$[*].text')::text, ''))
              @@ plainto_tsquery('english', 'transcribed backup took'),
            to_tsvector('english', coalesce(jsonb_path_query_array(segments, '$[*].text')::text, ''))
              @@ plainto_tsquery('english', 'onboarding funnel')
          FROM meeting_transcripts WHERE id = $1
          """,
          [Ecto.UUID.dump!(t.id)]
        )

      refute matches_marker
      assert matches_speech
    end
  end

  # v3 stage 5 (review F3b): the device handing back to the primary
  # transcriber is logged at the switch, with no false takeover suffix.
  test "a return to the primary transcriber reads plainly" do
    at = ~U[2026-11-28 19:42:00Z]
    entry = TranscriptGap.build(%{started_at: at, ended_at: at, took_over: "primary"})
    assert entry["took_over"] == "primary"

    assert TranscriptGap.marker_line(entry) ==
             "19:42 · transcription is back · nothing was missed"

    refute TranscriptGap.marker_line(entry) =~ "a backup took over"
  end
end
