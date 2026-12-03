defmodule Platform.Rollup.Status do
  @moduledoc """
  What the rollup screens show, computed from what each install already
  holds (ADR 0062, task 01a23287 stage 5). Two readers:

    * `locations/1`, on headquarters: one row per location the parent link
      answer names (linked, plus an unlinked record while the cloud still
      answers it), each in exactly one state: `:current`, `:limit`, `:late`,
      `:failing` or `:unlinked`. Late and failing come from
      `Platform.Rollup.Coverage`, so the Locations list and every coverage
      line agree.
    * `headquarters/1`, on a location: the link line, the last update to
      headquarters (current, late or failing, by the same 2 hour and
      3 refusals rules as headquarters uses), whether it is sending, and its
      active limits.

  Words are the visual direction canvas's (01a2328b node `md`); this module
  only decides states and figures. It never calls the curator or Burrow
  Cloud, and it never reads or returns a space name for a limit.
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{ChildLimit, Coverage, Curation, Entries, Ledger, Limits, Link, SentBatch}

  @late_after_s 2 * 60 * 60
  @failing_after 3

  @type row :: %{
          install_id: String.t(),
          name: String.t(),
          base_url: String.t() | nil,
          state: :current | :limit | :late | :failing | :unlinked,
          last_update_at: DateTime.t() | nil,
          since: DateTime.t() | nil,
          limits: non_neg_integer(),
          linked_by: String.t() | nil,
          linked_at: DateTime.t() | nil,
          unlinked_by: String.t() | nil,
          unlinked_at: DateTime.t() | nil
        }

  # ── Headquarters ────────────────────────────────────────────────────────

  @doc """
  Headquarters' view: `%{rows, linked, coverage, lapsed_at}`. `rows` are
  sorted by name; `linked` counts the linked locations; `coverage` is
  `Coverage.compute/1` over the same answer; `lapsed_at` is set when the
  parent answer's status is `lapsed`. Options: `:now`, `:state` (default
  `Link.state/0`), `:paused_since`.
  """
  @spec locations(keyword()) :: %{
          rows: [row()],
          linked: non_neg_integer(),
          coverage: Coverage.t(),
          lapsed_at: DateTime.t() | nil
        }
  def locations(opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    state = Keyword.get_lazy(opts, :state, &Link.state/0)

    {answer, children} =
      case state do
        {:parent, %{} = answer} -> {answer, List.wrap(answer["children"])}
        _ -> {%{}, []}
      end

    children = Enum.filter(children, &is_binary(&1["install_id"]))

    paused_since = Keyword.get_lazy(opts, :paused_since, &Curation.paused_since/0)

    coverage = Coverage.compute(now: now, locations: children, paused_since: paused_since)

    late = Map.new(coverage.late, fn {loc, since} -> {loc.install_id, since} end)
    failing = Map.new(coverage.failing, fn {loc, since} -> {loc.install_id, since} end)
    ids = Enum.map(children, & &1["install_id"])
    last = last_received(ids)
    limits = limit_counts(ids)

    rows =
      children
      |> Enum.map(fn child ->
        id = child["install_id"]
        limit_count = Map.get(limits, id, 0)

        {state, since} =
          cond do
            child["status"] != "linked" -> {:unlinked, nil}
            Map.has_key?(failing, id) -> {:failing, failing[id]}
            Map.has_key?(late, id) -> {:late, late[id]}
            limit_count > 0 -> {:limit, nil}
            true -> {:current, nil}
          end

        %{
          install_id: id,
          name: child["name"] || "A location",
          base_url: child["base_url"],
          state: state,
          last_update_at: Map.get(last, id),
          since: since,
          limits: limit_count,
          linked_by: child["linked_by"],
          linked_at: parse(child["linked_at"]),
          unlinked_by: child["unlinked_by"],
          unlinked_at: parse(child["unlinked_at"])
        }
      end)
      |> Enum.sort_by(&{&1.name, &1.install_id})

    %{
      rows: rows,
      linked: Enum.count(rows, &(&1.state != :unlinked)),
      coverage: coverage,
      lapsed_at: lapsed_at(answer, paused_since)
    }
  end

  # The date rollup updates stopped: when curation paused for the lapse, else
  # when this install applied the lapsed answer.
  defp lapsed_at(%{"status" => "lapsed"} = answer, paused_since) do
    case Curation.status() do
      %{paused_reason: "lapsed", paused_since: %DateTime{} = at} -> at
      _ -> paused_since || parse(answer["applied_at"]) || DateTime.utc_now()
    end
  end

  defp lapsed_at(_answer, _paused_since), do: nil

  defp last_received([]), do: %{}

  defp last_received(ids) do
    from(c in Platform.Rollup.Child,
      where: c.child_install_id in ^ids,
      select: {c.child_install_id, c.last_received_at}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp limit_counts([]), do: %{}

  defp limit_counts(ids) do
    from(l in ChildLimit,
      where: l.child_install_id in ^ids,
      group_by: l.child_install_id,
      select: {l.child_install_id, count(l.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "The locations of the parent answer, keyed by lower-cased install id."
  @spec location_names() :: %{String.t() => map()}
  def location_names, do: Entries.locations()

  # ── A location ──────────────────────────────────────────────────────────

  @doc """
  A location's view of its headquarters link, or nil unless this install is
  a location. Keys: `:status` (`"linked"` | `"unlinked"`), `:hq_name`,
  `:linked_by`, `:linked_at`, `:unlinked_by`, `:unlinked_at`,
  `:last_update_at` (the newest accepted push), `:update_state`
  (`:none` | `:current` | `:late` | `:failing`), `:failing_since`,
  `:sending?`, `:limits` (`[%{id, category, set_by, set_at}]`, never a
  space name). Options: `:now`, `:state`.
  """
  @spec headquarters(keyword()) :: map() | nil
  def headquarters(opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    case Keyword.get_lazy(opts, :state, &Link.state/0) do
      {:child, %{} = answer} -> child_view(answer, now)
      _ -> nil
    end
  end

  defp child_view(answer, now) do
    recent = recent_outcomes()
    last_ok = last_accepted_at()
    linked? = answer["status"] == "linked"

    failing? =
      length(recent) >= @failing_after and
        Enum.all?(Enum.take(recent, @failing_after), &(&1.outcome != "accepted"))

    update_state =
      cond do
        failing? -> :failing
        is_nil(last_ok) -> :none
        DateTime.diff(now, last_ok, :second) > @late_after_s -> :late
        true -> :current
      end

    failing_since =
      if failing?,
        do: last_ok || recent |> Enum.take(@failing_after) |> List.last() |> Map.get(:sent_at)

    %{
      status: answer["status"],
      hq_name: answer["counterpart_name"] || "Headquarters",
      linked_by: answer["linked_by"],
      linked_at: parse(answer["linked_at"]),
      unlinked_by: answer["unlinked_by"],
      unlinked_at: parse(answer["unlinked_at"]),
      last_update_at: last_ok,
      update_state: update_state,
      failing_since: failing_since,
      sending?:
        linked? and answer["token_held"] == true and
          not match?(%SentBatch{outcome: "not_sending"}, Ledger.latest()),
      limits: limit_rows()
    }
  end

  # The newest push attempts that reached a verdict, newest first.
  defp recent_outcomes do
    from(b in SentBatch,
      where: b.outcome != "not_sending",
      order_by: [desc: b.sent_at, desc: b.id],
      limit: @failing_after,
      select: %{outcome: b.outcome, sent_at: b.sent_at}
    )
    |> Repo.all()
  end

  defp last_accepted_at do
    from(b in SentBatch,
      where: b.outcome == "accepted",
      order_by: [desc: b.sent_at],
      limit: 1,
      select: b.sent_at
    )
    |> Repo.one()
  end

  defp limit_rows do
    limits = Limits.active()
    names = Map.new(Limits.header_entries(), &{{&1["category"], &1["target_id"]}, &1})

    Enum.map(limits, fn l ->
      entry = Map.get(names, {l.category, l.target_id}, %{})

      %{
        id: l.id,
        category: l.category,
        target_id: l.target_id,
        set_by: get_in(entry, ["set_by", "display_name"]),
        set_at: l.set_at
      }
    end)
  end

  @doc """
  The ledger rows "Received by headquarters" lists: accepted batches, newest
  first, with `:id`, `:sent_at`, `:item_count`.
  """
  @spec received(pos_integer()) :: [SentBatch.t()]
  def received(limit \\ 50) do
    limit |> Ledger.list() |> Enum.filter(&(&1.outcome == "accepted"))
  end

  # ── Formatting shared by both sides ─────────────────────────────────────

  @doc """
  "2 h ago", "2 days ago", "5 min ago", "just now": how long before `now`.
  """
  @spec ago(DateTime.t(), DateTime.t()) :: String.t()
  def ago(%DateTime{} = at, now \\ DateTime.utc_now()) do
    s = max(DateTime.diff(now, at, :second), 0)

    cond do
      s < 60 -> "just now"
      s < 3600 -> "#{div(s, 60)} min ago"
      s < 86_400 -> "#{div(s, 3600)} h ago"
      div(s, 86_400) == 1 -> "1 day ago"
      true -> "#{div(s, 86_400)} days ago"
    end
  end

  defp parse(%DateTime{} = dt), do: dt

  defp parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse(_), do: nil
end
