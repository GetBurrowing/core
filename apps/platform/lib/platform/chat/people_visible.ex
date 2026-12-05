defmodule Platform.Chat.PeopleVisible do
  @moduledoc """
  The one rule for which conversations a PERSON's surfaces may show (task
  01a246e2 stage 2).

  Before this module the rule was scattered: an allow-list of chat kinds
  (`Platform.Chat.chat_surface_kinds/0`), a metadata marker
  (`Platform.Chat.rail_visible?/1`) and several DENY-lists
  (`kind != "execution"`) that would have shown any kind added later. Every
  people-facing lister, counter, searcher and notifier now asks this module,
  and those two functions are one-line delegations to it.

  ## The rule

    * `kinds/0` - the conversations Chat renders as conversations:
      `channel`, `dm`, `group`.
    * `reachable_kinds/0` - `kinds/0` plus the kinds a person reaches
      somewhere other than the chat rail (`execution` task conversations,
      `meeting` / `guest_meeting` rooms, `system`). A surface that showed
      every kind but execution now asks for `reachable_kinds() -- ["execution"]`.
    * Any other kind is hidden from every people surface. Today that is
      `background`, the kind a runtime plugin mints for its own work
      (`Platform.Plugins.Spaces`). A kind added later is hidden too, until
      someone adds it here: an ALLOW-list, for the reason the rail badge
      gives (a new kind stays uncounted instead of leaking into a badge the
      reader cannot clear).
    * A space whose metadata carries a non-empty `"surface"` marker belongs
      to another surface (task 01a1eab6) and is hidden from the chat rail
      lists. `marker: false` skips that part for surfaces that already showed
      marked spaces (notifications, the subscribe set).

  `visible?/2` answers for one loaded space; `scope/2` is the same rule as a
  query filter over a named `space` binding. Both take `:kinds` (default
  `kinds/0`; anything outside `reachable_kinds/0` is dropped, so a caller
  cannot widen the rule to a hidden kind) and `:marker` (default `true`).

  ## Not a security boundary

  Hidden is a people-surface rule, NOT a security boundary. A runtime plugin
  runs with core's full authority and the namespace pre-scan only stops
  redefinition (ADR 0065). Nothing here filters what an AGENT seated in a
  background space can read through its own tools.
  """

  import Ecto.Query, warn: false

  @kinds ~w(channel dm group)
  @adjacent_kinds ~w(execution meeting guest_meeting system)

  @doc "The conversation kinds Chat renders: `#{Enum.join(@kinds, "`, `")}`."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  `kinds/0` plus the kinds people reach outside the chat rail
  (`#{Enum.join(@adjacent_kinds, "`, `")}`). Every other kind is hidden.
  """
  @spec reachable_kinds() :: [String.t()]
  def reachable_kinds, do: kinds() ++ @adjacent_kinds

  @doc """
  Whether a person's surface may show `space` (any map with `:kind` and
  `:metadata`). Options: `:kinds`, `:marker` (see the moduledoc).
  """
  @spec visible?(map(), keyword()) :: boolean()
  def visible?(space, opts \\ [])

  def visible?(%{kind: kind} = space, opts) do
    kind in allowed_kinds(opts) and (not Keyword.get(opts, :marker, true) or unmarked?(space))
  end

  def visible?(_space, _opts), do: false

  @doc """
  `query` narrowed to the spaces `visible?/2` accepts, over the named binding
  `opts[:binding]` (default `:space`). Options: `:kinds`, `:marker`.
  """
  @spec scope(Ecto.Queryable.t(), keyword()) :: Ecto.Query.t()
  def scope(query, opts \\ []) do
    binding = Keyword.get(opts, :binding, :space)
    kinds = allowed_kinds(opts)
    query = where(query, [{^binding, s}], s.kind in ^kinds)

    if Keyword.get(opts, :marker, true) do
      where(
        query,
        [{^binding, s}],
        fragment("coalesce(?->>'surface', '') = ''", s.metadata)
      )
    else
      query
    end
  end

  defp allowed_kinds(opts) do
    reachable = reachable_kinds()
    opts |> Keyword.get(:kinds, kinds()) |> Enum.filter(&(&1 in reachable))
  end

  # The surface marker (task 01a1eab6 stage 3): set and non-empty means the
  # space belongs to another surface. The value is never compared.
  defp unmarked?(%{metadata: %{"surface" => surface}})
       when not is_nil(surface) and surface != "",
       do: false

  defp unmarked?(_space), do: true
end
