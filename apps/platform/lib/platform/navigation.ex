defmodule Platform.Navigation do
  @moduledoc """
  A person's own order of the navigation: which destinations come first,
  which are hidden, and which default-off ones are turned on.

  ## What is stored

  One key, `"nav"`, in `users.preferences`:

      %{"order" => [keys], "hidden" => [keys], "shown" => [keys]}

  Every key is a string: `to_string/1` of a destination's key. A stored key
  is only ever compared with `to_string(destination.key)`; it is never turned
  into an atom, so nothing a person (or a since-removed module) stored can
  grow the atom table. Core names no extension here (ADR 0055): an
  extension registers its navigation item as it always did, and only that
  item's key is stored.

  Nothing lives in the browser (no localStorage, no cookie), so a person's
  order follows them to every device.

  ## The rule (`resolve/2`)

  `resolve/2` is pure: it takes the destinations the person may see RIGHT
  NOW and the stored value, and returns what every navigation surface draws.

    * Who may see a destination is decided before this module is called (the
      Scope filter, the module switch). A stored order never adds anything
      to that list.
    * A stored key with no destination in the list (a module switched off, a
      plugin removed, a page the person may no longer open) is skipped. It is
      not an error, nothing is logged, and reading never rewrites it away.
    * A destination that is not in the stored order comes after the stored
      ones, in the default's order. So a new destination appears for
      everybody, including a person who arranged their own order.
    * A key in `"hidden"` leaves every navigation list. Hiding is not a
      permission: the page still opens by its address.
    * A default-off destination (`default_off/0`) is drawn only when its key
      is in `"shown"`.
    * The first four of the result are the phone bar's tabs and the desktop
      sidebar's top group; the rest follows. With fewer than four
      destinations there are fewer tabs and no gap.

  ## Saving

  `put/2` and `change/3` write the `"nav"` key alone, with the person's row
  locked (`Platform.Accounts.update_nav_preference/2`), so two writes at the
  same moment are applied one after the other and neither is lost. A change
  (`{:move, ...}`, `{:hide, key}`, `{:show, key}`, `{:restore, key}`) is
  applied to the value STORED at that moment, not to what an open page
  happens to show: two windows that each move one item both keep their move.

  After a write the person's other open pages are told
  (`{:navigation_changed, user_id}` on their own `Platform.Access.Live`
  topic, the one every shell already listens on), and each re-reads the
  person's record, so the phone and the computer redraw without a reload.

  A whole-map write of `users.preferences` elsewhere
  (`Platform.Accounts.update_user_preference/3`, which reads the map and
  writes it back) can still overwrite a `"nav"` saved between its read and
  its write. That exists for every key in that column today and is not made
  wider here.
  """

  alias Platform.Accounts
  alias Platform.Accounts.User

  @key "nav"

  # The default, as ONE list: the order a person with nothing saved gets,
  # and the order a destination missing from a saved order is placed in.
  # `:extensions` is the slot every extension's item takes, in the order
  # the list handed to `resolve/2` has them (the registration order).
  # Games sits after Files here and is default-off (`@default_off`).
  @default_order [
    :chat,
    :calendar,
    :inbox,
    :tasks,
    :voice,
    :extensions,
    :email,
    :files,
    :games,
    :agents,
    :skills,
    :context,
    :locations,
    :changelog
  ]

  # Drawn only for a person who turned them on.
  @default_off [:games]

  @bar_size 4
  @max_entries 200
  @max_key_bytes 100
  @lists ~w(order hidden shown)

  @type nav :: %{String.t() => [String.t()]}
  @type change ::
          {:move, key :: term(), {:before, term()} | :last}
          | {:hide, term()}
          | {:show, term()}
          | {:restore, term()}
          | :reset

  @doc "The `users.preferences` key the navigation order is stored under."
  @spec key() :: String.t()
  def key, do: @key

  @doc "How many destinations the phone bar and the sidebar's top group hold."
  @spec bar_size() :: pos_integer()
  def bar_size, do: @bar_size

  @doc """
  The default order of core's destinations, without the extensions' slot.
  An extension's items sit after Voice (`resolve/2`).
  """
  @spec default_order() :: [atom()]
  def default_order, do: @default_order -- [:extensions]

  @doc "The default's first four: the bar and the top group with nothing saved."
  @spec default_four() :: [atom()]
  def default_four, do: Enum.take(default_order() -- @default_off, @bar_size)

  @doc "Destinations drawn only for a person who turned them on."
  @spec default_off() :: [atom()]
  def default_off, do: @default_off

  @doc """
  Is `key` a core destination this module places by name? Anything else in
  the list handed to `resolve/2` takes the extensions' slot.
  """
  @spec core_key?(term()) :: boolean()
  def core_key?(key), do: key in @default_order and key != :extensions

  @doc """
  The stored value for a person: a `%User{}`, a preferences map, the stored
  value itself, or nil. Always returns the three lists, each holding only
  well-formed keys; anything malformed reads as not stored.
  """
  @spec get(term()) :: nav()
  def get(%User{preferences: prefs}), do: get(prefs)
  def get(%{@key => stored}), do: normalize(stored)
  def get(%{"order" => _} = stored), do: normalize(stored)
  def get(%{"hidden" => _} = stored), do: normalize(stored)
  def get(%{"shown" => _} = stored), do: normalize(stored)
  def get(_), do: empty()

  @doc """
  Turn (what the person may see) and (what the person saved) into what the
  navigation draws. See the moduledoc for the rule.

  `visible` is the list of destination maps (each with a `:key`) the person
  may see, already filtered. `stored` is anything `get/1` accepts.

  Returns:

    * `:four` — the bar's tabs and the sidebar's top group, at most four
    * `:rest` — every other drawn destination, in order
    * `:hidden` — visible destinations the person hid, in order
    * `:available` — every visible destination in the person's order,
      whether drawn, hidden or default-off (what a customise screen lists)
  """
  @spec resolve([map()], term()) :: %{
          four: [map()],
          rest: [map()],
          hidden: [map()],
          available: [map()]
        }
  def resolve(visible, stored) when is_list(visible) do
    nav = get(stored)
    visible = Enum.uniq_by(visible, &to_string(&1.key))
    by_name = Map.new(visible, &{to_string(&1.key), &1})

    saved =
      nav["order"]
      |> Enum.uniq()
      |> Enum.flat_map(&List.wrap(Map.get(by_name, &1)))

    saved_names = MapSet.new(saved, &to_string(&1.key))

    unsaved =
      visible
      |> in_default_order()
      |> Enum.reject(&MapSet.member?(saved_names, to_string(&1.key)))

    available = saved ++ unsaved
    hidden_names = MapSet.new(nav["hidden"])
    shown_names = MapSet.new(nav["shown"])

    {hidden, kept} =
      Enum.split_with(available, &MapSet.member?(hidden_names, to_string(&1.key)))

    drawn =
      Enum.reject(kept, fn dest ->
        dest.key in @default_off and not MapSet.member?(shown_names, to_string(dest.key))
      end)

    {four, rest} = Enum.split(drawn, @bar_size)
    %{four: four, rest: rest, hidden: hidden, available: available}
  end

  @doc """
  Replace a person's stored value with `value` (validated: three optional
  lists of strings, at most #{@max_entries} entries each, each at most
  #{@max_key_bytes} bytes). Writes the one key under a row lock.

  Returns `{:ok, user}`, `{:error, :invalid}` with nothing written, or
  `{:error, :not_found}`.
  """
  @spec put(binary(), term()) :: {:ok, User.t()} | {:error, :invalid | :not_found}
  def put(user_id, value) do
    with {:ok, nav} <- validate(value) do
      user_id |> Accounts.update_nav_preference(fn _stored -> {:ok, nav} end) |> announce()
    end
  end

  @doc """
  Apply one change to the value stored for a person at this moment, with
  their row locked.

  `visible` is what the person may see now (as for `resolve/2`); a change
  works on their whole resolved order, so moving an item works for somebody
  who never saved anything.

    * `{:move, key, {:before, other_key}}` or `{:move, key, :last}`
    * `{:hide, key}` — the item leaves every navigation list
    * `{:show, key}` — undo a hide; turns a default-off item on
    * `{:restore, key}` — undo a hide and put the item at the end
    * `:reset` — back to the default; clears everything stored

  A stored key with no visible destination is kept where it was (after the
  key it followed), so a module that is off for a while keeps its place.
  Only `:reset` clears such keys.

  Returns `{:ok, user}`, `{:error, :invalid}` for a key that is not one of
  the person's visible destinations, or `{:error, :not_found}`.
  """
  @spec change(binary(), [map()], change()) ::
          {:ok, User.t()} | {:error, :invalid | :not_found}
  def change(user_id, visible, change) when is_list(visible) do
    user_id
    |> Accounts.update_nav_preference(fn stored -> apply_change(visible, stored, change) end)
    |> announce()
  end

  @doc """
  Tell a person's open pages that their stored navigation changed. `put/2`
  and `change/3` call this after a successful write; the shell's clause for
  the message re-reads the person's record.
  """
  @spec broadcast_changed(binary()) :: :ok
  def broadcast_changed(user_id) when is_binary(user_id) do
    Phoenix.PubSub.broadcast(
      Platform.PubSub,
      Platform.Access.Live.topic(user_id),
      {:navigation_changed, user_id}
    )
  end

  @doc """
  The pure half of `change/3`: the value to store after `change`, given the
  value stored now. `{:ok, nav}` or `{:error, :invalid}`.
  """
  @spec apply_change([map()], term(), change()) :: {:ok, nav()} | {:error, :invalid}
  def apply_change(_visible, _stored, :reset), do: {:ok, empty()}

  def apply_change(visible, stored, {:move, key, target}) do
    nav = get(stored)
    names = visible |> resolve(nav) |> Map.fetch!(:available) |> Enum.map(&to_string(&1.key))
    name = to_string(key)
    others = List.delete(names, name)

    position =
      case target do
        :last -> length(others)
        {:before, other} -> Enum.find_index(others, &(&1 == to_string(other)))
        _ -> nil
      end

    if name in names and is_integer(position) do
      moved = List.insert_at(others, position, name)
      capped(%{nav | "order" => weave_absent(moved, nav["order"])})
    else
      {:error, :invalid}
    end
  end

  def apply_change(visible, stored, {action, key}) when action in [:hide, :show] do
    nav = get(stored)
    name = to_string(key)

    case Enum.find(visible, &(to_string(&1.key) == name)) do
      nil ->
        {:error, :invalid}

      _dest when action == :hide ->
        capped(%{nav | "hidden" => add(nav["hidden"], name), "shown" => nav["shown"] -- [name]})

      dest ->
        shown = if dest.key in @default_off, do: add(nav["shown"], name), else: nav["shown"]
        capped(%{nav | "hidden" => nav["hidden"] -- [name], "shown" => shown})
    end
  end

  def apply_change(visible, stored, {:restore, key}) do
    with {:ok, nav} <- apply_change(visible, stored, {:show, key}) do
      apply_change(visible, nav, {:move, key, :last})
    end
  end

  def apply_change(_visible, _stored, _change), do: {:error, :invalid}

  # ── internals ────────────────────────────────────────────────────────────

  defp empty, do: %{"order" => [], "hidden" => [], "shown" => []}

  defp announce({:ok, %User{id: user_id}} = saved) do
    broadcast_changed(user_id)
    saved
  end

  defp announce(other), do: other

  defp add(list, name), do: if(name in list, do: list, else: list ++ [name])

  # A change never grows a list past what `validate/1` accepts.
  defp capped(nav), do: validate(nav)

  # Core's destinations in the default's order, with everything else (the
  # extensions' items) in the order given, at the default's slot for them.
  defp in_default_order(visible) do
    {core, extensions} = Enum.split_with(visible, &core_key?(&1.key))
    by_key = Map.new(core, &{&1.key, &1})

    Enum.flat_map(@default_order, fn
      :extensions -> extensions
      key -> List.wrap(Map.get(by_key, key))
    end)
  end

  # `stored_order`'s keys that are not in `names` (no visible destination
  # now) go back in, each right after the key it followed.
  defp weave_absent(names, stored_order) do
    known = MapSet.new(names)

    stored_order
    |> Enum.uniq()
    |> Enum.reduce({names, nil}, fn key, {acc, previous} ->
      if MapSet.member?(known, key) do
        {acc, key}
      else
        {insert_after(acc, previous, key), key}
      end
    end)
    |> elem(0)
  end

  defp insert_after(list, nil, key), do: [key | list]

  defp insert_after(list, anchor, key) do
    case Enum.find_index(list, &(&1 == anchor)) do
      nil -> list ++ [key]
      index -> List.insert_at(list, index + 1, key)
    end
  end

  # Reading is forgiving: a list that is not a list reads as empty, and an
  # entry that is not a well-formed key is dropped. Nothing is raised or
  # logged, because this runs on every render.
  defp normalize(%{} = stored) do
    Map.new(@lists, fn list ->
      entries =
        case Map.get(stored, list) do
          entries when is_list(entries) ->
            entries |> Enum.filter(&key?/1) |> Enum.take(@max_entries)

          _ ->
            []
        end

      {list, entries}
    end)
  end

  defp normalize(_), do: empty()

  # Writing is strict: the whole value is refused if any part is malformed.
  defp validate(%{} = value) do
    lists = Map.new(@lists, &{&1, Map.get(value, &1, [])})

    well_formed? =
      Enum.all?(Map.keys(value), &(&1 in @lists)) and
        Enum.all?(lists, fn {_list, entries} ->
          is_list(entries) and length(entries) <= @max_entries and Enum.all?(entries, &key?/1)
        end)

    if well_formed?,
      do: {:ok, Map.new(lists, fn {list, entries} -> {list, Enum.uniq(entries)} end)},
      else: {:error, :invalid}
  end

  defp validate(_), do: {:error, :invalid}

  defp key?(entry) do
    is_binary(entry) and entry != "" and byte_size(entry) <= @max_key_bytes and
      String.valid?(entry)
  end
end
