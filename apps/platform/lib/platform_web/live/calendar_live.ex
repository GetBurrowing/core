defmodule PlatformWeb.CalendarLive do
  use PlatformWeb, :live_view
  import Ecto.Query, only: [from: 2]
  import PlatformWeb.CalendarLive.Components

  alias Platform.Calendar, as: Events
  alias Platform.Calendar.{Authoring, Draft}
  alias PlatformWeb.CalendarLive.{Agenda, Editor, Mobile}
  alias PlatformWeb.MeetingLive.CalendarWindow
  alias PlatformWeb.MeetingLive.LiveInvites
  alias PlatformWeb.MeetingLive.MoveMeeting, as: MoveState
  alias PlatformWeb.TimeEntry

  # The phone window (canvas 01a2111c): two weeks back, six ahead, then
  # four weeks at a time as the agenda scrolls.
  @m_chunk 28
  @m_before 14
  @m_after 42
  @m_horizon 730

  @impl true
  def mount(_params, _session, socket) do
    zone = CalendarWindow.resolve_time_zone(get_connect_params(socket)["timezone"]) || "Etc/UTC"

    meetings_on = Platform.Access.module_access?(socket.assigns.access_scope, :meetings)

    # The viewer's projects, read once per connected mount: the meeting
    # subscriptions below and Meet now's project menu both use them.
    own_projects =
      if connected?(socket),
        do: Platform.Tasks.list_projects_for_user(socket.assigns.current_user_record),
        else: []

    if connected?(socket) do
      Events.subscribe(socket.assigns.access_scope)
      Draft.subscribe(socket.assigns.access_scope)

      Enum.each(own_projects, &Platform.Meetings.subscribe_to_project_meetings(&1.id))

      Process.send_after(self(), :calendar_tick, 60_000)
    end

    today = today(zone)

    {:ok,
     socket
     |> assign(:meet_now_projects, if(meetings_on, do: own_projects, else: []))
     |> assign(
       :meet_now_default_id,
       if(meetings_on and own_projects != [],
         do:
           Platform.Mobile.AppEntities.default_meeting_project_id(
             socket.assigns.current_user_record
           )
       )
     )
     |> assign(meet_now_failure: nil, meet_now_started: false, meet_now_filter: "")
     |> assign(:page_title, "Calendar")
     |> assign(:zone, zone)
     |> assign(:today, today)
     |> assign(:cursor, today)
     |> assign(:sel_day, today)
     |> assign(:mini_month, Date.beginning_of_month(today))
     |> assign(:calendars_shown, %{})
     |> assign(:meetings_on, meetings_on)
     |> assign(:view, "week")
     |> assign(
       :m_week_start,
       Agenda.week_start((get_connect_params(socket) || %{})["week_start"])
     )
     |> seed_mobile(today)
     |> assign(:selected, nil)
     |> assign(:calendar_day_selected, nil)
     |> assign(:calendar_day_open_seq, 0)
     |> assign(:past, nil)
     |> assign(:meeting_cancel_state, :idle)
     |> assign(:meeting_delete_state, :idle)
     |> MoveState.seed()
     |> assign(:projects, [])
     |> assign(feed_url: nil, feed_old: nil, feed_modal: false, feed_exists?: false)
     |> assign(ext_error: nil, ext_url: nil, ext_label: nil)
     |> assign(calendar_grants: [], agent_choices: [], agent_rows: [])
     |> assign(:grant_form, agent_grant_form(nil, nil))
     |> LiveInvites.seed()
     |> Editor.seed()
     |> seed_plan()}
  end

  @impl true
  def handle_params(params, _url, socket) do
    view = if params["view"] in ~w(week month), do: params["view"], else: "week"

    # `?date=` also puts the phone agenda (and its strip) on that day.
    socket =
      case Date.from_iso8601(params["date"] || "") do
        {:ok, date} ->
          socket
          |> put_day(date)
          |> assign(m_focus: date, m_today_visible: date == socket.assigns.today)
          |> m_ensure(date)

        _ ->
          socket
      end

    # Week and Month share one cursor: Month starts at the selected day's
    # month, Week returns to the selected day (prototype v4 app.js `ds.cv`).
    socket =
      cond do
        view == socket.assigns.view -> socket
        view == "month" -> put_cursor(socket, Date.beginning_of_month(socket.assigns.sel_day))
        true -> put_cursor(socket, socket.assigns.sel_day)
      end

    socket =
      socket
      |> assign(:view, view)
      |> assign(m_sheet: false, m_create: false)
      |> m_menu(false)
      |> reload()

    # `?select=<id>` opens that entry's details (the Inbox consent card's
    # "See it on the calendar" lands here with the hold's id).
    socket =
      case params["select"] do
        id when is_binary(id) and id != "" -> select_entry(socket, nil, id, nil)
        _ -> socket
      end

    # `?meeting=<id>`: a call record's own event (task 01a1b8a5 stage 4) —
    # the retired /meetings list's selection, a call room's way back, and a
    # Past events row. Re-resolved through the viewer scope; a meeting the
    # viewer cannot see opens plain Calendar, like a stale id.
    socket =
      case params["meeting"] do
        id when is_binary(id) and id != "" -> open_meeting_link(socket, id)
        _ -> socket
      end

    socket = assign_past(socket, params)

    # `?draft=<token>`: an agent's draft link (task 01a1b8a5 stage 3). It
    # opens the ONE editor on the draft for its owner only; anyone else, an
    # expired or a spent link gets a reason and nothing else.
    socket =
      case params["draft"] do
        token when is_binary(token) and token != "" -> open_draft_link(socket, token)
        _ -> socket
      end

    socket =
      cond do
        socket.assigns.live_action == :settings ->
          load_settings(socket, nil)

        # `?new=1`: the list pane's "+ New" on /calendar/booking. With
        # `date` and `start` (task 01a1986e) it opens on that day and time;
        # either one that does not parse falls back to today / 14:00.
        params["new"] == "1" ->
          socket
          |> new_event_at(new_day(params, socket), new_minute(params))
          |> Editor.put_call_project(params["project"])

        true ->
          socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("navigate_date", %{"direction" => direction} = params, socket) do
    sign = if direction == "previous", do: -1, else: 1
    %{view: view, cursor: cursor, sel_day: sel_day} = socket.assigns

    socket =
      cond do
        view == "month" ->
          put_cursor(socket, shift_month(cursor, sign))

        # The phone steps one day; the desktop steps a week and selects its
        # Monday (prototype v4 app.js `navStep`).
        params["step"] == "day" ->
          day = Date.add(sel_day, sign)
          socket |> assign(:sel_day, day) |> put_cursor(day)

        true ->
          next = Date.add(cursor, sign * 7)
          socket |> put_cursor(next) |> assign(:sel_day, Date.beginning_of_week(next))
      end

    {:noreply, reload(socket)}
  end

  # Past events (task 01a1b8a5 stage 4) is URL state (`?past=1`), so Close
  # patches it away and keeps the view and day the viewer was on.
  def handle_event("close_past", _, socket) do
    %{view: view, sel_day: day} = socket.assigns
    {:noreply, push_patch(socket, to: ~p"/calendar?#{%{view: view, date: Date.to_iso8601(day)}}")}
  end

  def handle_event("today", _, socket) do
    today = today(socket.assigns.zone)
    {:noreply, socket |> assign(:today, today) |> put_day(today) |> reload()}
  end

  def handle_event(
        "calendar_day_open",
        %{"key" => key, "date" => date, "placement" => placement},
        socket
      )
      when placement in ~w(week-desktop week-phone month-desktop month-phone agenda-phone day-phone) do
    socket = reload(socket)

    selected =
      Enum.find(all_day_entries(socket.assigns), fn entry ->
        entry.key == key and Date.to_iso8601(entry.day) == date
      end)

    seq = socket.assigns.calendar_day_open_seq + 1

    selected =
      if selected do
        selected
        |> Map.put(:trigger_id, day_chip_id(placement, selected.key, selected.day))
        |> Map.put(:open_seq, seq)
        |> Map.put(:placement, placement)
      end

    {:noreply, assign(socket, calendar_day_selected: selected, calendar_day_open_seq: seq)}
  end

  def handle_event("calendar_day_open", _, socket), do: {:noreply, socket}

  def handle_event("calendar_day_close", _, socket),
    do: {:noreply, assign(socket, :calendar_day_selected, nil)}

  # A phone day-strip tap: the single-day column follows, the week stays.
  def handle_event("select_day", %{"date" => value}, socket) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:noreply, socket |> put_day(date) |> reload()}
      _ -> {:noreply, socket}
    end
  end

  # A mini-month day or a month cell: open that day's week.
  def handle_event("goday", %{"date" => value}, socket) do
    case Date.from_iso8601(value) do
      {:ok, date} ->
        socket = put_day(socket, date)

        if socket.assigns.view == "month",
          do: {:noreply, push_patch(socket, to: ~p"/calendar?#{%{view: "week"}}")},
          else: {:noreply, reload(socket)}

      _ ->
        {:noreply, socket}
    end
  end

  # ── phone: agenda, Day view, week strip, month, sheets (canvas 01a2111c) ─

  def handle_event("m_view", %{"view" => view}, socket) when view in ~w(agenda day) do
    socket = m_menu(socket, false)

    %{m_view: was, m_today_visible: today_visible, m_focus: focus, today: today} =
      socket.assigns

    cond do
      view == was ->
        {:noreply, socket}

      # Day opens on today while today is on screen, else on the day the
      # agenda was reading.
      view == "day" ->
        day = if today_visible, do: today, else: focus

        {:noreply, socket |> assign(:m_view, "day") |> put_day(day) |> m_ensure(day) |> reload()}

      true ->
        day = socket.assigns.sel_day

        {:noreply,
         socket
         |> assign(m_view: "agenda", m_focus: day, m_today_visible: day == today)
         |> m_ensure(day)
         |> reload()
         |> push_event("m-agenda-scroll", %{date: Date.to_iso8601(day)})}
    end
  end

  # A strip day, a month cell: the agenda jumps there; Day view shows it.
  def handle_event("m_pick", %{"date" => value}, socket) do
    case Date.from_iso8601(value) do
      {:ok, date} -> {:noreply, socket |> assign(:m_month_open, false) |> m_go(date)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("m_today", _, socket) do
    today = today(socket.assigns.zone)
    {:noreply, socket |> assign(:today, today) |> m_go(today)}
  end

  # Day view's ‹ › and its sideways swipe.
  def handle_event("m_step", %{"direction" => direction}, socket) do
    sign = if direction == "previous", do: -1, else: 1
    {:noreply, m_go(socket, Date.add(socket.assigns.sel_day, sign))}
  end

  # A swipe on the week strip moves a week, in either view.
  def handle_event("m_strip_step", %{"direction" => direction}, socket) do
    sign = if direction == "previous", do: -7, else: 7

    anchor =
      if socket.assigns.m_view == "day",
        do: socket.assigns.sel_day,
        else: Agenda.week_first(socket.assigns.m_focus, socket.assigns.m_week_start)

    {:noreply, m_go(socket, Date.add(anchor, sign))}
  end

  # The agenda hook: the day at the top of the list and whether today is
  # on screen. The strip follows the first; the Today button the second.
  def handle_event("m_agenda_focus", %{"date" => value} = params, socket) do
    case Date.from_iso8601(to_string(value)) do
      {:ok, date} ->
        {:noreply,
         socket
         |> assign(m_focus: date, m_today_visible: params["today_visible"] == true)
         |> m_assign_busy()}

      _ ->
        {:noreply, socket}
    end
  end

  # Scrolled near either end: at least four more weeks that way, and on
  # through any empty stretch to the next event (up to two years), so the
  # list always grows and the agenda never dead-ends on an empty run.
  def handle_event("m_agenda_more", %{"direction" => direction}, socket)
      when direction in ~w(earlier later) do
    {:reply, %{}, socket |> m_extend(direction) |> m_load() |> m_recheck_day_selected()}
  end

  def handle_event("m_month_toggle", _, socket) do
    %{m_month_open: open, m_view: view, sel_day: sel_day, m_focus: focus} = socket.assigns
    anchor = if view == "day", do: sel_day, else: focus

    {:noreply,
     socket
     |> assign(m_month_open: !open, m_month: Date.beginning_of_month(anchor))
     |> m_assign_month_busy()}
  end

  def handle_event("m_month_nav", %{"direction" => direction}, socket) do
    sign = if direction == "previous", do: -1, else: 1

    {:noreply,
     socket
     |> assign(:m_month, shift_month(socket.assigns.m_month, sign))
     |> m_assign_month_busy()}
  end

  # The "Calendar ▾" title menu in the phone top bar: the calendar pages
  # (Booking links, Settings, Past events) and, when row 1 has no room for
  # it, Agenda | Day.
  def handle_event("m_menu_toggle", _, socket),
    do: {:noreply, m_menu(socket, !socket.assigns.m_menu)}

  def handle_event("m_menu_close", _, socket), do: {:noreply, m_menu(socket, false)}

  def handle_event("m_sheet_open", _, socket), do: {:noreply, assign(socket, :m_sheet, true)}
  def handle_event("m_sheet_close", _, socket), do: {:noreply, assign(socket, :m_sheet, false)}
  def handle_event("m_create_open", _, socket), do: {:noreply, assign(socket, :m_create, true)}
  def handle_event("m_create_close", _, socket), do: {:noreply, assign(socket, :m_create, false)}

  def handle_event("mini_month", %{"direction" => direction}, socket) do
    sign = if direction == "previous", do: -1, else: 1
    {:noreply, assign(socket, :mini_month, shift_month(socket.assigns.mini_month, sign))}
  end

  def handle_event("toggle_calendar", %{"key" => key}, socket) do
    shown = socket.assigns.calendars_shown

    {:noreply,
     socket
     |> assign(:calendars_shown, Map.put(shown, key, not shown?(shown, key)))
     |> m_reopen_ends()
     |> reload()}
  end

  def handle_event("new_at", %{"date" => date, "minute" => minute}, socket) do
    with {:ok, date} <- Date.from_iso8601(date),
         {minute, ""} when minute in 0..1439 <- Integer.parse(minute) do
      {:noreply, new_event_at(socket, date, minute)}
    else
      _ -> {:noreply, socket}
    end
  end

  # ── Scheduling language (v7 `#quick-plan`, task 01a1b8a5 stage 3) ─────
  #
  # The owner's words go, unparsed, to a calendar agent they granted
  # `create`, as a message in their DM with it (`Draft.ask/4`, through
  # `Chat.post_to_agent_dm/4`). The agent's replies arrive on that DM's
  # topic and are shown here; its `calendar_draft` call arrives on the
  # owner's draft topic and offers Review draft, which opens the ONE editor.
  # An agent that is not connected gets nothing, and + New still works.
  def handle_event("plan_change", %{"plan" => params}, socket) do
    plan = socket.assigns.plan

    agent_id =
      if Enum.any?(plan.agents, &(&1.id == params["agent_id"])),
        do: params["agent_id"],
        else: plan.agent_id

    {:noreply,
     assign(socket, :plan, %{
       plan
       | text: to_string(params["text"] || plan.text),
         agent_id: agent_id
     })}
  end

  def handle_event("plan_change", _params, socket), do: {:noreply, socket}

  def handle_event("plan_submit", %{"plan" => params}, socket) do
    {:noreply, socket} = handle_event("plan_change", %{"plan" => params}, socket)
    plan = %{socket.assigns.plan | agents: draft_agents(socket)}

    result =
      if plan.status in [:waiting, :slow],
        do: {:error, :busy},
        else:
          Draft.ask(socket.assigns.access_scope, plan.agent_id, plan.text,
            time_zone: socket.assigns.zone,
            today: today(socket.assigns.zone)
          )

    case result do
      {:ok, %{space: space, message: message, request_key: key}} ->
        if is_nil(plan.space) or plan.space.id != space.id,
          do: Platform.Chat.PubSub.subscribe(space.id)

        Process.send_after(self(), {:plan_slow, key}, 90_000)

        {:noreply,
         assign(socket, :plan, %{
           plan
           | status: :waiting,
             space: space,
             request_key: key,
             sent_at: message.inserted_at,
             replies: [],
             draft: nil,
             error: nil
         })}

      {:error, :busy} ->
        {:noreply, socket}

      {:error, :blank} ->
        {:noreply,
         assign(socket, :plan, %{
           plan
           | status: :failed,
             error: "Describe what you want to schedule first."
         })}

      {:error, :unavailable} ->
        {:noreply, assign(socket, :plan, %{plan | status: :unavailable, error: nil})}

      {:error, _} ->
        {:noreply, assign(socket, :plan, %{plan | status: :failed, error: nil})}
    end
  end

  def handle_event("plan_submit", _params, socket), do: {:noreply, socket}

  def handle_event("plan_reset", _params, socket) do
    plan = socket.assigns.plan
    {:noreply, assign(socket, :plan, %{fresh_plan(draft_agents(socket)) | space: plan.space})}
  end

  def handle_event("plan_open_draft", _params, socket) do
    case socket.assigns.plan.draft do
      %{id: id} ->
        case Draft.get(socket.assigns.access_scope, id) do
          {:ok, draft} -> {:noreply, open_agent_draft(socket, draft)}
          {:error, reason} -> {:noreply, put_flash(socket, :error, draft_refusal(reason))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  # An answer to one of the agent's attendee questions inside the editor.
  def handle_event("draft_resolve", params, socket), do: Editor.resolve(socket, params)

  # ── Calendar settings: agents (v4 `Agents with calendar access`) ────────

  def handle_event("choose_grant_agent", %{"grant" => %{"agent_id" => id}}, socket) do
    grants = Map.get(socket.assigns, :calendar_grants, [])

    {:noreply,
     assign(socket, :grant_form, agent_grant_form(Enum.find(grants, &(&1.agent_id == id)), id))}
  end

  def handle_event("grant_agent", %{"grant" => attrs}, socket) do
    case Platform.Calendar.AgentAccess.grant(owner_scope(socket), attrs["agent_id"], attrs) do
      {:ok, grant} ->
        {:noreply,
         socket
         |> load_settings(grant.agent_id)
         |> put_flash(:info, "#{agent_name(socket, grant.agent_id)}’s calendar access saved")}

      _ ->
        {:noreply, put_flash(socket, :error, "Couldn't save agent access.")}
    end
  end

  # Revoking also removes any hold the agent is still waiting on (PR #51
  # AgentAccess.revoke/2).
  def handle_event("revoke_agent", %{"id" => id}, socket) do
    case Platform.Calendar.AgentAccess.revoke(owner_scope(socket), id) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_settings(id)
         |> reload()
         |> put_flash(:info, "#{agent_name(socket, id)}’s calendar access revoked")}

      _ ->
        {:noreply, put_flash(socket, :error, "Couldn't revoke agent access.")}
    end
  end

  # "Grant again" restores the grant's own permissions (revoke keeps them).
  def handle_event("grant_again", %{"id" => id}, socket) do
    grant = Enum.find(socket.assigns.calendar_grants, &(&1.agent_id == id))

    attrs =
      case grant do
        nil -> %{read: true}
        g -> Map.take(g, ~w(read read_private create move preapprove)a)
      end

    attrs = if Enum.any?(Map.values(attrs)), do: attrs, else: %{read: true}

    case Platform.Calendar.AgentAccess.grant(owner_scope(socket), id, attrs) do
      {:ok, _} ->
        {:noreply,
         socket
         |> load_settings(id)
         |> put_flash(:info, "#{agent_name(socket, id)} can read your calendar again")}

      _ ->
        {:noreply, put_flash(socket, :error, "Couldn't grant agent access.")}
    end
  end

  # "+ New" / "+ New event": the editor preset to 14:00 (prototype v4
  # app.js `ds.newEv`), on the phone's selected day when one is passed.
  def handle_event("new", params, socket) do
    day =
      case Date.from_iso8601(params["date"] || "") do
        {:ok, date} -> date
        _ -> socket.assigns.today
      end

    {:noreply, socket |> assign(:m_create, false) |> new_event_at(day, 14 * 60)}
  end

  def handle_event("new_event", _, socket),
    do: {:noreply, new_event_at(socket, socket.assigns.today, 14 * 60)}

  # Meet now: an instant room through the one instant-room create path
  # (`MeetingLive.create_instant_room/3`). A plain press lands in the
  # viewer's default project; the button's menu and the failure line's Try
  # again send `project_id`, which is checked here against the viewer's own
  # projects, read fresh: a client can send any id. No calendar event is
  # written here and nothing goes to an external calendar. A viewer without
  # the meetings module, with no project, or naming a project that is not
  # theirs gets a flash and no room. A room that could not be created draws
  # the failure line naming its project (`:meet_now_failure`), whose Try
  # again retries in that same project.
  #
  # Once a room is made the page is on its way into it: a second press
  # already in flight is dropped, so one press is one room.
  def handle_event("meet_now", _params, %{assigns: %{meet_now_started: true}} = socket),
    do: {:noreply, socket}

  def handle_event("meet_now", params, socket) do
    if socket.assigns.meetings_on do
      user = socket.assigns.current_user_record

      case meet_now_project_id(user, params) do
        {:ok, project_id} ->
          socket = assign(socket, :m_create, false)

          case PlatformWeb.MeetingLive.create_instant_room(
                 user.id,
                 Platform.Mobile.AppEntities.meet_now_name(DateTime.utc_now()),
                 project_id
               ) do
            {:ok, meeting} ->
              {:noreply,
               socket
               |> assign(meet_now_started: true, meet_now_failure: nil)
               |> PlatformWeb.MeetingLive.enter_instant_room(meeting)}

            {:error, _reason} ->
              {:noreply, meet_now_failed(socket, project_id)}
          end

        {:error, :no_project} ->
          {:noreply, put_flash(socket, :error, "Create a project before starting a meeting.")}

        {:error, :not_your_project} ->
          {:noreply, put_flash(socket, :error, "You can't start a meeting in that project.")}
      end
    else
      {:noreply, put_flash(socket, :error, "You don't have access to meetings.")}
    end
  end

  def handle_event("meet_now_dismiss", _params, socket),
    do: {:noreply, assign(socket, :meet_now_failure, nil)}

  # The project list's filter, shown above 8 projects: a case-insensitive
  # substring of the project name. Enter in the field submits nothing.
  def handle_event("meet_now_filter", params, socket) do
    query =
      case params do
        %{"q" => q} when is_binary(q) -> String.slice(q, 0, 200)
        _ -> socket.assigns.meet_now_filter
      end

    {:noreply, assign(socket, :meet_now_filter, query)}
  end

  # A range dragged on the week grid (calendar_selection.js): the editor
  # opens on it and NOTHING is saved; Create event is the only write. The
  # hook sends local minutes in the viewer's zone on one day; anything out
  # of range, reversed or empty is normalized or refused here as well.
  def handle_event("select_range", %{"date" => date} = params, socket) do
    with {:ok, date} <- Date.from_iso8601(to_string(date)),
         {a, ""} <- Integer.parse(to_string(params["start"])),
         {b, ""} <- Integer.parse(to_string(params["end"])),
         {start, finish} <- normalize_range(a, b) do
      {:noreply, socket |> Editor.open_new(date, start, finish)}
    else
      _ -> {:noreply, socket}
    end
  end

  # Details (app.js `renderDetails`): a chip opens its entry; `start` picks
  # the occurrence of a recurring event.
  def handle_event("select", %{"id" => id, "kind" => kind} = params, socket)
      when kind in ~w(event meeting external) do
    # The invite control is scoped to ONE meeting: a half-typed query must
    # not carry over to another entry (MeetingLive's `select_meeting`).
    socket =
      socket
      |> LiveInvites.seed()
      |> assign(:meeting_cancel_state, :idle)
      |> assign(:meeting_delete_state, :idle)
      |> select_entry(kind, id, params["start"])

    if socket.assigns.selected,
      do: {:noreply, socket},
      else: {:noreply, put_flash(socket, :error, "Event is no longer available.")}
  end

  def handle_event("select", _, socket), do: {:noreply, socket}

  def handle_event("close_details", _, socket), do: {:noreply, close_details(socket)}

  # Escape closes the editor first, then the details (app.js keydown). This
  # is the ONE Escape binding: the editor's X, Cancel and backdrop push
  # `close_editor`, and nothing else listens for Escape, so a keypress
  # closes exactly one layer.
  # The phone sheets and menu close first: they sit over everything else.
  # The Move dialog sits over everything, details included (task 01a23c2b
  # stage 3), so it closes first.
  def handle_event("escape", _, %{assigns: %{meeting_move: %{state: state}}} = socket)
      when state in [:open, :error],
      do: {:noreply, MoveState.close(socket)}

  def handle_event("escape", _, %{assigns: %{m_menu: true}} = socket),
    do: {:noreply, m_menu(socket, false)}

  def handle_event("escape", _, %{assigns: %{m_month_open: true}} = socket),
    do: {:noreply, assign(socket, :m_month_open, false)}

  def handle_event("escape", _, %{assigns: %{m_sheet: true}} = socket),
    do: {:noreply, assign(socket, :m_sheet, false)}

  def handle_event("escape", _, %{assigns: %{m_create: true}} = socket),
    do: {:noreply, assign(socket, :m_create, false)}

  def handle_event("escape", _, %{assigns: %{calendar_day_selected: selected}} = socket)
      when not is_nil(selected),
      do: {:noreply, assign(socket, :calendar_day_selected, nil)}

  def handle_event("escape", _, %{assigns: %{editor: %{}}} = socket),
    do: {:noreply, Editor.seed(socket)}

  # Escape while the Cancel meeting inset is open collapses the inset only,
  # not the details (task 01a19e7f stage 4).
  def handle_event("escape", _, %{assigns: %{meeting_cancel_state: state}} = socket)
      when state in [:confirming, :error],
      do: {:noreply, assign(socket, :meeting_cancel_state, :idle)}

  # Same for the Delete inset (task 01a1b281 stage 4).
  def handle_event("escape", _, %{assigns: %{meeting_delete_state: state}} = socket)
      when state in [:confirming, :error],
      do: {:noreply, assign(socket, :meeting_delete_state, :idle)}

  def handle_event("escape", _, socket), do: {:noreply, close_details(socket)}

  def handle_event("close_editor", _, socket), do: {:noreply, Editor.seed(socket)}

  # ── Live invites in the meeting details (task 01a19e7b stage 2) ─────────
  #
  # The same handlers as MeetingLive's detail panel, shared through
  # `LiveInvites`. The meeting is never a client value: it is the entry the
  # open details were built from, out of the viewer-scoped `visible_entries`
  # (already filtered by `:meetings_on`), so a forged event with nothing
  # selected raises and writes nothing. No host gate is added or removed:
  # MeetingLive applies none either.
  #
  # After a write the details rebuild from `meeting_invites` so this socket
  # shows the new row at once. `Meetings.invite_*` broadcast nothing, so
  # another open window catches up only on its 60s `:calendar_tick` reload.
  def handle_event("meeting_invite_add_people", _params, socket) do
    _meeting = selected_meeting!(socket)
    {:noreply, LiveInvites.open(socket)}
  end

  def handle_event("meeting_invite_search", %{"value" => query}, socket),
    do: {:noreply, LiveInvites.search(socket, selected_meeting!(socket), query)}

  def handle_event("meeting_invite_commit", %{"value" => value}, socket) do
    meeting = selected_meeting!(socket)

    case LiveInvites.commit(socket, meeting, value, socket.assigns.current_user_record.id) do
      {:staged, socket} -> {:reply, %{staged: true}, refresh_selected(socket)}
      {:noop, socket} -> {:noreply, socket}
    end
  end

  def handle_event("meeting_invite_stage", %{"kind" => _} = params, socket) do
    meeting = selected_meeting!(socket)
    inviter_id = socket.assigns.current_user_record.id

    {:noreply, socket |> LiveInvites.stage(meeting, params, inviter_id) |> refresh_selected()}
  end

  # ── Cancel meeting in the details (task 01a19e7f stage 4) ────────────────
  #
  # `PlatformWeb.Components.Meetings.CancelMeeting`'s events, as on
  # /meetings. The meeting is never a client value: it is the entry the open
  # details were built from (`selected.entry.meeting`, out of the
  # viewer-scoped `visible_entries`), whatever the payload says. The rule is
  # enforced again by `Meetings.cancel_meeting_for_user/2`.
  def handle_event("cancel_meeting_open", _params, socket) do
    case socket.assigns.selected do
      %{kind: "meeting", can_cancel: true} ->
        {:noreply, assign(socket, :meeting_cancel_state, :confirming)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel_meeting_keep", _params, socket) do
    case socket.assigns.meeting_cancel_state do
      :working -> {:noreply, socket}
      _ -> {:noreply, assign(socket, :meeting_cancel_state, :idle)}
    end
  end

  def handle_event("cancel_meeting_confirm", _params, socket) do
    case {socket.assigns.selected, socket.assigns.meeting_cancel_state} do
      {_selected, :working} ->
        {:noreply, socket}

      {%{kind: "meeting", entry: %{meeting: %{id: id}}}, _state} ->
        viewer = socket.assigns.current_user_record

        {:noreply,
         socket
         |> assign(:meeting_cancel_state, :working)
         |> start_async(:cancel_meeting, fn ->
           Platform.Meetings.cancel_meeting_for_user(id, viewer)
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  # ── Move to another project in the details (task 01a23c2b stage 3) ──────
  #
  # `PlatformWeb.Components.Meetings.MoveMeeting`'s events, as on /meetings.
  # The meeting is the one the open details were built from (synced into
  # `:meeting_move`), never a client value; `move_meeting` goes straight to
  # `Meetings.move_meeting_for_user/3`, which re-checks everything.
  def handle_event("move_meeting_open", _params, socket),
    do: {:noreply, MoveState.open(socket)}

  def handle_event("move_meeting_pick", params, socket),
    do: {:noreply, MoveState.pick(socket, params["project_id"])}

  def handle_event("move_meeting_close", _params, socket),
    do: {:noreply, MoveState.close(socket)}

  def handle_event("move_meeting", params, socket) do
    {:noreply, MoveState.submit(socket, params["project_id"], socket.assigns.current_user_record)}
  end

  # ── Delete meeting in the details (task 01a1b281 stage 4) ────────────────
  #
  # `PlatformWeb.Components.Meetings.DeleteMeeting`'s events, under the
  # cancel row's rule: the meeting is the entry the open details were built
  # from, never a payload value, and `Meetings.delete_meeting_for_user/2`
  # reloads it through the viewer scope and re-checks the rule.
  def handle_event("delete_meeting_open", _params, socket) do
    case socket.assigns.selected do
      %{kind: "meeting", can_delete: true} ->
        {:noreply, assign(socket, :meeting_delete_state, :confirming)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("delete_meeting_keep", _params, socket) do
    case socket.assigns.meeting_delete_state do
      :working -> {:noreply, socket}
      _ -> {:noreply, assign(socket, :meeting_delete_state, :idle)}
    end
  end

  def handle_event("delete_meeting_confirm", _params, socket) do
    case {socket.assigns.selected, socket.assigns.meeting_delete_state} do
      {_selected, :working} ->
        {:noreply, socket}

      {%{kind: "meeting", can_delete: true, entry: %{meeting: %{id: id}}}, _state} ->
        viewer = socket.assigns.current_user_record

        {:noreply,
         socket
         |> assign(:meeting_delete_state, :working)
         |> start_async(:delete_meeting, fn ->
           Platform.Meetings.delete_meeting_for_user(id, viewer)
         end)}

      _ ->
        {:noreply, socket}
    end
  end

  # ── Edit on a meeting's details (task 01a1b281 stage 3, absorbed) ────────
  #
  # Opens the ONE Calendar editor (task 01a1b8a5 stage 2) on the entry the
  # open details were built from, never a payload id. `Authoring.load_draft/2`
  # loads it through the viewer scope with `Meetings.can_edit_meeting?/3`,
  # and the editor re-checks that on every later event.
  def handle_event("meeting_edit_open", _params, socket) do
    case socket.assigns.selected do
      %{kind: "meeting", entry: %{meeting: %{id: id}}} ->
        {_, socket} = Editor.open_existing(socket, {:meeting, id})
        {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  # The editor's staged-people events: the same names and the same
  # `InviteeStaging` as the /meetings Edit meeting form.
  def handle_event("meeting_edit_" <> _ = event, params, socket),
    do: Editor.people(socket, event, params)

  # The viewer's own answer to their invite: Accept / Maybe / Decline in the
  # meeting details. The meeting is the open selection, never a client
  # value; `respond_to_invite/3` refuses a viewer holding no live invite.
  def handle_event("meeting_rsvp", %{"status" => status}, socket) do
    meeting = selected_meeting!(socket)

    case Platform.Meetings.respond_to_invite(
           meeting,
           socket.assigns.current_user_record,
           status
         ) do
      {:ok, _status} -> {:noreply, refresh_selected(socket)}
      {:error, _reason} -> {:noreply, put_flash(socket, :error, "Couldn’t save your answer.")}
    end
  end

  # One guest row's link expiry, and a new link for a lapsed row (task
  # 01a19ea6), under the same rule as staging: the meeting is the open
  # selection, and `LiveInvites` checks the invite id against it.
  def handle_event("meeting_invite_expiry", %{"choice" => _} = params, socket) do
    meeting = selected_meeting!(socket)

    {:noreply, socket |> LiveInvites.set_expiry(meeting, params) |> refresh_selected()}
  end

  def handle_event("meeting_invite_renew", %{"id" => _, "choice" => _} = params, socket) do
    meeting = selected_meeting!(socket)
    inviter_id = socket.assigns.current_user_record.id

    {:noreply, socket |> LiveInvites.renew(meeting, params, inviter_id) |> refresh_selected()}
  end

  # Approve / Revert on a tentative hold are Inbox-only (task 01a1b8a5
  # stage 5): Calendar has no "consent" event. A forged one has no clause.

  # ── Calendar settings: external calendars ───────────────────────────────

  # v4 accepts https:// and webcal:// (app.js `#ext-add`); PR #51 stores
  # HTTPS, so webcal:// is rewritten to https:// before it is saved.
  def handle_event("add_external", %{"url" => url} = params, socket) do
    url = String.trim(url)
    label = String.trim(params["label"] || "")
    error = "Paste an iCal link that starts with https:// or webcal://"

    if Regex.match?(~r{\A(https?|webcal)://\S+\z}i, url) do
      count = length(socket.assigns.external_subscriptions)
      label = if label == "", do: "Calendar #{count + 1}", else: label
      https = Regex.replace(~r{\Awebcal://}i, url, "https://")

      case Platform.Calendar.Subscriptions.create(socket.assigns.access_scope, %{
             name: label,
             url: https
           }) do
        {:ok, sub} ->
          scope = socket.assigns.access_scope

          {:noreply,
           socket
           |> assign(ext_error: nil, ext_label: nil, ext_url: nil)
           |> start_async({:external_added, sub.id, label}, fn ->
             Platform.Calendar.Subscriptions.refresh(scope, sub.id)
           end)
           |> reload()}

        _ ->
          {:noreply, assign(socket, ext_error: error, ext_url: url, ext_label: label)}
      end
    else
      {:noreply, assign(socket, ext_error: error, ext_url: url, ext_label: label)}
    end
  end

  def handle_event("remove_external", %{"id" => id}, socket) do
    sub = Enum.find(socket.assigns.external_subscriptions, &(&1.id == id))

    case Platform.Calendar.Subscriptions.delete(socket.assigns.access_scope, id) do
      {:ok, _} -> {:noreply, socket |> reload() |> put_flash(:info, "#{sub && sub.name} removed")}
      _ -> {:noreply, put_flash(socket, :error, "Calendar is no longer available.")}
    end
  end

  def handle_event(
        "edit",
        _,
        %{assigns: %{selected: %{kind: "native", owner?: true, id: id}}} = socket
      ) do
    case Editor.open_existing(socket, {:event, id}) do
      {:ok, socket} -> {:noreply, socket}
      {:error, socket} -> {:noreply, put_flash(socket, :error, "Event is no longer available.")}
    end
  end

  def handle_event("edit", _, socket), do: {:noreply, socket}

  def handle_event("event_change", %{"event" => params}, socket),
    do: Editor.change(socket, params)

  # Create event / Save: `Calendar.Authoring.save/3`, the one boundary for
  # a native event and its call record. The v4 messages still come first.
  def handle_event("save", %{"event" => params}, socket) do
    new? = match?(%{editor: %{new?: true}}, socket.assigns)

    case Editor.save(socket, params) do
      {:saved, result, socket} ->
        {:noreply, socket |> after_save(result, new?) |> reload_selected(result)}

      other ->
        other
    end
  end

  def handle_event("save", _, socket), do: {:noreply, socket}

  # Delete from the editor (Edit event footer) or the details footer; v4
  # deletes straight away and toasts `Event deleted`. Both go through
  # `Calendar.Authoring.delete/2`, so a call record is deleted only under
  # Meetings' lifecycle rule.
  def handle_event("delete", _, %{assigns: %{editor: %{}}} = socket) do
    case Editor.delete(socket) do
      {:deleted, socket} -> {:noreply, deleted(socket)}
      {:error, socket} -> {:noreply, put_flash(socket, :error, "You cannot delete this event.")}
    end
  end

  def handle_event("delete", _, socket) do
    scope = socket.assigns.access_scope

    with %{kind: "native", owner?: true, id: id} <- socket.assigns.selected,
         {:ok, draft} <- Authoring.load_draft(scope, {:event, id}),
         {:ok, _} <- Authoring.delete(scope, draft) do
      {:noreply, deleted(socket)}
    else
      _ -> {:noreply, put_flash(socket, :error, "You cannot delete this event.")}
    end
  end

  # ── Calendar settings: private iCal feed ────────────────────────────────

  # v4 `Revoke` (and the at-rest `Make a new URL`) open the confirm modal.
  def handle_event("confirm_rotate", _, socket), do: {:noreply, assign(socket, :feed_modal, true)}

  def handle_event("cancel_rotate", _, socket), do: {:noreply, assign(socket, :feed_modal, false)}

  # Revoke and make a new URL: Calendar.rotate_feed/1 replaces the hash, so
  # the old URL stops working at once. Only a URL shown this session has a
  # known prefix (FeedToken stores the hash).
  def handle_event("rotate_feed", _, socket) do
    old =
      case socket.assigns.feed_url do
        url when is_binary(url) -> url |> String.split("/") |> List.last() |> String.slice(0, 5)
        _ -> "•••••"
      end

    case Events.rotate_feed(socket.assigns.access_scope) do
      {:ok, token} ->
        url = PlatformWeb.Endpoint.url() <> "/calendar/feed/" <> token

        {:noreply,
         socket
         |> assign(
           feed_url: url,
           feed_modal: false,
           feed_old: if(socket.assigns.feed_exists?, do: old),
           feed_exists?: true
         )
         |> put_flash(:info, "Feed URL revoked · new URL ready")}

      _ ->
        {:noreply,
         socket
         |> assign(:feed_modal, false)
         |> put_flash(:error, "Could not create a subscription link.")}
    end
  end

  def handle_event("copied", _, socket),
    do: {:noreply, put_flash(socket, :info, "Copied to clipboard")}

  @impl true
  # The agent's reply in the DM the plan was sent to; only agent messages
  # posted after the request.
  def handle_info({:new_message, %{space_id: space_id} = message}, socket)
      when is_binary(space_id) do
    plan = socket.assigns.plan

    # The shell may already follow this DM for its unread badge, so the
    # same message can arrive twice: keep it once.
    if not is_nil(plan.space) and plan.space.id == space_id and plan.status not in [:idle] and
         not Enum.any?(plan.replies, &(&1.id == message.id)) and agent_message?(message) and
         (is_nil(plan.sent_at) or DateTime.compare(message.inserted_at, plan.sent_at) != :lt) do
      replies = plan.replies ++ [%{id: message.id, content: message.content || ""}]
      status = if plan.status in [:waiting, :slow], do: :replied, else: plan.status
      {:noreply, assign(socket, :plan, %{plan | replies: replies, status: status})}
    else
      {:noreply, socket}
    end
  end

  # A draft the asked agent just left for this owner.
  def handle_info({:calendar_draft, %{id: id, agent_id: agent_id}}, socket) do
    plan = socket.assigns.plan

    with true <- plan.status in [:waiting, :slow, :replied] and plan.agent_id == agent_id,
         {:ok, draft} <- Draft.get(socket.assigns.access_scope, id) do
      status = if plan.status in [:waiting, :slow], do: :replied, else: plan.status

      {:noreply,
       assign(socket, :plan, %{
         plan
         | status: status,
           draft: %{id: draft.id, status: Draft.status(draft)}
       })}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:plan_slow, key}, socket) do
    plan = socket.assigns.plan

    if plan.request_key == key and plan.status == :waiting,
      do: {:noreply, assign(socket, :plan, %{plan | status: :slow})},
      else: {:noreply, socket}
  end

  # The rest of the DM topic's traffic (edits, reactions, typing) is not
  # the calendar's business.
  def handle_info({event, _payload}, socket)
      when event in [
             :message_updated,
             :message_deleted,
             :reaction_added,
             :reaction_removed,
             :pin_added,
             :pin_removed,
             :participant_joined,
             :participant_left,
             :participant_role_changed,
             :typing,
             :agent_typing
           ],
      do: {:noreply, socket}

  def handle_info(:calendar_tick, socket) do
    Process.send_after(self(), :calendar_tick, 60_000)
    {:noreply, reload(socket)}
  end

  # A meeting appeared, moved or went: Meet now's default may have changed
  # with it (the project of the newest meeting the viewer can see), and the
  # calendar redraws as for any other change.
  def handle_info({event, _meeting} = _msg, socket)
      when event in [:meeting_created, :meeting_deleted],
      do: {:noreply, socket |> refresh_meet_now_default() |> m_reopen_ends() |> reload()}

  def handle_info({:meeting_moved, meeting, move}, socket) do
    {:noreply,
     socket
     |> refresh_meet_now_default()
     |> m_reopen_ends()
     |> reload()
     |> MoveState.note_move(meeting, move, socket.assigns.current_user_record)}
  end

  # Calendar data changed: the agenda's ends may hold something now.
  def handle_info(_, socket), do: {:noreply, socket |> m_reopen_ends() |> reload()}

  @impl true
  # A deleted meeting leaves the window, so the details close with it; the
  # reload redraws the grid for this viewer and the broadcast does it for
  # every other open calendar.
  def handle_async(:delete_meeting, result, socket) do
    socket =
      case result do
        {:ok, {:ok, _meeting}} ->
          socket |> close_details() |> reload()

        {:ok, {:error, reason}} when reason in [:forbidden, :not_found, :not_deletable] ->
          socket
          |> assign(:meeting_delete_state, :idle)
          |> put_flash(:error, "You can't delete this meeting.")

        _other ->
          assign(socket, :meeting_delete_state, :error)
      end

    {:noreply, socket}
  end

  # A move settled (task 01a23c2b stage 3): done closes the dialog with
  # `Moved from <A>.` and the reload re-syncs the row to the new project;
  # refused keeps the dialog open with the reason.
  def handle_async(:move_meeting, result, socket) do
    case MoveState.settle(socket, result) do
      {:ok, _moved, socket} -> {:noreply, socket |> refresh_meet_now_default() |> reload()}
      {:error, socket} -> {:noreply, socket}
    end
  end

  def handle_async(:cancel_meeting, result, socket) do
    socket =
      case result do
        {:ok, {:ok, _meeting}} ->
          socket |> assign(:meeting_cancel_state, :idle) |> reload()

        {:ok, {:error, reason}} when reason in [:forbidden, :not_found] ->
          socket
          |> assign(:meeting_cancel_state, :idle)
          |> put_flash(:error, "You can't cancel this meeting.")

        _other ->
          assign(socket, :meeting_cancel_state, :error)
      end

    {:noreply, socket}
  end

  def handle_async({:external_added, _id, label}, result, socket) do
    flash =
      case result do
        {:ok, {:ok, %{snapshot: rows}}} when is_list(rows) ->
          "#{label} added · #{length(rows)} events imported, read-only"

        _ ->
          "#{label} added"
      end

    {:noreply, socket |> reload() |> put_flash(:info, flash)}
  end

  # The grid's visible window: the cursor's week, or the month grid around
  # the cursor (whole weeks, Monday first). Entries are loaded once for it.
  defp reload(socket) do
    %{access_scope: scope, zone: zone, view: view, cursor: cursor} = socket.assigns

    subscriptions = Platform.Calendar.Subscriptions.list(scope)

    {first, last} =
      if view == "month" do
        days = month_days(cursor)
        {List.first(days), List.last(days)}
      else
        monday = Date.beginning_of_week(cursor)
        {monday, Date.add(monday, 6)}
      end

    {from, _} = CalendarWindow.day_bounds(first, zone)
    {_, to} = CalendarWindow.day_bounds(last, zone)

    user_id =
      case socket.assigns.current_user_record do
        %{id: id} -> id
        _ -> nil
      end

    day_entries = Platform.Extensions.calendar_day_entries(user_id, from, to, zone)

    # `:keep`: a cancelled meeting stays on the grid in its slot, struck
    # through (task 01a19e7f stage 4). Only this caller asks for it.
    entries = Events.list_entries(scope, from, to, time_zone: zone, cancelled_meetings: :keep)
    agents = hold_agents(entries, socket.assigns.current_user_record)

    visible =
      entries
      |> filter_visible(socket.assigns)
      |> Enum.map(&Map.put(&1, :agent, Map.get(agents, &1.id)))

    socket
    |> assign(
      today: today(zone),
      m_subscriptions?: subscriptions != [],
      external_subscriptions: subscriptions,
      booking_link_count: length(Platform.Calendar.BookingLinks.list(scope)),
      entries: entries,
      visible_entries: visible,
      calendar_day_entries: day_entries,
      calendars: calendar_rows(socket.assigns, subscriptions),
      spaces: Platform.Calendar.list_spaces(scope),
      projects: Platform.Tasks.list_projects_for_user(socket.assigns.current_user_record)
    )
    |> m_load()
    |> refresh_day_selected()
    |> refresh_selected()
  end

  # An open dated list follows the freshly read extension entries (desktop
  # and phone), so a lost permission closes it.
  defp refresh_day_selected(%{assigns: %{calendar_day_selected: nil}} = socket), do: socket

  defp refresh_day_selected(%{assigns: %{calendar_day_selected: selected}} = socket) do
    entry =
      Enum.find(
        all_day_entries(socket.assigns),
        &(&1.key == selected.key and &1.day == selected.day)
      )

    selected =
      entry && Map.merge(entry, Map.take(selected, [:trigger_id, :open_seq, :placement]))

    assign(socket, :calendar_day_selected, selected)
  end

  # The open details follow the data: a PubSub change or a tick rebuilds
  # them, and an entry that left the window (deleted, reverted, hidden)
  # closes them.
  defp refresh_selected(%{assigns: %{selected: %{entry: entry}}} = socket) do
    select_entry(
      socket,
      Atom.to_string(entry.kind),
      entry.id,
      Integer.to_string(DateTime.to_unix(entry.starts_at))
    )
  end

  defp refresh_selected(socket), do: socket

  defp close_details(socket),
    do:
      socket
      |> assign(:selected, nil)
      |> assign(:meeting_cancel_state, :idle)
      |> assign(:meeting_delete_state, :idle)
      |> MoveState.seed()
      |> LiveInvites.seed()

  defp selected_meeting!(%{assigns: %{selected: %{kind: "meeting", entry: %{meeting: meeting}}}}),
    do: meeting

  # The organiser's own Calendar-made event for a call (task 01a27b4f stage
  # 2): `project_linked/3` shows the owner the native row and drops the
  # meeting, so the call is re-read here from the selected entry's
  # `meeting_id`, under this viewer, and only an organiser who may edit it
  # gets it. The meeting is never a client value; anyone else raises and
  # writes nothing, as the forged-event clause below does.
  defp selected_meeting!(%{
         assigns: %{
           selected: %{kind: kind, entry: %{event: %{meeting_id: id}}},
           meetings_on: true,
           current_user_record: user
         }
       })
       when kind in ["native", "tentative"] and is_binary(id) do
    with {:ok, meeting} <- Platform.Meetings.get_meeting_for_user(user, id),
         true <- Platform.Meetings.can_edit_meeting?(meeting, user) do
      meeting
    else
      _ -> raise(ArgumentError, "cannot invite: only the organiser can add people to this call")
    end
  end

  defp selected_meeting!(_socket),
    do: raise(ArgumentError, "cannot invite: no meeting is selected in the details")

  defp select_entry(socket, kind, id, start) do
    candidates =
      Enum.filter(
        selectable_entries(socket.assigns),
        &(&1.id == id and (is_nil(kind) or Atom.to_string(&1.kind) == kind))
      )

    entry =
      Enum.find(candidates, &(Integer.to_string(DateTime.to_unix(&1.starts_at)) == start)) ||
        List.first(candidates)

    socket
    |> assign(:selected, entry && detail(socket.assigns, entry))
    |> sync_move()
  end

  # Every entry a tap can name: the desktop grid's window (the cursor's week
  # or month) and the phone agenda's (`m_from..m_to`, which grows as the
  # agenda scrolls). The phone keeps the cursor on today, so an agenda row in
  # a later week is only in `m_entries`. Both lists come from
  # Events.list_entries under the viewer's scope and `filter_visible/2`; an
  # occurrence in both windows is kept once.
  defp selectable_entries(assigns) do
    (assigns.visible_entries ++ Map.get(assigns, :m_entries, []))
    |> Enum.uniq_by(&{&1.kind, &1.id, &1.starts_at})
  end

  # The details' Project row (task 01a23c2b stage 3) follows the selected
  # meeting; any other selection, or none, clears it.
  defp sync_move(
         %{assigns: %{selected: %{kind: "meeting", entry: %{meeting: meeting}}}} = socket
       ),
       do: MoveState.sync(socket, meeting, socket.assigns.current_user_record)

  defp sync_move(socket), do: MoveState.seed(socket)

  # Everything the details panel prints for one entry (app.js
  # `renderDetails`), resolved once here so the component stays markup.
  defp detail(assigns, entry) do
    %{zone: zone, current_user_record: user} = assigns
    date = entry.starts_at |> DateTime.shift_zone!(zone) |> DateTime.to_date()
    {first, last} = day_minutes(entry, date, zone)
    kind = chip_kind(entry)

    base = %{
      id: entry.id,
      kind: kind,
      entry: entry,
      title: chip_title(entry),
      date: date,
      when:
        if(entry.all_day,
          do: "#{day_label(date)} · All day",
          else: "#{day_label(date)} · #{hm(first)}–#{hm(min(last, 1439))}"
        )
    }

    case kind do
      k when k in ["native", "tentative"] ->
        event = entry.event
        owner? = user && event.owner_id == user.id

        Map.merge(base, %{
          owner?: owner?,
          busy?: event.visibility == "busy",
          # Focus time / Out of office (v7 `renderDetails`): the details say
          # the preset blocks availability (stage 5 review).
          preset: event.preset,
          notes: event.description,
          recurrence: recurrence_label(event),
          zone_note: zone_note(entry, zone),
          calendar: if(owner?, do: (user && user.name) || "You"),
          agent: entry[:agent] || "an agent",
          # The owner's own native event for a call (task 01a1b8a5 stage 4):
          # `project_linked/3` shows the owner this row and drops the meeting,
          # so the call's Join and records ride here.
          call: linked_call(assigns, event),
          # The invite rows' expiry line, as on the call record's details.
          time_zone: zone
        })

      "meeting" ->
        # The viewer's zone rides along for the guest rows' expiry line
        # (task 01a19ea6 stage 2), the same zone `when` above is printed in.
        base
        |> Map.merge(meeting_info(entry.meeting, user))
        |> Map.merge(meeting_cancel_info(entry.meeting, user))
        |> Map.put(:my_rsvp, Platform.Meetings.invite_rsvp(entry.meeting, user))
        |> Map.put(:time_zone, zone)
        |> Map.put(:call, call_info(entry.meeting, user))
        |> put_invitee_view(user)

      "external" ->
        Map.merge(base, %{
          calendar: entry.subscription || "External calendar",
          stale: entry[:stale]
        })
    end
  end

  # The event's own zone when it differs from the viewer's (canvas 01a2111c):
  # "Set in America/New_York (EST)" and its times there.
  defp zone_note(entry, zone) do
    case Agenda.zone_tag(entry, zone) do
      nil ->
        nil

      abbr ->
        tz = entry.event.time_zone
        from = DateTime.shift_zone!(entry.starts_at, tz)
        to = DateTime.shift_zone!(entry.ends_at || DateTime.add(entry.starts_at, 1800), tz)

        %{
          text: "Set in #{tz} (#{abbr})",
          sub:
            "#{Calendar.strftime(from, "%H:%M")}–#{Calendar.strftime(to, "%H:%M")} there · times above are yours"
        }
    end
  end

  # The call behind an owner's native event: nil without a link, without
  # the video-call module, or when the viewer can no longer see the meeting.
  defp linked_call(%{meetings_on: true, current_user_record: user}, %{meeting_id: id})
       when is_binary(id) do
    case Platform.Meetings.get_meeting_for_user(user, id) do
      {:ok, meeting} ->
        meeting
        |> call_info(user)
        |> Map.merge(call_people(meeting, user))
        |> Map.merge(call_invites(meeting, user))

      {:error, _} ->
        nil
    end
  end

  defp linked_call(_assigns, _event), do: nil

  # The live invite list with Add people on the organiser's own call event
  # (task 01a27b4f stage 2): the same rows the call record's details carry
  # (`meeting_info/2`), present only when this viewer may edit the call, the
  # same rule `selected_meeting!/1` applies to every write. Without them the
  # details keep the read-only "N invited" row.
  defp call_invites(meeting, user) do
    if Platform.Meetings.can_edit_meeting?(meeting, user),
      do: %{
        meeting_id: meeting.id,
        invite_entries: PlatformWeb.MeetingLive.detail_invite_rows(meeting)
      },
      else: %{}
  end

  # v7's call row and invitee list on the owner's native event (stage 5
  # review): the call's space and host, and the people it invites, read the
  # same way the call record's own details read them (`meeting_info/1`:
  # live `meeting_invites` rows, revoked excluded). The meeting's producer
  # agent row is not an invitee.
  defp call_people(meeting, user) do
    info = meeting_info(meeting, user)

    %{
      space: info.space,
      host: info.host,
      invitees: info.invite_entries |> Enum.reject(& &1.agent) |> Enum.map(& &1.name)
    }
  end

  # v7 renderDetails shows an INVITEE the call's people as one "N invited /
  # names" row, the row the owner's own call event carries (stage 5 review,
  # third pass). The live "Invited · N" list with Add people stays for
  # anyone who is not a plain invitee: an organizer who can edit the call,
  # and the org viewers task 01a19e7b gave that control to.
  defp put_invitee_view(%{invite_entries: entries} = detail, %{id: user_id})
       when is_binary(user_id) do
    invitee? = Enum.any?(entries, &(&1.user_id == user_id))
    people = entries |> Enum.reject(& &1.agent) |> Enum.map(& &1.name)

    detail
    |> Map.put(:invitee_view?, invitee? and detail[:can_edit] != true)
    |> Map.put(:invitees, people)
  end

  defp put_invitee_view(detail, _user), do: Map.put(detail, :invitee_view?, false)

  defp organizer_name(%{created_by_user_id: id}, %{id: id, name: name}) when is_binary(id),
    do: name

  defp organizer_name(%{created_by_user_id: id}, _user) when is_binary(id) do
    case Platform.Accounts.get_user(id) do
      %{name: name} when is_binary(name) and name != "" -> name
      %{email: email} -> email
      nil -> nil
    end
  end

  defp organizer_name(_meeting, _user), do: nil

  # What the details say about a call (task 01a1b8a5 stage 4): Join now
  # while it is live, Open call room otherwise, nothing to join once the
  # call is off or the meeting is cancelled, and the records a finished call
  # left — each admitted for this viewer by `PastEvents.records/2`.
  defp call_info(meeting, user) do
    %{
      meeting_id: meeting.id,
      slug: meeting.slug,
      live?: meeting.status == "live",
      ended?: meeting.status == "ended",
      cancelled?: meeting.status == "cancelled",
      enabled?: Platform.Meetings.call_enabled?(meeting),
      records: Platform.Meetings.PastEvents.records(user, meeting)
    }
  end

  defp open_meeting_link(socket, id) do
    %{current_user_record: user, zone: zone} = socket.assigns

    # The grid moves only when the viewer's OWN Calendar lists the record
    # in that week (M21): the by-id read above is not the gate on its own,
    # or a meeting the viewer's Calendar never shows would still hand them
    # its week. Not listed → the unchanged socket, exactly like a stale id.
    with true <- Platform.UUID.valid?(id),
         {:ok, meeting} <- Platform.Meetings.get_meeting_for_user(user, id),
         %DateTime{} = at <- meeting.scheduled_start_at || meeting.started_at,
         moved = socket |> put_day(at |> DateTime.shift_zone!(zone) |> DateTime.to_date()),
         moved = reload(moved),
         listed when not is_nil(listed) <- meeting_entry(moved.assigns.entries, id) do
      entry = meeting_entry(moved.assigns.visible_entries, id)
      if entry, do: assign(moved, :selected, detail(moved.assigns, entry)), else: moved
    else
      _ -> socket
    end
  end

  defp meeting_entry(entries, id) do
    Enum.find(entries, &(&1.kind == :meeting and &1.id == id)) ||
      Enum.find(entries, &(&1.kind == :event and &1[:meeting_id] == id))
  end

  # `?past=1` opens Past events; `past_page` pages it. Built from the
  # archive read model with per-record checks (`Meetings.PastEvents`).
  defp assign_past(socket, %{"past" => "1"} = params) do
    past =
      case Platform.Meetings.PastEvents.page(socket.assigns.access_scope, params["past_page"]) do
        {:ok, page} -> Map.put(page, :state, if(page.rows == [], do: :empty, else: :ok))
        {:error, :unavailable} -> %{state: :unavailable, rows: [], page: 1, more?: false}
      end

    assign(socket, :past, past)
  end

  defp assign_past(socket, _params), do: assign(socket, :past, nil)

  # The meeting's space and host, read from the chat rows the Meetings
  # context keeps for it. Invitees come from `meeting_invites` (revoked rows
  # excluded), not chat participation: an invited member who has not joined
  # the space, and every guest, are invited all the same.
  #
  # v7 names the host ("hosted by <name>") to the owner and to an invitee
  # alike. A scheduled call has no host participant until someone joins,
  # so the organizer who created it stands in (`organizer_name/2`). Both
  # detail paths, the owner's native event (`call_people/2`) and the call
  # record (kind "meeting"), read the host from here.
  defp meeting_info(meeting, user) do
    space = meeting.chat_space_id && Platform.Chat.get_space(meeting.chat_space_id)

    people =
      if space,
        do: Platform.Chat.list_participants(space.id),
        else: []

    host =
      Enum.find(people, &(&1.id == meeting.host_participant_id)) ||
        (meeting.host_participant_id && Platform.Chat.get_participant(meeting.host_participant_id))

    %{
      live?: meeting.status == "live",
      slug: meeting.slug,
      meeting_id: meeting.id,
      space: space && "#" <> space.name,
      host: (host && host.display_name) || organizer_name(meeting, user),
      # MeetingLive's own rows. No ring states: CalendarLive does not
      # subscribe to ring reports.
      invite_entries: PlatformWeb.MeetingLive.detail_invite_rows(meeting)
    }
  end

  # The Cancel control's inputs (task 01a19e7f stage 4), kept apart from
  # `meeting_info/1`, which the live-invite work owns. `can_cancel` is the
  # permission rule AND a cancellable status, so the row disappears with the
  # cancellation that ended it; `audience` is the notifier's own count.
  defp meeting_cancel_info(meeting, user) do
    can_cancel =
      Platform.Meetings.cancellable_status?(meeting) and
        Platform.Meetings.can_cancel_meeting?(meeting, user)

    audience = if can_cancel, do: Platform.Meetings.cancellation_audience_count(meeting), else: 0

    %{
      cancelled?: meeting.status == "cancelled",
      can_cancel: can_cancel,
      # Edit (task 01a1b281 stage 3): drawn only for this.
      can_edit: Platform.Meetings.can_edit_meeting?(meeting, user),
      # Delete (stage 4): cancelled, ended, or scheduled with its time past.
      can_delete: Platform.Meetings.can_delete_meeting?(meeting, user),
      audience: audience
    }
  end

  defp after_save(socket, %{undelivered: undelivered, failed: failed}, new?) do
    flash = if new?, do: "Event created", else: "Event saved"

    case length(undelivered) + length(failed) do
      0 -> put_flash(socket, :info, flash)
      n -> put_flash(socket, :error, "#{flash}, but #{n} invite(s) could not be sent.")
    end
  end

  # v4 opens the saved event's details (app.js `#f-save` sets S.sel): the
  # native row for its owner, the call record for a legacy meeting.
  defp reload_selected(socket, %{event: %{id: id} = event}) do
    socket
    |> put_day(local_date(event, socket.assigns.zone))
    |> reload()
    |> select_entry("event", id, nil)
  end

  defp reload_selected(socket, %{meeting: %{id: id, scheduled_start_at: %DateTime{} = at}}) do
    date = at |> DateTime.shift_zone!(socket.assigns.zone) |> DateTime.to_date()
    socket |> put_day(date) |> reload() |> select_entry("meeting", id, nil)
  end

  defp reload_selected(socket, _result), do: reload(socket)

  defp local_date(%{all_day: true, start_date: %Date{} = date}, _zone), do: date

  defp local_date(%{starts_at: at, time_zone: zone}, _viewer_zone),
    do: at |> DateTime.shift_zone!(zone) |> DateTime.to_date()

  defp deleted(socket),
    do:
      socket
      |> Editor.seed()
      |> assign(:selected, nil)
      |> put_flash(:info, "Event deleted")
      |> reload()

  @doc """
  A dragged range as `{start, end}` local minutes: reversed order is
  swapped, the day is clamped to 0..1440 and an empty range gets the
  slot click's 30 minutes. `:error` for a range that has no minute in
  the day.
  """
  def normalize_range(a, b) when is_integer(a) and is_integer(b) do
    {first, last} = {min(a, b), max(a, b)}
    first = first |> max(0) |> min(1439)
    last = last |> max(0) |> min(1440)

    cond do
      last <= first -> {first, min(first + 30, 1440)}
      true -> {first, last}
    end
  end

  def normalize_range(_, _), do: :error

  # The scope Calendar's owner-only contexts expect, rebuilt from the user row
  # as PR #51's agent-access handlers did.
  defp owner_scope(socket),
    do:
      Platform.Access.Scope.for_user(
        Platform.Accounts.get_user(socket.assigns.current_user_record.id)
      )

  # v4 settings panels: the agents (grants plus the agent rows they name)
  # and whether a feed URL exists (FeedToken stores only its hash).
  defp load_settings(socket, agent_id) do
    scope = owner_scope(socket)
    user_id = socket.assigns.current_user_record.id
    choices = Platform.Calendar.AgentAccess.agents(scope)
    grants = Platform.Calendar.AgentAccess.list(scope)
    ids = Enum.map(grants, & &1.agent_id)

    agents =
      Platform.Repo.all(from(a in Platform.Agents.Agent, where: a.id in ^ids))
      |> Map.new(&{&1.id, &1})

    rows =
      grants
      |> Enum.filter(&Map.has_key?(agents, &1.agent_id))
      |> Enum.sort_by(&agents[&1.agent_id].name)
      |> Enum.map(&%{grant: &1, agent: agents[&1.agent_id]})

    agent_id = agent_id || (List.first(choices) && List.first(choices).id)

    assign(socket,
      agent_choices: choices,
      calendar_grants: grants,
      agent_rows: rows,
      grant_form: agent_grant_form(Enum.find(grants, &(&1.agent_id == agent_id)), agent_id),
      feed_exists?:
        Platform.Repo.exists?(
          from(f in Platform.Calendar.FeedToken, where: f.owner_id == ^user_id)
        )
    )
  end

  defp agent_name(socket, id) do
    Enum.find_value(socket.assigns.agent_choices, "The agent", &(&1.id == id && &1.name))
  end

  # ── scheduling language helpers ──────────────────────────────────────────

  defp seed_plan(socket), do: assign(socket, :plan, fresh_plan(draft_agents(socket)))

  defp fresh_plan(agents) do
    %{
      agents: agents,
      agent_id:
        Enum.find_value(agents, &(&1.online? && &1.id)) || (List.first(agents) || %{})[:id],
      text: "",
      status: :idle,
      space: nil,
      request_key: nil,
      sent_at: nil,
      replies: [],
      draft: nil,
      error: nil
    }
  end

  defp draft_agents(socket),
    do: Platform.Calendar.AgentAccess.draft_agents(socket.assigns.access_scope)

  defp agent_message?(%{participant_id: id}) when is_binary(id) do
    match?(%{participant_type: "agent"}, Platform.Chat.get_participant(id))
  end

  defp agent_message?(_message), do: false

  defp open_draft_link(socket, token) do
    case Draft.fetch(socket.assigns.access_scope, token) do
      {:ok, draft} -> open_agent_draft(socket, draft)
      {:error, reason} -> put_flash(socket, :error, draft_refusal(reason))
    end
  end

  # The week moves to the draft's day, then the ONE editor opens on it.
  defp open_agent_draft(socket, draft) do
    socket =
      case Date.from_iso8601(Draft.local_date(draft) || "") do
        {:ok, day} -> socket |> put_day(day) |> reload()
        _ -> socket
      end

    Editor.open_agent_draft(socket, draft)
  end

  defp draft_refusal(:expired),
    do: "This draft has expired. Ask again, or add the event yourself with + New."

  defp draft_refusal(:saved), do: "This draft was already saved."
  defp draft_refusal(_), do: "This draft link isn't available to you."

  # ── phone state (canvas 01a2111c) ───────────────────────────────────────
  #
  # The phone reads one window of entries, `m_from..m_to`, for the agenda,
  # the week strip's dots and the Day view; it starts two weeks back and
  # six weeks ahead of today and grows four weeks at a time as the agenda
  # scrolls. A jump outside it re-centres it on the target day.

  defp seed_mobile(socket, today) do
    socket
    |> assign(
      m_view: "agenda",
      m_focus: today,
      m_today_visible: true,
      m_month_open: false,
      m_month: Date.beginning_of_month(today),
      m_month_busy: %{},
      m_month_ext: [],
      m_month_ext_counts: %{},
      m_week_ext: nil,
      m_ext_counts: %{},
      m_sheet: false,
      m_create: false,
      m_menu: false,
      title_menu: %{event: "m_menu_toggle", open: false, controls: "m-title-menu"},
      m_entries: [],
      m_day_entries: [],
      m_busy: %{},
      m_subscriptions?: false
    )
    |> m_window(today)
    |> assign(:m_row_ids, [])
    |> stream(:m_agenda, [])
  end

  # The agenda is patched, never reset: a reset empties the list for a
  # moment, the browser clamps the scroll to 0 and the reader lands at the
  # top. Rows that left are deleted, rows that stay update in place, and new
  # rows go in at their index (deletes apply before inserts on the client).
  defp m_stream_rows(socket, rows) do
    old = socket.assigns.m_row_ids
    new_ids = Enum.map(rows, & &1.id)
    kept = MapSet.new(old)
    gone = old -- new_ids

    socket =
      Enum.reduce(gone, socket, &stream_delete_by_dom_id(&2, :m_agenda, "m_agenda-" <> &1))

    rows
    |> Enum.with_index()
    |> Enum.reduce(socket, fn {row, index}, socket ->
      if MapSet.member?(kept, row.id),
        do: stream_insert(socket, :m_agenda, row),
        else: stream_insert(socket, :m_agenda, row, at: index)
    end)
    |> assign(:m_row_ids, new_ids)
  end

  defp m_window(socket, date) do
    first = Agenda.week_first(date, socket.assigns.m_week_start)

    socket
    |> assign(m_from: Date.add(first, -@m_before), m_to: Date.add(first, @m_after))
    |> m_reopen_ends()
  end

  defp m_reopen_ends(socket), do: assign(socket, m_end_earlier: false, m_end_later: false)

  defp m_menu(socket, open) do
    assign(socket,
      m_menu: open,
      title_menu: %{event: "m_menu_toggle", open: open, controls: "m-title-menu"}
    )
  end

  # Grow the window `direction` by a chunk, or further: up to the week after
  # the next event that way (two years at most), so a load always adds a
  # row a reader can scroll to. Empty days still collapse into one row.
  defp m_extend(socket, direction) do
    %{access_scope: scope, zone: zone, m_from: from, m_to: to} = socket.assigns

    {edge, sign} = if direction == "later", do: {to, 1}, else: {from, -1}
    chunk = Date.add(edge, sign * @m_chunk)
    horizon = Date.add(edge, sign * @m_horizon)

    {first, last} =
      if sign == 1, do: {Date.add(edge, 1), horizon}, else: {horizon, Date.add(edge, -1)}

    {range_from, _} = CalendarWindow.day_bounds(first, zone)
    {_, range_to} = CalendarWindow.day_bounds(last, zone)

    dates =
      scope
      |> Events.list_entries(range_from, range_to, time_zone: zone)
      |> filter_visible(socket.assigns)
      |> Enum.map(&(&1.starts_at |> DateTime.shift_zone!(zone) |> DateTime.to_date()))

    target =
      case {sign, dates} do
        {_, []} -> horizon
        {1, dates} -> Enum.min(dates, Date) |> Date.add(6) |> then(&Enum.max([&1, chunk], Date))
        {-1, dates} -> Enum.max(dates, Date) |> Date.add(-6) |> then(&Enum.min([&1, chunk], Date))
      end

    # Two years that way hold nothing: that end of the agenda is reached.
    ended = dates == []

    if sign == 1,
      do: assign(socket, m_to: target, m_end_later: ended),
      else: assign(socket, m_from: target, m_end_earlier: ended)
  end

  # The window always holds `date`'s whole week, so the strip has its dots.
  defp m_ensure(socket, date) do
    %{m_from: from, m_to: to} = socket.assigns
    monday = Agenda.week_first(date, socket.assigns.m_week_start)

    if Date.compare(monday, from) != :lt and Date.compare(Date.add(monday, 6), to) != :gt,
      do: socket,
      else: m_window(socket, date)
  end

  defp m_go(socket, date) do
    if socket.assigns.m_view == "day" do
      socket |> put_day(date) |> m_ensure(date) |> reload()
    else
      moved = m_ensure(socket, date)

      # Always a fresh load: the rows' extension chips are re-read (and so
      # re-checked against the viewer's access) whenever a date is picked.
      moved
      |> assign(m_focus: date, m_today_visible: date == socket.assigns.today)
      |> m_load()
      |> m_recheck_day_selected(date)
      |> push_event("m-agenda-scroll", %{date: Date.to_iso8601(date)})
    end
  end

  # Entries for the phone window, under the same filters as the grid.
  defp m_load(socket) do
    %{access_scope: scope, zone: zone, m_from: first, m_to: last, today: today} = socket.assigns
    {from, _} = CalendarWindow.day_bounds(first, zone)
    {_, to} = CalendarWindow.day_bounds(last, zone)

    entries =
      scope
      |> Events.list_entries(from, to, time_zone: zone, cancelled_meetings: :keep)
      |> filter_visible(socket.assigns)

    # The details read `:agent` (a hold's proposer) as reload/1 sets it, so
    # an entry opened from the agenda reads the same as one from the grid.
    agents = hold_agents(entries, socket.assigns.current_user_record)
    entries = Enum.map(entries, &Map.put(&1, :agent, Map.get(agents, &1.id)))

    day_entries = m_extension_entries(socket, from, to)

    ext_days =
      for e <- day_entries, e.items != [], into: MapSet.new(), do: e.day

    rows =
      Agenda.rows(entries, first, last, zone, today,
        connect?: not socket.assigns.m_subscriptions? and entries == [] and day_entries == [],
        ending?: socket.assigns.m_end_later,
        extension_days: ext_days
      )

    socket
    |> assign(m_entries: entries, m_day_entries: day_entries, m_week_ext: nil)
    |> m_stream_rows(rows)
    |> m_assign_busy()
    |> m_assign_month_busy()
  end

  defp filter_visible(entries, assigns) do
    entries
    |> Enum.filter(&shown?(assigns.calendars_shown, calendar_key(&1)))
    |> Enum.reject(&(&1.kind == :meeting and not assigns.meetings_on))
  end

  # Extension entries (Social and the like) for a range, through the same
  # read the desktop chips use, so the same access rules decide every count.
  defp m_extension_entries(socket, from, to) do
    user_id =
      case socket.assigns.current_user_record do
        %{id: id} -> id
        _ -> nil
      end

    Platform.Extensions.calendar_day_entries(user_id, from, to, socket.assigns.zone)
  end

  # The strip's dots and markers for the week it SHOWS, which need not be
  # inside the agenda window: the extension read is per week, kept until the
  # week changes or the window reloads.
  defp m_assign_busy(socket) do
    %{m_view: view, sel_day: sel_day, m_focus: focus, m_entries: entries, zone: zone} =
      socket.assigns

    anchor = if view == "day", do: sel_day, else: focus
    days = Agenda.week_days(anchor, socket.assigns.m_week_start)

    week_ext =
      case socket.assigns[:m_week_ext] do
        {first, list} when first == hd(days) ->
          {first, list}

        _ ->
          {from, _} = CalendarWindow.day_bounds(hd(days), zone)
          {_, to} = CalendarWindow.day_bounds(List.last(days), zone)
          {hd(days), m_extension_entries(socket, from, to)}
      end

    assign(socket,
      m_busy: Agenda.day_counts(entries, days, zone),
      m_week_ext: week_ext,
      m_ext_counts: Agenda.extension_counts(elem(week_ext, 1))
    )
  end

  # The month's dots need the whole month, which can sit outside the window.
  defp m_assign_month_busy(%{assigns: %{m_month_open: false}} = socket),
    do: assign(socket, m_month_ext: [], m_month_ext_counts: %{})

  defp m_assign_month_busy(socket) do
    %{access_scope: scope, zone: zone, m_month: month} = socket.assigns
    days = Agenda.month_days(month, socket.assigns.m_week_start)
    {from, _} = CalendarWindow.day_bounds(List.first(days), zone)
    {_, to} = CalendarWindow.day_bounds(List.last(days), zone)

    entries =
      scope
      |> Events.list_entries(from, to, time_zone: zone, cancelled_meetings: :keep)
      |> filter_visible(socket.assigns)

    month_ext = m_extension_entries(socket, from, to)

    assign(socket,
      m_month_busy: Agenda.day_counts(entries, days, zone),
      m_month_ext: month_ext,
      m_month_ext_counts: Agenda.extension_counts(month_ext)
    )
  end

  # An open dated list after a phone navigation that read the extension
  # entries again (`m_load/1`): a list for another day than the one picked
  # closes; one for the same day is re-read from the FRESH phone entries,
  # never the desktop's, which this path did not refresh. So access lost
  # since the list opened closes it (review: Social, PR #294).
  defp m_recheck_day_selected(socket, date \\ nil)

  defp m_recheck_day_selected(%{assigns: %{calendar_day_selected: nil}} = socket, _date),
    do: socket

  defp m_recheck_day_selected(%{assigns: %{calendar_day_selected: selected}} = socket, date) do
    selected =
      if date && selected.day != date do
        nil
      else
        entry =
          Enum.find(
            socket.assigns.m_day_entries,
            &(&1.key == selected.key and &1.day == selected.day and &1.items != [])
          )

        entry && Map.merge(entry, Map.take(selected, [:trigger_id, :open_seq, :placement]))
      end

    assign(socket, :calendar_day_selected, selected)
  end

  # Every extension entry the page holds: the desktop window's, the phone
  # agenda window's and the month picker's.
  defp all_day_entries(assigns) do
    assigns.calendar_day_entries ++ assigns.m_day_entries ++ Map.get(assigns, :m_month_ext, [])
  end

  @doc false
  # Today shows in row 1 only while today is off screen (canvas 01a2111c).
  def m_show_today?(%{m_view: "day", sel_day: day, today: today}), do: day != today
  def m_show_today?(%{m_today_visible: visible}), do: not visible

  @doc false
  def m_new_day(%{m_view: "day", sel_day: day}), do: day
  def m_new_day(%{today: today}), do: today

  @doc false
  def phone_placement?(%{placement: placement}),
    do: placement in ~w(week-phone month-phone agenda-phone day-phone)

  def phone_placement?(_), do: false

  defp put_cursor(socket, date),
    do: assign(socket, cursor: date, mini_month: Date.beginning_of_month(date))

  defp put_day(socket, date), do: socket |> assign(:sel_day, date) |> put_cursor(date)

  defp today(zone), do: DateTime.utc_now() |> DateTime.shift_zone!(zone) |> DateTime.to_date()

  defp new_day(params, socket) do
    case Date.from_iso8601(params["date"] || "") do
      {:ok, date} -> date
      _ -> socket.assigns.today
    end
  end

  defp new_minute(params) do
    case TimeEntry.parse(params["start"]) do
      {:ok, %Time{hour: hour, minute: minute}} -> hour * 60 + minute
      _ -> 14 * 60
    end
  end

  defp new_event_at(socket, date, minute),
    do: Editor.open_new(socket, date, minute, min(minute + 30, 1440))

  # The agent behind each pending hold, for the tentative chip's
  # "Tentative · <Agent> · needs OK" line. Read-only; PR #51's consent rows
  # are the record of who proposed the hold.
  defp hold_agents(entries, %{id: owner_id}) do
    ids = for %{kind: :event, event: %{tentative: true, id: id}} <- entries, do: id

    if ids == [] do
      %{}
    else
      Platform.Repo.all(
        from(c in Platform.Calendar.Consent,
          join: a in Platform.Agents.Agent,
          on: a.id == c.agent_id,
          where: c.hold_id in ^ids and c.owner_id == ^owner_id,
          select: {c.hold_id, a.name}
        )
      )
      |> Map.new()
    end
  end

  defp hold_agents(_, _), do: %{}

  @doc """
  The list pane's Calendars rows (native, Calls when on, one per external
  subscription). Shared with `BookingSettingsLive`, whose list pane is the
  same (task 01a18d9f stage 3). `assigns` needs `current_user_record` and
  `meetings_on`.
  """
  def calendar_rows(assigns, subscriptions) do
    native = %{
      key: "native",
      label: (assigns.current_user_record && assigns.current_user_record.name) || "You",
      note: "your Burrow calendar",
      kind: "native"
    }

    # v7 names this filter "Calls" (stage 5 review); the key stays
    # "meetings" so saved filter state keeps working.
    meetings = %{
      key: "meetings",
      label: "Calls",
      note: "Events with a Burrow call",
      kind: "meeting"
    }

    external =
      Enum.map(
        subscriptions,
        &%{key: "ext:" <> &1.id, label: &1.name, note: external_note(&1), kind: "external"}
      )

    [native] ++ if(assigns.meetings_on, do: [meetings], else: []) ++ external
  end

  # A partial calendar must not look complete in the list pane either.
  defp external_note(sub) do
    if Platform.Calendar.Subscriptions.complete?(sub),
      do: "read-only · iCal",
      else: "read-only · iCal · " <> skipped_text(sub.skipped_count)
  end

  # The failure line names the project the press used. `attempt` gives
  # each failure its own line, so a second failure moves focus to Try
  # again again.
  defp meet_now_failed(socket, project_id) do
    project =
      Enum.find(socket.assigns.meet_now_projects, &(&1.id == project_id)) ||
        Platform.Tasks.get_project(project_id)

    attempt =
      case socket.assigns.meet_now_failure do
        %{attempt: n} -> n + 1
        _ -> 1
      end

    assign(socket, :meet_now_failure, %{
      project_id: project_id,
      project_name: (project && project.name) || "this project",
      attempt: attempt
    })
  end

  # The project a plain press uses, re-read when a meeting appears, moves
  # or goes, so the button never names a stale default.
  defp refresh_meet_now_default(%{assigns: %{meet_now_projects: [_ | _]}} = socket),
    do:
      assign(
        socket,
        :meet_now_default_id,
        Platform.Mobile.AppEntities.default_meeting_project_id(socket.assigns.current_user_record)
      )

  defp refresh_meet_now_default(socket), do: socket

  # Which project a Meet now press starts its room in. With a `project_id`
  # the id must be one of the viewer's own projects; without one it is the
  # default project.
  defp meet_now_project_id(user, %{"project_id" => requested}) do
    own? =
      is_binary(requested) and
        Enum.any?(Platform.Tasks.list_projects_for_user(user), &(&1.id == requested))

    if own?, do: {:ok, requested}, else: {:error, :not_your_project}
  end

  defp meet_now_project_id(user, _params) do
    case Platform.Mobile.AppEntities.default_meeting_project_id(user) do
      nil -> {:error, :no_project}
      project_id -> {:ok, project_id}
    end
  end

  def where_options(spaces, projects),
    do:
      [{"Only you", "private"}] ++
        Enum.map(spaces, &{"#" <> &1.name, "space:" <> &1.id}) ++
        Enum.map(projects, &{&1.name, "project:" <> &1.id})

  # ── Calendar v4 data (prototype 01a178d2 v4, app.js) ──────────────────

  @first_hour 7
  @last_hour 21
  @hour_px 48

  @doc "The week grid's hour window, 07:00 to 21:00 (app.js `H0`/`H1`)."
  def hour_window, do: {@first_hour, @last_hour}
  def hour_px, do: @hour_px
  def grid_px, do: (@last_hour - @first_hour) * @hour_px

  @doc "Which calendar row an entry belongs to; the toggles key on this."
  def calendar_key(%{kind: :meeting}), do: "meetings"

  def calendar_key(%{kind: :external, id: id}),
    do: "ext:" <> (id |> String.split(":", parts: 2) |> hd())

  def calendar_key(_), do: "native"

  def shown?(shown, key), do: Map.get(shown, key, true)

  @doc "The chip kind: native, meeting, external or tentative."
  def chip_kind(%{kind: :event, event: %{tentative: true}}), do: "tentative"
  def chip_kind(%{kind: :event}), do: "native"
  def chip_kind(%{kind: :meeting}), do: "meeting"
  def chip_kind(%{kind: :external}), do: "external"

  def live?(%{kind: :meeting, meeting: %{status: "live"}}), do: true
  def live?(_), do: false

  @doc "A meeting entry that was called off (task 01a19e7f stage 4)."
  def cancelled?(%{kind: :meeting, meeting: %{status: "cancelled"}}), do: true
  def cancelled?(_), do: false

  @doc "The title a chip shows: the hold's own title, never the list prefix."
  def chip_title(%{kind: :event, event: %{title: title}}) when is_binary(title), do: title
  def chip_title(%{title: title}), do: title || ""

  @doc "`Mon 26 Oct`, the prototype's `dateLabel`."
  def day_label(date), do: Calendar.strftime(date, "%a %-d %b")

  def hm(minute), do: pad(div(minute, 60)) <> ":" <> pad(rem(minute, 60))
  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc """
  The details' recurrence line (app.js `recLabel`): `Every day`, `Weekly on
  Tuesday`, `Monthly on day 26`; a PR #51 custom rule reads `Every 2 weeks,
  3 times` or `…, until Mon 30 Nov`. nil when the event does not repeat.
  """
  def recurrence_label(%{recurrence: rule} = event) do
    case Platform.Calendar.Recurrence.parse(rule) do
      {:ok, %{frequency: freq, interval: interval, count: count, until: until}} ->
        local = event.starts_at && DateTime.shift_zone!(event.starts_at, event.time_zone)

        base =
          case {freq, interval} do
            {"DAILY", 1} -> "Every day"
            {"WEEKLY", 1} when not is_nil(local) -> "Weekly on " <> Calendar.strftime(local, "%A")
            {"WEEKLY", 1} -> "Weekly"
            {"MONTHLY", 1} when not is_nil(local) -> "Monthly on day #{local.day}"
            {"MONTHLY", 1} -> "Monthly"
            {"DAILY", n} -> "Every #{n} days"
            {"WEEKLY", n} -> "Every #{n} weeks"
            {"MONTHLY", n} -> "Every #{n} months"
          end

        base <>
          if(count, do: ", #{count} times", else: "") <>
          if(until, do: ", until #{day_label(until)}", else: "")

      _ ->
        nil
    end
  end

  def recurrence_label(_), do: nil

  @doc """
  An entry's local minutes on `date`, clipped to that day: `{start, end}`
  with end up to 1440. A missing end reads as 30 minutes.
  """
  def day_minutes(entry, date, zone) do
    {from, to} = CalendarWindow.day_bounds(date, zone)
    ends_at = entry.ends_at || DateTime.add(entry.starts_at, 1800)

    first =
      if DateTime.compare(entry.starts_at, from) == :gt,
        do: local_minute(entry.starts_at, zone),
        else: 0

    last =
      if DateTime.compare(ends_at, to) == :lt,
        do: local_minute(ends_at, zone),
        else: 1440

    {first, max(last, first)}
  end

  defp local_minute(at, zone) do
    local = DateTime.shift_zone!(at, zone)
    local.hour * 60 + local.minute
  end

  @doc "Entries that overlap `date` in `zone`."
  def entries_on(entries, date, zone) do
    {from, to} = CalendarWindow.day_bounds(date, zone)

    Enum.filter(entries, fn entry ->
      DateTime.compare(entry.starts_at, to) == :lt and
        DateTime.compare(entry.ends_at || DateTime.add(entry.starts_at, 1800), from) == :gt
    end)
  end

  @doc """
  The timed chips of one day column, laid out like app.js `dayColumn`:
  px offsets from 07:00 at 48px an hour, at least 22px tall, compact
  (title only) under 34px, and overlap lanes side by side. Every chip in a
  day shares the day's lane count, as `lanes()` does.
  """
  def day_chips(entries, date, zone) do
    window_start = @first_hour * 60
    window_end = @last_hour * 60

    placed =
      entries_on(entries, date, zone)
      |> Enum.reject(& &1.all_day)
      |> Enum.map(fn entry ->
        {first, last} = day_minutes(entry, date, zone)
        %{entry: entry, date: date, s: first, e: last}
      end)
      |> Enum.sort_by(&{&1.s, -&1.e})

    {placed, columns} =
      Enum.map_reduce(placed, [], fn chip, columns ->
        case Enum.find_index(columns, &(&1 <= chip.s)) do
          nil -> {Map.put(chip, :lane, length(columns)), columns ++ [chip.e]}
          lane -> {Map.put(chip, :lane, lane), List.replace_at(columns, lane, chip.e)}
        end
      end)

    lanes = max(length(columns), 1)

    Enum.map(placed, fn chip ->
      top_min = chip.s |> max(window_start) |> min(window_end)
      top = min((top_min - window_start) / 60 * @hour_px, grid_px() - 22)
      height = max(22, (min(chip.e, window_end) - top_min) / 60 * @hour_px - 2)

      Map.merge(chip, %{
        lanes: lanes,
        top: top,
        height: height,
        compact: height < 34,
        # `lanes` is the DAY's lane count, so it says nothing about this
        # block: a block that overlaps nothing still gets 1/lanes of the
        # column. `overlapped` is per block (task 01a19e7f stage 5).
        overlapped: overlaps_another?(chip, placed)
      })
    end)
  end

  defp overlaps_another?(chip, placed) do
    Enum.any?(placed, fn other ->
      other != chip and other.s < chip.e and chip.s < other.e
    end)
  end

  @doc "The now line's px offset in today's column, or nil outside 07–21."
  def now_top(zone) do
    minute = local_minute(DateTime.utc_now(), zone)

    if minute >= @first_hour * 60 and minute < @last_hour * 60,
      do: (minute - @first_hour * 60) / 60 * @hour_px,
      else: nil
  end

  @doc "The chip's aria-label (app.js `chipLabel`)."
  def chip_label(entry, date, first, last) do
    kind =
      case chip_kind(entry) do
        "meeting" -> "Meeting"
        "external" -> "External, read-only"
        "tentative" -> "Tentative hold by " <> (entry[:agent] || "an agent")
        _ -> "Event"
      end

    "#{kind}: #{chip_title(entry)}, #{day_label(date)} #{hm(first)} to #{hm(last)}"
  end

  @doc "The external calendar's label up to ` (`, as app.js `chipInner`."
  def external_label(%{subscription: name}) when is_binary(name),
    do: name |> String.split(" (", parts: 2) |> hd()

  def external_label(_), do: ""

  def busy?(%{kind: :event, event: %{visibility: "busy"}}), do: true
  def busy?(_), do: false

  def recurring?(%{kind: :event, event: %{recurrence: rule}}) when rule not in [nil, ""],
    do: true

  def recurring?(_), do: false

  @doc "The month grid's dates: whole weeks from the Monday on or before the 1st."
  def month_days(date) do
    first = Date.beginning_of_month(date)
    start = Date.beginning_of_week(first)
    last = Date.end_of_month(first)
    weeks = div(Date.diff(last, start), 7) + 1
    Enum.map(0..(weeks * 7 - 1), &Date.add(start, &1))
  end

  @doc "The mini month's 6 weeks (app.js `miniMonth`)."
  def mini_days(month) do
    start = month |> Date.beginning_of_month() |> Date.beginning_of_week()
    Enum.map(0..41, &Date.add(start, &1))
  end

  def week_days(date) do
    monday = Date.beginning_of_week(date)
    Enum.map(0..6, &Date.add(monday, &1))
  end

  @doc "`Oct 26 – Nov 1, 2026` (cross-month) or `Oct 5 – 11, 2026`."
  def range_label("month", cursor, _), do: Calendar.strftime(cursor, "%B %Y")

  def range_label(_, cursor, _) do
    monday = Date.beginning_of_week(cursor)
    sunday = Date.add(monday, 6)

    tail =
      if sunday.month != monday.month,
        do: Calendar.strftime(sunday, "%b %-d"),
        else: Integer.to_string(sunday.day)

    "#{Calendar.strftime(monday, "%b %-d")} – #{tail}, #{sunday.year}"
  end

  def phone_range_label("month", cursor, _), do: Calendar.strftime(cursor, "%B %Y")
  def phone_range_label(_, _, sel_day), do: Calendar.strftime(sel_day, "%B %Y")

  defp shift_month(date, sign) do
    base = Date.beginning_of_month(date)

    if sign == 1,
      do: Date.add(base, Date.days_in_month(base)),
      else: Date.add(base, -1) |> Date.beginning_of_month()
  end

  defp agent_grant_form(grant, agent_id) do
    fields =
      for field <- ~w(read read_private create move preapprove)a, into: %{} do
        {Atom.to_string(field),
         not is_nil(grant) and is_nil(grant.revoked_at) and Map.get(grant, field, false)}
      end

    to_form(Map.put(fields, "agent_id", agent_id), as: :grant)
  end
end
