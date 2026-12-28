defmodule PlatformWeb.SettingsLive.Navigation do
  @moduledoc """
  Settings → Navigation (task 01a2522a stage 4): the screen where a person
  arranges their own navigation. `PlatformWeb.SettingsLive` routes the
  events here and draws the row and the sheet, so the page's surface budget
  holds (scripts/surface-budgets.txt).

  ## What it shows

  The sheet "Customize navigation", also opened by `?sheet=navigation`
  (`path/0`; the sidebar's and the More list's "Customize" lead there):

    * "Your phone's four": the person's first four, numbered 1 to 4. They
      are the bar at the bottom of the phone and the top group of the
      sidebar.
    * "More destinations": everything after the four, in the person's order.
    * "Hidden": what the person hid ("Restore") and every default-off item
      they have not turned on ("Show"; Games).

  Only what the person may see is listed: the lists come from
  `IconRail.navigation/2`, the same filtered list every navigation surface
  draws. Skills is a row of its own here. A stored key that has no item
  right now (a module that is off, a plugin that is not loaded) is not
  shown, and it is KEPT through every save, so it has its place and its
  hidden state when it comes back. Only "Reset to default" clears it.

  ## What it writes

  Every action is one `Platform.Navigation.change/3` for the signed-in
  person: the id is the session's (`:current_user_id`), never a value from
  the event. A move is relative ("before that item"), and is applied to the
  order stored at that moment with the person's row locked, so two windows
  that each move something both keep their move. Moving the fifth item up
  makes it one of the four; that is how any item, an extension's included,
  is promoted. Hiding is not a permission: the page still opens by its
  address and the command palette still lists it.

  Every control is a button with an accessible name ("Move Files up"). At
  the ends a move button is `aria-disabled` and its event does nothing; it
  is not `disabled`, because a disabled button drops keyboard focus and
  the focus must stay on the moved row's button. Only the arrow inside it
  is dimmed there, so the button's focus ring keeps its full strength.

  ## Focus after an action

  A patch that reorders the list moves the pressed button in the page, and
  a moved button loses focus (LiveView restores it for text inputs only).
  So each action names the button that should hold focus next
  (`:nav_focus`): the same move button after a move, the item's Restore or
  Show after Hide, its Hide after Restore or Show. The sheet renders one
  hidden marker with a fresh id per action, last in the sheet so the lists
  are already in their new order when it arrives, and its `phx-mounted`
  focuses that button. No hook and no stylesheet rule. Closing the sheet
  forgets it, so opening the sheet again does not pull focus.

  ## Inside the iPhone app

  The app's own bar can draw only Chat, Calendar and Inbox for now, so one
  line under the first heading says so. It carries `data-native-fallback`,
  which app.css hides everywhere except inside an app with the native bar
  that has not announced the wider catalog; a later app build that can draw
  every item hides it again without a change here.
  """
  use Phoenix.Component

  import PlatformWeb.Components.Sheet

  alias Phoenix.LiveView.JS
  alias Platform.Navigation
  alias PlatformWeb.Components.IconRail

  @path "/settings?sheet=navigation"
  @events ~w(open_navigation_sheet nav_move nav_hide nav_show nav_restore nav_reset)

  @doc "The address that opens the sheet."
  @spec path() :: String.t()
  def path, do: @path

  @doc "The events `handle_event/3` answers."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc """
  The three lists the sheet draws for a person: `:four`, `:rest` and
  `:hidden`. A hidden entry is `%{dest: destination, action: :restore |
  :show}`: `:show` for a default-off item, `:restore` for any other.
  """
  @spec lists(term(), term()) :: %{four: [map()], rest: [map()], hidden: [map()]}
  def lists(scope, user) do
    nav = IconRail.navigation(scope, user)
    drawn = MapSet.new(nav.four ++ nav.rest, & &1.key)
    hid = MapSet.new(nav.hidden, & &1.key)
    off = Enum.reject(nav.available, &(&1.key in drawn or &1.key in hid))

    hidden =
      Enum.map(nav.hidden ++ off, fn dest ->
        %{dest: dest, action: if(dest.key in Navigation.default_off(), do: :show, else: :restore)}
      end)

    %{four: nav.four, rest: nav.rest, hidden: hidden}
  end

  @doc "The Settings row's value: the labels of the person's four."
  @spec summary(term(), term()) :: String.t()
  def summary(scope, user),
    do: scope |> IconRail.tab_destinations(user) |> Enum.map_join(", ", & &1.label)

  @doc false
  def handle_event("open_navigation_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, :navigation)}

  def handle_event(event, params, socket) do
    scope = socket.assigns[:access_scope]
    visible = IconRail.navigable(scope)

    saved =
      with change when not is_nil(change) <-
             change(event, params, scope, socket.assigns[:current_user_record]),
           # The signed-in person's own id, from the session. Nothing in
           # `params` can name somebody else.
           {:ok, user} <- Navigation.change(socket.assigns[:current_user_id], visible, change) do
        user
      else
        _ -> nil
      end

    if saved do
      {:noreply,
       socket
       |> assign(:current_user_record, saved)
       |> assign(:nav_focus, next_focus(event, params))}
    else
      {:noreply, socket}
    end
  end

  # The button that holds focus after the action: `{dom id, a fresh number}`.
  defp next_focus("nav_move", %{"key" => key, "dir" => dir}), do: focus("nav-#{dir}-#{key}")
  defp next_focus("nav_hide", %{"key" => key}), do: focus({:after_hide, key})

  defp next_focus(event, %{"key" => key}) when event in ~w(nav_show nav_restore),
    do: focus("nav-hide-#{key}")

  defp next_focus(_event, _params), do: nil

  defp focus(target), do: {target, System.unique_integer([:positive])}

  defp change("nav_reset", _params, _scope, _user), do: :reset
  defp change("nav_hide", %{"key" => key}, _scope, _user) when is_binary(key), do: {:hide, key}
  defp change("nav_show", %{"key" => key}, _scope, _user) when is_binary(key), do: {:show, key}

  defp change("nav_restore", %{"key" => key}, _scope, _user) when is_binary(key),
    do: {:restore, key}

  # A move is told relative to the neighbour the person sees, so it means
  # the same thing applied to the stored order.
  defp change("nav_move", %{"key" => key, "dir" => dir}, scope, user) when is_binary(key) do
    %{four: four, rest: rest} = IconRail.navigation(scope, user)
    drawn = Enum.map(four ++ rest, &to_string(&1.key))
    index = Enum.find_index(drawn, &(&1 == key))

    cond do
      is_nil(index) ->
        nil

      dir == "up" and index > 0 ->
        {:move, key, {:before, Enum.at(drawn, index - 1)}}

      dir == "down" and index < length(drawn) - 1 ->
        case Enum.at(drawn, index + 2) do
          nil -> {:move, key, :last}
          following -> {:move, key, {:before, following}}
        end

      true ->
        nil
    end
  end

  defp change(_event, _params, _scope, _user), do: nil

  attr :access_scope, :any, default: nil
  attr :user, :any, default: nil
  attr :class, :string, required: true
  attr :value_class, :string, required: true

  @doc "The Settings row: \"Navigation\", with the person's four as its value."
  def row(assigns) do
    ~H"""
    <button
      type="button"
      phx-click="open_navigation_sheet"
      data-role="settings-navigation"
      class={@class}
    >
      <span class="shrink-0">Navigation</span>
      <span class="flex min-w-0 items-center gap-1">
        <span data-role="settings-navigation-value" class={@value_class}>
          {summary(@access_scope, @user)}
        </span>
        <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
      </span>
    </button>
    """
  end

  attr :open, :boolean, default: false
  attr :access_scope, :any, default: nil
  attr :user, :any, default: nil
  attr :focus, :any, default: nil, doc: "`:nav_focus`: the button to focus after an action"
  attr :title_class, :string, required: true

  @doc "The \"Customize navigation\" sheet."
  def panel(assigns) do
    lists = if assigns.open, do: lists(assigns.access_scope, assigns.user)

    assigns =
      assigns
      |> assign(:lists, lists)
      |> assign(:last_key, lists && (lists.four ++ lists.rest) |> List.last() |> key_of())
      |> assign(:first_key, lists && (lists.four ++ lists.rest) |> List.first() |> key_of())
      |> assign(:focus_id, lists && focus_id(assigns.focus, lists))

    ~H"""
    <.sheet
      id="settings-navigation-sheet"
      open={@open}
      placement={:bottom}
      on_close="close_settings_sheet"
      swipe_dismiss
      handle_close
    >
      <:title>Customize navigation</:title>
      <p class={@title_class} aria-hidden="true" data-role="nav-customize-title">
        Customize navigation
      </p>
      <div :if={@lists} class="px-[18px] pb-6" data-role="nav-customize">
        <h3 id="nav-four-heading" class={heading_class()}>Your phone's four</h3>
        <p class="pb-1 text-[13px] text-subtle" data-role="nav-four-helper">
          These four are the bar at the bottom of your phone and the top of your sidebar.
        </p>
        <%!-- Shown only inside an iPhone app build whose own bar cannot draw
             every item (app.css `[data-native-fallback]`). --%>
        <p class="pb-1 text-[13px] text-subtle" data-role="nav-app-note" data-native-fallback>
          In the iPhone app, the bar shows only Chat, Calendar and Inbox for now. The others are under More.
        </p>
        <ol aria-labelledby="nav-four-heading" class="divide-y divide-edge" data-role="nav-four">
          <.item
            :for={{dest, index} <- Enum.with_index(@lists.four, 1)}
            dest={dest}
            number={index}
            first?={key_of(dest) == @first_key}
            last?={key_of(dest) == @last_key}
          />
        </ol>

        <h3
          id="nav-rest-heading"
          class={["mt-3 border-t border-edge", heading_class()]}
          data-role="nav-rest-heading"
        >
          More destinations
        </h3>
        <ul aria-labelledby="nav-rest-heading" class="divide-y divide-edge" data-role="nav-rest">
          <.item
            :for={dest <- @lists.rest}
            dest={dest}
            first?={key_of(dest) == @first_key}
            last?={key_of(dest) == @last_key}
          />
        </ul>

        <h3 id="nav-hidden-heading" class={["mt-3", heading_class()]}>Hidden</h3>
        <p :if={@lists.hidden == []} class="py-2 text-[13px] text-subtle" data-role="nav-hidden-empty">
          Nothing is hidden.
        </p>
        <ul aria-labelledby="nav-hidden-heading" class="divide-y divide-edge" data-role="nav-hidden">
          <li
            :for={%{dest: dest, action: action} <- @lists.hidden}
            id={"nav-item-#{key_of(dest)}"}
            class={item_class()}
            data-role="nav-item"
            data-key={key_of(dest)}
          >
            <span class="min-w-0 flex-1 truncate text-subtle">{dest.label}</span>
            <button
              id={"nav-#{action}-#{key_of(dest)}"}
              type="button"
              phx-click={"nav_#{action}"}
              phx-value-key={key_of(dest)}
              aria-label={"#{action_word(action)} #{dest.label}"}
              data-role={"nav-#{action}"}
              class={[button_class(), "px-2 font-medium text-base-content"]}
            >
              {action_word(action)}
            </button>
          </li>
        </ul>

        <button
          type="button"
          phx-click="nav_reset"
          data-role="nav-reset"
          class={[button_class(), "mt-3 px-2 text-subtle lg:hover:text-base-content"]}
        >
          Reset to default
        </button>
        <%!-- Puts keyboard focus back on the button the action leaves the
             person at (moduledoc, "Focus after an action"). Last, so the
             lists above are already in their new order. --%>
        <span
          :if={@focus_id}
          id={"nav-focus-#{elem(@focus, 1)}"}
          hidden
          data-role="nav-focus"
          data-target={@focus_id}
          phx-mounted={JS.focus(to: ~s([id="#{@focus_id}"]))}
        >
        </span>
      </div>
    </.sheet>
    """
  end

  attr :dest, :map, required: true
  attr :number, :integer, default: nil
  attr :first?, :boolean, default: false
  attr :last?, :boolean, default: false

  defp item(assigns) do
    assigns = assign(assigns, :key, key_of(assigns.dest))

    ~H"""
    <li id={"nav-item-#{@key}"} class={item_class()} data-role="nav-item" data-key={@key}>
      <span :if={@number} class="w-4 shrink-0 tabular-nums" data-role="nav-number">{@number}</span>
      <span class="min-w-0 flex-1 truncate">{@dest.label}</span>
      <button
        id={"nav-up-#{@key}"}
        type="button"
        phx-click="nav_move"
        phx-value-key={@key}
        phx-value-dir="up"
        aria-label={"Move #{@dest.label} up"}
        aria-disabled={@first? && "true"}
        data-role="nav-up"
        class={[button_class(), move_class()]}
      >
        <span aria-hidden="true" class={@first? && end_class()}>↑</span>
      </button>
      <button
        id={"nav-down-#{@key}"}
        type="button"
        phx-click="nav_move"
        phx-value-key={@key}
        phx-value-dir="down"
        aria-label={"Move #{@dest.label} down"}
        aria-disabled={@last? && "true"}
        data-role="nav-down"
        class={[button_class(), move_class()]}
      >
        <span aria-hidden="true" class={@last? && end_class()}>↓</span>
      </button>
      <button
        id={"nav-hide-#{@key}"}
        type="button"
        phx-click="nav_hide"
        phx-value-key={@key}
        aria-label={"Hide #{@dest.label}"}
        data-role="nav-hide"
        class={[button_class(), "px-2 text-subtle lg:hover:text-base-content"]}
      >
        Hide
      </button>
    </li>
    """
  end

  defp focus_id(nil, _lists), do: nil
  defp focus_id({id, _n}, _lists) when is_binary(id), do: id

  # After Hide the item sits under Hidden with one button: Show or Restore.
  defp focus_id({{:after_hide, key}, _n}, lists) do
    case Enum.find(lists.hidden, &(key_of(&1.dest) == key)) do
      nil -> nil
      %{action: action} -> "nav-#{action}-#{key}"
    end
  end

  defp key_of(nil), do: nil
  defp key_of(dest), do: to_string(dest.key)

  defp action_word(:show), do: "Show"
  defp action_word(:restore), do: "Restore"

  defp heading_class,
    do: "pt-3 pb-1 text-xs font-semibold uppercase tracking-[.08em] text-subtle"

  defp item_class,
    do: "flex min-h-11 items-center gap-1 text-[15px] text-base-content"

  # 44px in both directions: the phone's touch target.
  defp button_class,
    do:
      "inline-flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-box text-[15px] focus-visible-ring"

  defp move_class, do: "text-subtle lg:hover:text-base-content"

  # At the two ends of the list only the arrow is dimmed. The button keeps
  # its full strength, because an opacity on the button fades its focus ring
  # with it (measured about 1.9:1 against the 3:1 minimum).
  defp end_class, do: "opacity-40"
end
