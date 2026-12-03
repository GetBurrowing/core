defmodule Platform.Rollup.Coverage do
  @moduledoc """
  The coverage line: which locations a headquarters view drew on, and where
  a limit, a late update or a failure leaves a gap (ADR 0062, task 01a23287
  stage 4). Computed at headquarters from what it holds; no curator call.

  Inputs:

    * locations: the parent link answer's `children` with status `linked`
      (an unlinked location is not part of "all");
    * limits: `rollup_child_limits`, as each location declared them;
    * late: no batch for more than 2 hours (`@late_after_s`), counted from
      the last accepted batch, else from `linked_at`;
    * failing: the last 3 batches were all refused, or the link is broken
      (a linked location with no `feed_token_sha256`, which no push can
      match). A failing location is not also reported late;
    * paused: `Platform.Rollup.Curation.paused_since/0`.

  Wording, verbatim from the visual direction canvas (node `md`, "Coverage
  line wording"):

    * "From all <N> locations." when every location is current and nothing
      is limited (no mark);
    * ⓘ "<Location> limits <category>, so this may leave it out.";
    * ▲ "<Location> hasn't updated since <date>, so this may be out of date
      for it.";
    * ✕ "Updates from <Location> are failing, so this leaves out anything
      since <time>.";
    * several of one kind: one counted line, "2 locations have limits." with
      the stage 5 control "Show which" and the per-location sentences under
      `:which`.

  Not in the canvas, declared in stage 4's Design deviations:

    * the paused line, ⓘ "Curation paused since <time>; new updates will
      appear when it resumes.";
    * the counted forms for late and failing, "2 locations haven't updated
      recently." and "Updates from 2 locations are failing.";
    * a space limit's category reads "1 space" / "2 spaces" (a limited
      space is never named), and several categories of one location are
      joined ("messages and 1 space").
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{Child, ChildLimit, Curation, Entries}

  @late_after_s 2 * 60 * 60
  @failing_after 3

  @marks %{limit: "ⓘ", late: "▲", failing: "✕", paused: "ⓘ"}

  defstruct total: 0,
            locations: [],
            limited: [],
            late: [],
            failing: [],
            paused_since: nil

  @type location :: %{
          install_id: String.t(),
          name: String.t(),
          base_url: String.t() | nil
        }

  @type t :: %__MODULE__{
          total: non_neg_integer(),
          locations: [location()],
          limited: [{location(), [String.t()]}],
          late: [{location(), DateTime.t()}],
          failing: [{location(), DateTime.t()}],
          paused_since: DateTime.t() | nil
        }

  @type line :: %{
          kind: :all | :limit | :late | :failing | :paused,
          mark: String.t() | nil,
          text: String.t(),
          show_which: boolean(),
          which: [String.t()]
        }

  @doc "The sentence a mark stands beside, by kind."
  @spec marks() :: map()
  def marks, do: @marks

  @doc """
  Compute coverage now. Options: `:now`, `:locations` (a list of child maps,
  the link answer's shape; default the parent link answer's linked
  children), `:paused_since` (default `Curation.paused_since/0`).
  """
  @spec compute(keyword()) :: t()
  def compute(opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    children =
      Keyword.get_lazy(opts, :locations, fn -> Map.values(Entries.locations()) end)
      |> Enum.filter(&(&1["status"] == "linked" and is_binary(&1["install_id"])))
      |> Enum.sort_by(&{&1["name"] || "", &1["install_id"]})

    ids = Enum.map(children, & &1["install_id"])
    intake = intake_rows(ids)
    limits = limit_rows(ids)

    locations = Enum.map(children, &location/1)

    states =
      Enum.map(children, fn child ->
        loc = location(child)
        row = Map.get(intake, child["install_id"])
        {loc, child, row}
      end)

    failing =
      Enum.flat_map(states, fn {loc, child, row} ->
        case failing_since(child, row) do
          nil -> []
          since -> [{loc, since}]
        end
      end)

    failing_ids = MapSet.new(failing, fn {loc, _} -> loc.install_id end)

    late =
      Enum.flat_map(states, fn {loc, child, row} ->
        case {MapSet.member?(failing_ids, loc.install_id), late_since(child, row, now)} do
          {false, %DateTime{} = since} -> [{loc, since}]
          _ -> []
        end
      end)

    limited =
      Enum.flat_map(locations, fn loc ->
        case categories(Map.get(limits, loc.install_id, [])) do
          [] -> []
          categories -> [{loc, categories}]
        end
      end)

    %__MODULE__{
      total: length(locations),
      locations: locations,
      limited: limited,
      late: late,
      failing: failing,
      paused_since: Keyword.get_lazy(opts, :paused_since, &Curation.paused_since/0)
    }
  end

  @doc "The coverage lines, in reading order: limits, late, failing, paused."
  @spec lines(t()) :: [line()]
  def lines(%__MODULE__{} = c) do
    gaps =
      [
        kind_line(:limit, c.limited, &limit_sentence/1, &"#{&1} locations have limits."),
        kind_line(:late, c.late, &late_sentence/1, &"#{&1} locations haven't updated recently."),
        kind_line(
          :failing,
          c.failing,
          &failing_sentence/1,
          &"Updates from #{&1} locations are failing."
        )
      ]
      |> Enum.reject(&is_nil/1)

    head =
      if gaps == [],
        do: [line(:all, nil, "From all #{c.total} locations.", [])],
        else: gaps

    paused =
      case c.paused_since do
        %DateTime{} = at ->
          [
            line(
              :paused,
              @marks.paused,
              "Curation paused since #{time(at)}; new updates will appear when it resumes.",
              []
            )
          ]

        nil ->
          []
      end

    head ++ paused
  end

  @doc """
  The coverage line as text, for an agent's answer: each line with its mark,
  joined by a space. A counted line is followed by its per-location
  sentences in parentheses, since text has no "Show which" control.
  """
  @spec line(t()) :: String.t()
  def line(%__MODULE__{} = c) do
    c
    |> lines()
    |> Enum.map_join(" ", fn l ->
      text = if l.mark, do: l.mark <> " " <> l.text, else: l.text
      if l.show_which, do: text <> " (" <> Enum.join(l.which, " ") <> ")", else: text
    end)
  end

  @doc "The line structs as plain maps for a tool result."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = c) do
    %{
      locations: Enum.map(c.locations, &Map.take(&1, [:name, :base_url])),
      lines:
        Enum.map(lines(c), fn l ->
          %{kind: Atom.to_string(l.kind), mark: l.mark, text: l.text, which: l.which}
        end)
    }
  end

  # ── Sentences ───────────────────────────────────────────────────────────

  defp kind_line(_kind, [], _one, _many), do: nil

  defp kind_line(kind, [single], one, _many),
    do: line(kind, @marks[kind], one.(single), [])

  defp kind_line(kind, several, one, many),
    do: line(kind, @marks[kind], many.(length(several)), Enum.map(several, one))

  defp line(kind, mark, text, which) do
    %{kind: kind, mark: mark, text: text, show_which: which != [], which: which}
  end

  defp limit_sentence({loc, categories}),
    do: "#{loc.name} limits #{join(categories)}, so this may leave it out."

  defp late_sentence({loc, since}),
    do: "#{loc.name} hasn't updated since #{date(since)}, so this may be out of date for it."

  defp failing_sentence({loc, since}),
    do: "Updates from #{loc.name} are failing, so this leaves out anything since #{time(since)}."

  defp join([one]), do: one
  defp join(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  # Category limits by name, then the space count; never a space name.
  defp categories(limits) do
    named =
      for cat <- ~w(messages journal pages), Enum.any?(limits, &(&1.category == cat)), do: cat

    spaces = Enum.count(limits, &(&1.category == "space"))

    case spaces do
      0 -> named
      1 -> named ++ ["1 space"]
      n -> named ++ ["#{n} spaces"]
    end
  end

  # ── State ───────────────────────────────────────────────────────────────

  defp failing_since(child, row) do
    recent = (row && row.recent_outcomes) || []

    cond do
      not is_binary(child["feed_token_sha256"]) ->
        last_good(row) || parse(child["linked_at"]) || DateTime.utc_now()

      length(recent) >= @failing_after and
          Enum.all?(Enum.take(recent, @failing_after), &(&1["outcome"] != "accepted")) ->
        last_good(row) || first_refusal(recent) || parse(child["linked_at"])

      true ->
        nil
    end
  end

  defp late_since(child, row, now) do
    since = last_good(row) || parse(child["linked_at"])

    if since && DateTime.diff(now, since, :second) > @late_after_s, do: since
  end

  defp last_good(nil), do: nil
  defp last_good(%Child{last_received_at: at}), do: at

  defp first_refusal(recent) do
    recent |> List.last() |> then(&(&1 && parse(&1["at"])))
  end

  defp intake_rows([]), do: %{}

  defp intake_rows(ids) do
    from(c in Child, where: c.child_install_id in ^ids)
    |> Repo.all()
    |> Map.new(&{&1.child_install_id, &1})
  end

  defp limit_rows([]), do: %{}

  defp limit_rows(ids) do
    from(l in ChildLimit, where: l.child_install_id in ^ids)
    |> Repo.all()
    |> Enum.group_by(& &1.child_install_id)
  end

  defp location(child) do
    %{
      install_id: child["install_id"],
      name: child["name"] || "A location",
      base_url: child["base_url"]
    }
  end

  defp parse(%DateTime{} = dt), do: dt

  defp parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse(_), do: nil

  @doc "The date format of the coverage line, e.g. \"Dec 1, 2026\"."
  @spec date(DateTime.t()) :: String.t()
  def date(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y")

  @doc "The time format of the coverage line, e.g. \"Dec 1, 2026 14:05 UTC\"."
  @spec time(DateTime.t()) :: String.t()
  def time(%DateTime{} = dt), do: Calendar.strftime(dt, "%b %-d, %Y %H:%M UTC")
end
