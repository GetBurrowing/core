defmodule Platform.Rollup.CoverageTest do
  @moduledoc """
  Task 01a23287 stage 4: the coverage line's wording, verbatim from the
  visual direction canvas (node `md`, "Coverage line wording"), plus the
  counted form and the declared paused sentence.
  """

  use Platform.DataCase, async: true

  alias Platform.Repo
  alias Platform.Rollup.{Child, ChildLimit, Coverage}

  @now ~U[2026-12-01 15:00:00.000000Z]
  @recent ~U[2026-12-01 14:50:00.000000Z]
  @old ~U[2026-12-01 12:00:00.000000Z]

  defp loc(name, opts \\ []) do
    id = "0b7f1c4e-0000-4000-8000-#{:io_lib.format("~12.16.0b", [:erlang.phash2(name)])}"

    %{
      "install_id" => to_string(id),
      "name" => name,
      "base_url" => "http://#{String.downcase(String.replace(name, " ", "-"))}.test",
      "status" => Keyword.get(opts, :status, "linked"),
      "linked_at" => "2026-11-01T00:00:00Z",
      "feed_token_sha256" => Keyword.get(opts, :token_sha, String.duplicate("b", 64))
    }
  end

  defp intake!(%{"install_id" => id}, last_received_at, outcomes \\ ["accepted"]) do
    Repo.insert!(%Child{
      child_install_id: id,
      last_received_at: last_received_at,
      recent_outcomes: Enum.map(outcomes, &%{"outcome" => &1, "at" => "2026-12-01T14:00:00Z"})
    })
  end

  defp limit!(%{"install_id" => id}, category, target \\ nil) do
    Repo.insert!(%ChildLimit{
      child_install_id: id,
      category: category,
      target_id: target,
      set_by: "A. Admin",
      set_at: @old
    })
  end

  defp coverage(locations, opts \\ []) do
    Coverage.compute(Keyword.merge([now: @now, locations: locations, paused_since: nil], opts))
  end

  defp texts(c), do: c |> Coverage.lines() |> Enum.map(& &1.text)

  test "all current, nothing limited: \"From all <N> locations.\" with no mark" do
    a = loc("Location A")
    b = loc("Location B")
    intake!(a, @recent)
    intake!(b, @recent)

    c = coverage([a, b])
    assert [%{kind: :all, mark: nil, text: "From all 2 locations."}] = Coverage.lines(c)
    assert Coverage.line(c) == "From all 2 locations."

    one = loc("Location One")
    intake!(one, @recent)
    assert Coverage.line(coverage([one])) == "From all 1 locations."
  end

  test "limit: \"<Location> limits <category>, so this may leave it out.\"" do
    a = loc("Location A")
    b = loc("Location B")
    intake!(a, @recent)
    intake!(b, @recent)
    limit!(b, "messages")

    c = coverage([a, b])
    assert texts(c) == ["Location B limits messages, so this may leave it out."]
    assert [%{kind: :limit, mark: "ⓘ"}] = Coverage.lines(c)
    assert Coverage.line(c) == "ⓘ Location B limits messages, so this may leave it out."
  end

  test "a space limit names no space; categories of one location are joined" do
    a = loc("Location A")
    intake!(a, @recent)
    space_id = "0b7f1c4e-0000-4000-8000-00000000beef"
    limit!(a, "space", space_id)

    assert texts(coverage([a])) == ["Location A limits 1 space, so this may leave it out."]
    refute Coverage.line(coverage([a])) =~ space_id

    limit!(a, "journal")
    limit!(a, "space", "0b7f1c4e-0000-4000-8000-00000000cafe")

    assert texts(coverage([a])) == [
             "Location A limits journal and 2 spaces, so this may leave it out."
           ]
  end

  test "late: \"<Location> hasn't updated since <date>, so this may be out of date for it.\"" do
    a = loc("Location A")
    b = loc("Location B")
    intake!(a, @recent)
    intake!(b, @old)

    c = coverage([a, b])

    assert texts(c) == [
             "Location B hasn't updated since Dec 1, 2026, so this may be out of date for it."
           ]

    assert [%{kind: :late, mark: "▲"}] = Coverage.lines(c)
  end

  test "failing: \"Updates from <Location> are failing, so this leaves out anything since <time>.\"" do
    a = loc("Location A")
    c_loc = loc("Location C")
    intake!(a, @recent)
    intake!(c_loc, @old, ["malformed", "malformed", "malformed"])

    c = coverage([a, c_loc])

    # Failing, and not also late.
    assert texts(c) == [
             "Updates from Location C are failing, so this leaves out anything since Dec 1, 2026 12:00 UTC."
           ]

    assert [%{kind: :failing, mark: "✕"}] = Coverage.lines(c)

    # Two refusals after an accepted batch is not failing yet.
    d = loc("Location D")
    intake!(d, @recent, ["malformed", "malformed", "accepted"])
    assert texts(coverage([d])) == ["From all 1 locations."]
  end

  test "a broken link (no feed token hash) is failing" do
    a = loc("Location A", token_sha: nil)
    intake!(a, @recent)

    assert texts(coverage([a])) == [
             "Updates from Location A are failing, so this leaves out anything since Dec 1, 2026 14:50 UTC."
           ]
  end

  test "several of one kind: the counted form, with Show which" do
    a = loc("Location A")
    b = loc("Location B")
    intake!(a, @recent)
    intake!(b, @recent)
    limit!(a, "pages")
    limit!(b, "messages")

    [line] = Coverage.lines(coverage([a, b]))
    assert line.text == "2 locations have limits."
    assert line.text <> " Show which" == "2 locations have limits. Show which"
    assert line.show_which

    assert line.which == [
             "Location A limits pages, so this may leave it out.",
             "Location B limits messages, so this may leave it out."
           ]

    assert Coverage.line(coverage([a, b])) ==
             "ⓘ 2 locations have limits. (Location A limits pages, so this may leave it out. Location B limits messages, so this may leave it out.)"
  end

  test "limits, late and failing together: one line per kind" do
    a = loc("Location A")
    b = loc("Location B")
    c_loc = loc("Location C")
    intake!(a, @recent)
    limit!(a, "pages")
    intake!(b, @old)
    intake!(c_loc, @old, ["malformed", "malformed", "malformed"])

    assert Enum.map(Coverage.lines(coverage([a, b, c_loc])), & &1.kind) == [
             :limit,
             :late,
             :failing
           ]
  end

  test "paused curation adds the declared line" do
    a = loc("Location A")
    intake!(a, @recent)

    c = coverage([a], paused_since: ~U[2026-12-01 14:00:00.000000Z])

    assert texts(c) == [
             "From all 1 locations.",
             "Curation paused since Dec 1, 2026 14:00 UTC; new updates will appear when it resumes."
           ]
  end

  test "an unlinked location is not counted" do
    a = loc("Location A")
    gone = loc("Location Gone", status: "unlinked")
    intake!(a, @recent)

    assert texts(coverage([a, gone])) == ["From all 1 locations."]
  end
end
