defmodule PlatformWeb.ChatLiveSpaceGoalTest do
  @moduledoc """
  The Goal pill in a space's settings (task 01a2cdeb-95e6 stage 4), in the
  phone sheet and the desktop panel: what each viewer reads in each state, that
  the server refuses a forged event whatever was drawn, and that a draft stays
  in its space.

  The rules are `Platform.SpaceGoals`' and tested there; the sliders' client
  code in assets/test/hooks/goal_slider.test.js. LiveViewTest runs none of it.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.InsightFixtures, only: [person!: 0, person!: 2]

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Policy
  alias Platform.SpaceGoals.Setting
  alias Platform.TenancyFixtures

  @text "Find three dinner recipes"
  @panel ~s(#details-panel [data-page="goal"])

  defmodule Claims do
    @moduledoc false
    def claims_space_goal?(id), do: id == Application.get_env(:platform, :space_goal_test_claim)
    def rail_items, do: [%{key: :meals, label: "Meals", path: "/m/meals", hero_icon: "hero-flag"}]
  end

  defmodule NamelessClaims do
    @moduledoc false
    def claims_space_goal?(id), do: id == Application.get_env(:platform, :space_goal_test_claim)
  end

  setup %{conn: conn} do
    admin = TenancyFixtures.root_admin!()
    space = space!("channel")
    leader = agent!("Lead")
    seat!(space, "user", admin.id)
    seat!(space, "agent", leader.id)
    %{conn: conn, admin: admin, by: {:user, admin.id}, space: space, leader: leader}
  end

  # ── fixtures ─────────────────────────────────────────────────────────

  defp n, do: System.unique_integer([:positive])

  defp space!(kind, attrs \\ %{}) do
    n = n()

    base = %Space{
      kind: kind,
      name: if(kind == "channel", do: "meals-#{n}"),
      slug: if(kind == "channel", do: "meals-#{n}"),
      org_id: TenancyFixtures.acme_org_id()
    }

    Repo.insert!(struct!(base, attrs))
  end

  defp agent!(name, attrs \\ %{}) do
    n = n()

    owner =
      Repo.insert!(%User{
        email: "goal-pill-#{n}@example.com",
        name: "Owner #{n}",
        oidc_sub: "oidc-goal-pill-#{n}"
      })

    runtime =
      Repo.insert!(%AgentRuntime{
        runtime_id: "goal-pill-rt-#{n}",
        owner_user_id: owner.id,
        status: "active"
      })

    agent = %Agent{
      slug: "goal-pill-#{n}",
      name: name,
      status: "active",
      runtime_type: "external",
      runtime_id: runtime.id
    }

    Repo.insert!(struct!(agent, attrs))
  end

  defp seat!(space, type, id) do
    Repo.insert!(%Participant{
      space_id: space.id,
      participant_type: type,
      participant_id: id,
      role: "member",
      display_name: "Seat",
      joined_at: DateTime.utc_now()
    })
  end

  defp set!(ctx, attrs \\ %{}) do
    attrs = Map.merge(%{text: @text, leader_agent_id: ctx.leader.id}, attrs)
    {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, attrs)
    goal
  end

  defp everyone!(ctx), do: {:ok, _} = Policy.update(ctx.admin, %{who_can_set: "everyone"})
  defp row(space), do: Repo.get_by(Setting, space_id: space.id)

  defp stored(space),
    do: {Repo.reload!(space).goal, Repo.reload!(space).leader_agent_id, row(space)}

  # ── driving ──────────────────────────────────────────────────────────

  defp visit(conn, user, space, params \\ %{}) do
    path = "/chat/#{Chat.space_path_segment(space)}"

    {:ok, view, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(current_user_id: user.id)
      |> put_connect_params(params)
      |> live(path)

    view
  end

  defp open(conn, user, space, params \\ %{}) do
    view = visit(conn, user, space, params)
    render_click(view, "details_open", %{"page" => "goal"})
    view
  end

  defp nodes(view, selector, scope \\ @panel),
    do: view |> render() |> Floki.parse_document!() |> Floki.find("#{scope} #{selector}")

  defp role(view, role), do: nodes(view, ~s([data-role="space-goal-#{role}"]))

  defp words(nodes),
    do: nodes |> Floki.text(sep: " ") |> String.replace(~r/\s+/, " ") |> String.trim()

  defp says(view, role), do: view |> role(role) |> words()
  defp classes([node]), do: [node] |> Floki.attribute("class") |> hd() |> String.split()
  defp page(view), do: view |> nodes("") |> words()

  defp press(view, role),
    do: view |> element(~s(#{@panel} [data-role="space-goal-#{role}"])) |> render_click()

  defp goal_form(view, params), do: form(view, ~s(#{@panel} form), %{goal: params})
  defp draft(view), do: :sys.get_state(view.pid).socket.assigns.space_goal.form.draft

  defp params(space, attrs),
    do: %{"goal" => Map.merge(%{"space_id" => space.id, "text" => @text}, attrs)}

  # ── where the pill is ────────────────────────────────────────────────

  describe "the pill" do
    test "sits between Videos and Space in a channel, a group and a DM, on both surfaces", ctx do
      for kind <- ~w(channel group dm) do
        space = space!(kind)
        seat!(space, "user", ctx.admin.id)
        view = open(ctx.conn, ctx.admin, space)
        render_click(view, "open_space_sheet", %{})

        for scope <- ["#details-panel", "#space-sheet"] do
          tabs = nodes(view, ~s([role="tab"]), scope)
          assert Enum.map(tabs, &words([&1])) == ~w(All Canvases Files Sites Videos Goal Space)
        end

        assert [pill] = nodes(view, ~s([role="tab"][aria-selected="true"]), "#details-panel")
        assert words([pill]) == "Goal"
      end
    end

    test "is in no other kind of space, which cannot be asked for it either", ctx do
      for kind <- ~w(execution meeting) do
        space = space!(kind, %{name: "Other", slug: "other-#{n()}"})
        seat!(space, "user", ctx.admin.id)
        view = visit(ctx.conn, ctx.admin, space)
        render_click(view, "details_open", %{"page" => "space"})

        assert nodes(view, ~s([data-seg="space"]), "#details-panel") != []
        assert nodes(view, ~s([data-seg="goal"]), "#details-panel") == []
        assert nodes(view, ~s([data-role="details-goal"]), "#details-panel") == []

        render_click(view, "details_page", %{"page" => "goal"})
        assert nodes(view, "") == []
      end
    end

    test "needs no flag", ctx do
      previous = Application.get_env(:platform, :agents_goal_surface)
      Application.put_env(:platform, :agents_goal_surface, false)
      on_exit(fn -> Application.put_env(:platform, :agents_goal_surface, previous) end)
      assert ctx.conn |> open(ctx.admin, ctx.space) |> role("new") != []
    end

    test "the Goal row previews the goal and opens the pill", ctx do
      view = visit(ctx.conn, ctx.admin, ctx.space)
      render_click(view, "details_open", %{"page" => "space"})

      assert view |> nodes(~s([data-role="details-goal"]), "#details-panel") |> words() ==
               "Goal Add a goal"

      set!(ctx)

      assert view |> nodes(~s([data-role="details-goal"]), "#details-panel") |> words() ==
               "Goal #{@text}"

      view |> element(~s(#details-panel [data-role="details-goal"])) |> render_click()
      assert says(view, "text") =~ @text
    end

    test "the sheet and the panel can both show it, and no id is there twice", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      render_click(view, "open_space_sheet", %{})
      render_click(view, "space_sheet_page", %{"page" => "goal"})
      render_click(view, "space_goal_clear_ask", %{})

      doc = view |> render() |> Floki.parse_document!()
      assert Floki.find(doc, ~s(form[data-role="space-goal-form"])) |> length() == 2
      assert Floki.find(doc, "#space-goal-clear") |> length() == 1
      ids = doc |> Floki.find("[id]") |> Floki.attribute("id")
      assert ids -- Enum.uniq(ids) == []
    end

    test "a panel left open on Goal shows Space where there is no goal", ctx do
      view = open(ctx.conn, ctx.admin, ctx.space)
      other = space!("execution", %{name: "Work", slug: "work-#{n()}"})
      seat!(other, "user", ctx.admin.id)
      render_patch(view, "/chat/#{Chat.space_path_segment(other)}")
      assert :sys.get_state(view.pid).socket.assigns.details_panel == :space
    end
  end

  # ── a new goal ───────────────────────────────────────────────────────

  describe "a new goal" do
    test "from the offer to the stored goal", ctx do
      view = open(ctx.conn, ctx.admin, ctx.space)

      assert says(view, "empty") ==
               "No goal in this channel yet. A goal gives one agent here an outcome to keep working toward, with regular check-ins."

      assert says(view, "new") == "Set a goal for this channel"
      press(view, "new")

      assert [input] = nodes(view, ~s(input[name="goal[text]"]))
      assert Floki.attribute(input, "placeholder") == ["Close backlog items"]

      assert nodes(view, ~s(select[name="goal[leader]"] option[selected])) |> words() ==
               "Choose an agent…"

      assert page(view) =~
               "Only agents in this space. The leader is the one who gets the check-ins."

      assert page(view) =~ "Every day"
      assert page(view) =~ "About 1 check-in a day"
      assert page(view) =~ "Normal 50 of 100"
      assert page(view) =~ "When an agent has more than one goal due, the higher one goes first."
      assert page(view) =~ "Paused until a leader is chosen."
      assert nodes(view, ~s(button[type="submit"])) |> words() == "Save goal"
      assert says(view, "reset") == "Cancel"
      assert role(view, "dirty") == []

      view |> goal_form(%{text: @text, leader: ctx.leader.id, priority: 85}) |> render_submit()

      assert {@text, leader_id, %{mode: :every, every_minutes: 1440, priority: 85}} =
               stored(ctx.space)

      assert leader_id == ctx.leader.id
      assert says(view, "text") == "#{@text} · checked daily"
      assert says(view, "leader") == "L Lead leads"
      assert says(view, "notice") == "Goal saved."
      assert says(view, "set-by") =~ "#{ctx.admin.name} · Today,"
      assert says(view, "last") == "Not yet No Next line yet"
      assert nodes(view, ~s(button[type="submit"])) |> words() == "Save changes"
      assert says(view, "reset") == "Undo changes"
    end

    test "says conversation in a DM and a group", ctx do
      for kind <- ~w(group dm) do
        space = space!(kind)
        seat!(space, "user", ctx.admin.id)
        view = open(ctx.conn, ctx.admin, space)
        assert says(view, "empty") =~ "No goal in this conversation yet."
        assert says(view, "new") == "Set a goal for this conversation"
        press(view, "new")
        assert page(view) =~ "No agents in this space yet. Add one first."
      end
    end

    test "a missing text and a missing leader are said at their field, and what was typed stays",
         ctx do
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "new")

      view |> goal_form(%{text: "  "}) |> render_submit()
      assert [error] = role(view, "error")

      assert {words([error]), Floki.attribute(error, "data-field")} ==
               {"Write the goal first.", ["text"]}

      assert nodes(view, ~s(input[name="goal[text]"][aria-invalid="true"])) != []

      # It goes as soon as there is a text.
      view |> goal_form(%{text: @text}) |> render_change()
      assert role(view, "error") == []
      view |> goal_form(%{text: @text}) |> render_submit()
      assert says(view, "error") == "Choose an agent to lead this goal."
      assert nodes(view, ~s(input[name="goal[text]"])) |> Floki.attribute("value") == [@text]
      assert stored(ctx.space) == {nil, nil, nil}
    end

    test "cancelling goes back to the offer", ctx do
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "new")
      view |> goal_form(%{text: @text}) |> render_change()
      assert says(view, "dirty") == "Unsaved changes"
      press(view, "reset")
      assert role(view, "new") != []
      assert role(view, "form") == []
    end

    test "an agent that can't receive check-ins is listed and can't be chosen", ctx do
      deaf = agent!("Deaf", %{runtime_type: "built_in", runtime_id: nil})
      away = agent!("Away", %{status: "paused"})
      for a <- [deaf, away], do: seat!(ctx.space, "agent", a.id)
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "new")

      assert view |> nodes("select option[disabled]") |> Enum.map(&words([&1])) ==
               ["Away (paused)", "Deaf (can't receive check-ins)"]

      render_submit(view, "space_goal_save", params(ctx.space, %{"leader" => deaf.id}))
      assert says(view, "error") == "That agent can't receive check-ins. Choose another one."
      assert stored(ctx.space) == {nil, nil, nil}
    end
  end

  # ── a one-agent DM ───────────────────────────────────────────────────

  test "a one-to-one DM locks its agent as leader, also against a forged one", ctx do
    dm = space!("dm")
    other = agent!("Other")
    seat!(dm, "user", ctx.admin.id)
    seat!(dm, "agent", ctx.leader.id)
    view = open(ctx.conn, ctx.admin, dm)
    press(view, "new")

    assert nodes(view, ~s(select[name="goal[leader]"][disabled] option[selected])) |> words() ==
             "Lead"

    assert page(view) =~
             "Locked: in a one-to-one DM, the agent you are talking to leads the goal."

    render_submit(view, "space_goal_save", params(dm, %{"leader" => other.id}))

    assert says(view, "error") ==
             "In a one-to-one DM, the agent you are talking to leads the goal."

    assert stored(dm) == {nil, nil, nil}

    # The disabled field sends nothing, and the goal has its leader all the same.
    render_submit(view, "space_goal_save", params(dm, %{}))
    leader_id = ctx.leader.id
    assert {@text, ^leader_id, %{}} = stored(dm)
  end

  # ── changing it ──────────────────────────────────────────────────────

  describe "an editor" do
    test "changes the rhythm by its position, and undoes what is not saved", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      view |> goal_form(%{cadence: "690"}) |> render_change()

      assert page(view) =~ "About 6 check-ins a day"
      assert says(view, "dirty") == "Unsaved changes"
      # Only the form: the goal is still what is stored.
      assert says(view, "next") =~ "Every day · Normal"

      press(view, "reset")
      assert role(view, "dirty") == []
      assert nodes(view, ~s(input[name="goal[cadence]"])) |> Floki.attribute("value") == ["913"]

      view |> goal_form(%{cadence: "690"}) |> render_submit()
      assert row(ctx.space).every_minutes == 240
      assert says(view, "text") == "#{@text} · checked every 4 h"
      assert says(view, "set-by") =~ "Last changed by #{ctx.admin.name}"
    end

    # The field is a single line: a browser drops a line break from its value
    # and puts nothing in its place. LiveViewTest doesn't, so this does.
    test "a changed priority leaves the words of a two-line goal apart", ctx do
      save_priority = fn priority ->
        view = open(ctx.conn, ctx.admin, ctx.space)
        [value] = view |> nodes(~s(input[name="goal[text]"])) |> Floki.attribute("value")
        in_field = String.replace(value, ["\r", "\n"], "")
        view |> goal_form(%{"text" => in_field, "priority" => priority}) |> render_submit()
        {Repo.reload!(ctx.space).goal, row(ctx.space).priority}
      end

      {:ok, _} =
        SpaceGoals.set({:agent, ctx.leader.id}, ctx.space.id, %{text: "Find leads\nuntil Friday"})

      assert save_priority.("70") == {"Find leads until Friday", 70}

      # Stored before goals were one line.
      Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.space), goal: "Old goal\nfrom before"))
      assert save_priority.("30") == {"Old goal from before", 30}
    end

    test "checks in once a day at a time of their own zone, or not at all", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space, %{"timezone" => "Asia/Tokyo"})

      view |> goal_form(%{mode: "daily"}) |> render_change()
      assert nodes(view, ~s(input[name="goal[cadence]"])) == []
      assert page(view) =~ "in your time zone"
      assert nodes(view, ~s(select[name="goal[hour]"] option)) |> length() == 24
      assert nodes(view, ~s(select[name="goal[hour]"] option[selected])) |> words() == "9:00 AM"

      view |> goal_form(%{mode: "daily", hour: "7"}) |> render_submit()
      assert %{mode: :daily, at_hour_utc: 7} = row(ctx.space)
      assert says(view, "next") =~ "Once a day at 4:00 PM · Normal"

      view |> goal_form(%{mode: "off"}) |> render_submit()
      assert row(ctx.space).mode == :off
      assert says(view, "text") == "#{@text} · not checked automatically"

      assert says(view, "preview-line") ==
               "Agents will not check progress on this goal until you turn it back on."
    end

    test "a goal that is due says whom it waits for", ctx do
      set!(ctx)
      past = DateTime.add(DateTime.utc_now(), -60)
      ctx.space |> row() |> Ecto.Changeset.change(next_check_at: past) |> Repo.update!()
      view = open(ctx.conn, ctx.admin, ctx.space)
      assert says(view, "preview-line") == "Due now, waiting for Lead"
      assert says(view, "next") =~ "Due now, waiting for Lead"
    end

    test "sees what the leader gets, in the page", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      assert says(view, "preview") == "See what Lead gets at a check-in"
      assert nodes(view, ~s([data-role="space-goal-agent-message"][hidden])) != []
      press(view, "preview")
      assert nodes(view, ~s([data-role="space-goal-agent-message"][hidden])) == []
      shown = view |> role("agent-message") |> Floki.text()
      assert shown == SpaceGoals.preview_prompt(ctx.space.id, ctx.by)
      assert shown =~ @text
      press(view, "preview")
      assert says(view, "agent-message") == ""
    end

    test "the leader's last Next: line, and a setter nobody recorded", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      seat = Repo.get_by!(Participant, space_id: ctx.space.id, participant_id: ctx.leader.id)

      message =
        Repo.insert!(%Message{
          space_id: ctx.space.id,
          participant_id: seat.id,
          author_agent_id: ctx.leader.id,
          author_participant_type: "agent",
          content: "Two found.\nNext: the third one"
        })

      # The leader's message brings its line in without a reload.
      send(view.pid, {:new_message, message})
      assert says(view, "last") =~ "Lead: Next: the third one"

      ctx.space
      |> row()
      |> Ecto.Changeset.change(set_by_type: nil, set_by_id: nil, set_at: nil)
      |> Repo.update!()

      view = open(ctx.conn, ctx.admin, ctx.space)
      assert says(view, "set-by") == "Not recorded"
    end

    test "an agent that set the goal carries its badge", ctx do
      {:ok, _} = SpaceGoals.set({:agent, ctx.leader.id}, ctx.space.id, %{text: @text})
      view = open(ctx.conn, ctx.admin, ctx.space)
      assert says(view, "set-by") =~ "Lead agent · Today,"
    end
  end

  # ── paused ───────────────────────────────────────────────────────────

  describe "a paused goal says why" do
    test "no leader, an archived one and one that left", ctx do
      {:ok, _} = SpaceGoals.set(ctx.by, ctx.space.id, %{text: @text})
      view = open(ctx.conn, ctx.admin, ctx.space)
      assert says(view, "leader") == "No leader · paused Pick a leader to resume check-ins."
      assert nodes(view, ~s([data-role="space-goal-check-in"][disabled])) != []
      assert says(view, "preview") == "See what the leader gets at a check-in"

      set!(ctx)
      ctx.leader |> Ecto.Changeset.change(status: "archived") |> Repo.update!()
      view = open(ctx.conn, ctx.admin, ctx.space)

      assert says(view, "leader") ==
               "No leader · paused Lead was archived. Pick a new leader to resume check-ins."

      assert nodes(view, ~s(select[name="goal[leader]"] option[selected])) |> words() ==
               "Choose an agent…"

      press(view, "clear")

      assert view
             |> nodes(~s([data-role="space-goal-clear-text"]), "#space-goal-clear")
             |> words() =~
               "Its check-ins are already paused."

      ctx.leader |> Repo.reload!() |> Ecto.Changeset.change(status: "active") |> Repo.update!()

      Repo.delete!(
        Repo.get_by!(Participant, space_id: ctx.space.id, participant_id: ctx.leader.id)
      )

      view = open(ctx.conn, ctx.admin, ctx.space)

      assert says(view, "leader") ==
               "No leader · paused Lead left this space. Pick a new leader to resume check-ins."
    end

    test "a leader that is there and can't be reached keeps its face", ctx do
      set!(ctx)

      cases = [
        {%{status: "paused"}, "Lead is paused. Check-ins resume when it is active again."},
        {%{status: "active", runtime_type: "built_in"},
         "Lead can't receive check-ins. They resume when it can, or with another leader."}
      ]

      for {change, words} <- cases do
        ctx.leader |> Repo.reload!() |> Ecto.Changeset.change(change) |> Repo.update!()
        view = open(ctx.conn, ctx.admin, ctx.space)
        assert says(view, "leader") == "L Lead leads Paused #{words}"
        assert says(view, "next") =~ "Check-ins are paused."
      end
    end
  end

  # ── a module runs the check-ins ──────────────────────────────────────

  test "a claimed space names the module that runs its check-ins, by the module's own name",
       ctx do
    set!(ctx)
    previous = Application.fetch_env(:platform, :extensions)

    on_exit(fn ->
      Application.delete_env(:platform, :space_goal_test_claim)

      case previous do
        {:ok, value} -> Application.put_env(:platform, :extensions, value)
        :error -> Application.delete_env(:platform, :extensions)
      end
    end)

    for {module, words} <- [
          {Claims, "Check-ins for this space are run by the Meals module."},
          {NamelessClaims, "Check-ins for this space are run by a module of this install."}
        ] do
      # Read through the function: these fixtures are not whole extensions, so
      # the page is rendered with them only while it reads the goal.
      Application.put_env(:platform, :space_goal_test_claim, ctx.space.id)
      Application.put_env(:platform, :extensions, [module])
      name = Platform.Extensions.space_goal_claimed_by(ctx.space.id)
      goal = SpaceGoals.get(ctx.space.id, viewer: ctx.by)
      Application.put_env(:platform, :extensions, [])
      assert goal.state == :claimed

      html =
        rendered_page(%{
          goal: goal,
          can_edit?: true,
          claimed_by: name,
          leaders: SpaceGoals.leader_options(ctx.space)
        })

      assert html |> Floki.find(~s([data-role="space-goal-claimed"])) |> words() == words
      assert Floki.find(html, ~s([data-role="space-goal-check-in"][disabled])) != []
      assert Floki.find(html, ~s(input[type="range"][disabled])) |> length() == 2
      assert Floki.find(html, ~s([data-role="space-goal-preview-line"])) == []
      refute Floki.text(html) =~ "Goals module"
    end

    assert Platform.Extensions.space_goal_claimed_by(Ecto.UUID.generate()) == nil
  end

  # The page alone, on a state no fixture can bring about in a whole chat.
  defp rendered_page(state) do
    alias PlatformWeb.ChatLive.SpaceGoalForm

    state =
      Map.merge(
        %{
          space_id: "space",
          loaded?: true,
          goal: nil,
          can_edit?: false,
          who_can_set: "admins",
          archived?: false,
          claimed_by: nil,
          measurement: nil,
          next: nil,
          leaders: %{locked?: false, options: []},
          projects: %{locked?: false, options: [], unlisted: nil},
          form: nil,
          error: nil,
          notice: nil,
          cleared?: false,
          checking?: false,
          clearing?: false,
          preview: nil
        },
        state
      )

    state =
      if state.can_edit?,
        do: %{state | form: SpaceGoalForm.new(SpaceGoalForm.draft(state.goal, state.leaders))},
        else: state

    render_component(&PlatformWeb.ChatLive.Partials.SpaceGoalPage.goal_page/1,
      surface: :panel,
      prefix: "details",
      state: state,
      kind: "channel",
      name: "#meals",
      real_name: "meals"
    )
    |> Floki.parse_document!()
  end

  # ── who may, and forged events ───────────────────────────────────────

  describe "someone who may not edit" do
    test "reads the goal without form or buttons, and who could change it", ctx do
      set!(ctx, %{every_minutes: 240, priority: 85})
      member = person!()
      seat!(ctx.space, "user", member.id)
      view = open(ctx.conn, member, ctx.space)

      assert says(view, "text") =~ @text
      assert says(view, "leader") =~ "Lead leads"
      assert says(view, "next") =~ "Every 4 hours · Very high"

      assert says(view, "who") ==
               "Only admins of this install who are in this space can set and change its goal."

      assert nodes(view, "form") == []
      assert nodes(view, "button") == []
    end

    test "reads that there is none, in the page and in the row", ctx do
      member = person!()
      seat!(ctx.space, "user", member.id)
      view = open(ctx.conn, member, ctx.space)
      assert says(view, "none") == "No goal set"
      assert nodes(view, "button") == []
      render_click(view, "details_page", %{"page" => "space"})

      assert view |> nodes(~s([data-role="details-goal"]), "#details-panel") |> words() ==
               "Goal No goal set"
    end

    test "an admin who is not in the space is offered nothing that would be refused", ctx do
      set!(ctx)
      outsider = TenancyFixtures.root_admin!()
      view = open(ctx.conn, outsider, ctx.space)

      # Opening a channel can seat its visitor; this is about one who is not.
      Repo.delete_all(
        from(p in Participant,
          where: p.space_id == ^ctx.space.id and p.participant_id == ^outsider.id
        )
      )

      render_click(view, "details_page", %{"page" => "goal"})
      refute SpaceGoals.can_edit?({:user, outsider.id}, ctx.space)
      assert says(view, "text") =~ @text
      assert nodes(view, "form") == []
      assert nodes(view, "button") == []
    end

    test "an archived space keeps its goal as it is", ctx do
      set!(ctx)

      ctx.space
      |> Repo.reload!()
      |> Ecto.Changeset.change(archived_at: DateTime.utc_now())
      |> Repo.update!()

      view = open(ctx.conn, ctx.admin, ctx.space)
      assert nodes(view, "form") == []
      assert says(view, "who") == "This space is archived, so its goal can't change."
    end
  end

  describe "forged events" do
    # Straight at the socket: nothing of this was ever drawn for these people.
    defp forge(view, space, leader_id) do
      render_submit(view, "space_goal_save", params(space, %{"text" => "Hijacked"}))
      render_submit(view, "space_goal_save", params(space, %{"leader" => leader_id}))
      render_click(view, "space_goal_clear", %{"space_id" => space.id})
      render_click(view, "space_goal_check_in", %{"space_id" => space.id})
      render_async(view)
      render_click(view, "space_goal_clear_ask", %{})
      assert nodes(view, "", "#space-goal-clear") == []
    end

    test "a forged save, leader change and clear are refused on the server, per setting", ctx do
      set!(ctx)
      before = stored(ctx.space)
      next = agent!("Next")
      seat!(ctx.space, "agent", next.id)
      member = person!()
      guest = person!("member", external: true)
      for user <- [member, guest], do: seat!(ctx.space, "user", user.id)

      for user <- [member, guest] do
        forge(open(ctx.conn, user, ctx.space), ctx.space, next.id)
        assert stored(ctx.space) == before
      end

      everyone!(ctx)
      forge(open(ctx.conn, guest, ctx.space), ctx.space, next.id)
      assert stored(ctx.space) == before

      # The same events from the member, who may now.
      view = open(ctx.conn, member, ctx.space)

      render_submit(
        view,
        "space_goal_save",
        params(ctx.space, %{"text" => "Find four", "leader" => next.id})
      )

      assert {"Find four", leader_id, %{changed_by_id: changer}} = stored(ctx.space)
      assert {leader_id, changer} == {next.id, member.id}
      render_click(view, "space_goal_clear", %{"space_id" => ctx.space.id})
      assert stored(ctx.space) == {nil, nil, nil}
    end

    test "a person from another install is refused under both settings", ctx do
      set!(ctx)
      before = stored(ctx.space)
      # Such a person has no account here: a seat of type "system", and a
      # session that names nobody this install knows.
      remote = Ecto.UUID.generate()
      seat!(ctx.space, "system", remote)

      for setting <- ~w(admins everyone) do
        {:ok, _} = Policy.update(ctx.admin, %{who_can_set: setting})
        refute SpaceGoals.can_edit?({:user, remote}, ctx.space)

        for event <- ~w(space_goal_save space_goal_clear) do
          assert forged_as(remote, ctx.space, event) == {:form, forbidden()}
        end

        assert stored(ctx.space) == before
      end
    end

    defp forbidden,
      do: "You can't change this goal. Ask someone who can, or an admin of this install."

    # The hook itself, on a socket for `user_id`: no page opens for somebody
    # without an account, so this is the event without the page.
    defp forged_as(user_id, space, event) do
      socket =
        %Phoenix.LiveView.Socket{
          private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
        }
        |> Phoenix.Component.assign(user_id: user_id, active_space: space)
        |> PlatformWeb.ChatLive.SpaceGoalHooks.attach()
        |> PlatformWeb.ChatLive.SpaceGoalHooks.assign_space(space)
        |> PlatformWeb.ChatLive.SpaceGoalHooks.load()

      [hook] =
        Enum.filter(socket.private.lifecycle.handle_event, &(&1.id == :space_goal_events))

      params = Map.put(params(space, %{"text" => "Hijacked"}), "space_id", space.id)
      {:halt, socket} = hook.function.(event, params, socket)
      socket.assigns.space_goal.error
    end

    test "a member reads who can set a goal, true under either setting, and sees the offer once it is theirs",
         ctx do
      member = person!()
      seat!(ctx.space, "user", member.id)
      assert ctx.conn |> open(member, ctx.space) |> says("who") =~ "Only admins of this install"

      everyone!(ctx)
      assert ctx.conn |> open(member, ctx.space) |> role("new") != []

      guest = person!("member", external: true)
      seat!(ctx.space, "user", guest.id)

      assert ctx.conn |> open(guest, ctx.space) |> says("who") ==
               "Members of this install who are in this space can set and change its goal."
    end

    test "an open page follows the setting", ctx do
      member = person!()
      seat!(ctx.space, "user", member.id)
      set!(ctx)
      view = open(ctx.conn, member, ctx.space)
      assert says(view, "who") =~ "Only admins of this install"
      assert role(view, "form") == []

      everyone!(ctx)
      assert role(view, "form") != []
      {:ok, _} = Policy.update(ctx.admin, %{who_can_set: "admins"})
      assert role(view, "form") == []
      assert says(view, "who") =~ "Only admins of this install"
    end

    test "a save prepared before the setting went back to admins is refused, and says so", ctx do
      everyone!(ctx)
      member = person!()
      seat!(ctx.space, "user", member.id)
      view = open(ctx.conn, member, ctx.space)
      press(view, "new")
      {:ok, _} = Policy.update(ctx.admin, %{who_can_set: "admins"})

      # The form goes with the setting; the save was on its way.
      assert role(view, "form") == []
      render_submit(view, "space_goal_save", params(ctx.space, %{"leader" => ctx.leader.id}))
      assert stored(ctx.space) == {nil, nil, nil}
      assert says(view, "error") == forbidden()
      assert role(view, "new") == []
    end
  end

  # ── another space, another person ────────────────────────────────────

  describe "a draft" do
    test "does not cross to another space, nor does a late save", ctx do
      other = space!("channel")
      seat!(other, "user", ctx.admin.id)
      seat!(other, "agent", ctx.leader.id)
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "new")
      view |> goal_form(%{text: "Typed here", leader: ctx.leader.id}) |> render_change()

      render_patch(view, "/chat/#{other.slug}")
      assert role(view, "new") != []
      refute render(view) =~ "Typed here"
      press(view, "new")
      assert draft(view).text == ""
      assert nodes(view, ~s(input[name="goal[text]"])) |> Floki.attribute("value") == [""]

      # Sent from the first space's form, arriving after the move.
      late = %{"text" => "Typed here", "leader" => ctx.leader.id}
      render_change(view, "space_goal_change", params(ctx.space, late))
      assert draft(view).text == ""
      render_submit(view, "space_goal_save", params(ctx.space, late))
      assert says(view, "error") =~ "Nothing was saved"
      render_click(view, "space_goal_clear", %{"space_id" => ctx.space.id})
      assert {stored(ctx.space), stored(other)} == {{nil, nil, nil}, {nil, nil, nil}}
    end

    test "stays through another person's change, which shows everywhere else", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      view |> goal_form(%{text: "Find four"}) |> render_change()

      someone = TenancyFixtures.root_admin!()
      seat!(ctx.space, "user", someone.id)

      {:ok, _} =
        SpaceGoals.set({:user, someone.id}, ctx.space.id, %{text: "Find five", priority: 90})

      assert says(view, "text") =~ "Find five"
      assert says(view, "set-by") =~ "Last changed by #{someone.name}"
      assert %{text: "Find four", priority: 90} = draft(view)
      assert says(view, "dirty") == "Unsaved changes"

      :ok = SpaceGoals.clear({:user, someone.id}, ctx.space.id)
      assert role(view, "text") == []

      assert nodes(view, ~s(input[name="goal[text]"])) |> Floki.attribute("value") == [
               "Find four"
             ]
    end

    test "survives closing and opening the page again in the same space", ctx do
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "new")
      view |> goal_form(%{text: "Half a goal"}) |> render_change()
      render_click(view, "details_close", %{})
      render_click(view, "details_open", %{"page" => "goal"})
      assert draft(view).text == "Half a goal"
      assert says(view, "dirty") == "Unsaved changes"
    end
  end

  # ── clear and check in ───────────────────────────────────────────────

  describe "clearing" do
    test "asks first, naming the goal and the space", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "clear")

      dialog = fn role ->
        nodes(view, ~s([data-role="space-goal-#{role}"]), "#space-goal-clear")
      end

      assert view |> nodes("h2", "#space-goal-clear") |> words() == "Clear this goal?"
      # As designed: an outlined button, not a filled one, and quiet text.
      assert ~w(btn-outline btn-error) -- classes(dialog.("clear-confirm")) == []
      assert "text-subtle" in classes(dialog.("clear-text"))

      assert words(dialog.("clear-text")) ==
               "“#{@text}” in ##{ctx.space.name}. Lead stops getting check-ins for it at once. Messages in the space stay."

      render_click(view, "space_goal_clear_cancel", %{})
      assert dialog.("clear-text") == []
      assert Repo.reload!(ctx.space).goal == @text

      press(view, "clear")

      view
      |> element(~s(#space-goal-clear [data-role="space-goal-clear-confirm"]))
      |> render_click()

      assert stored(ctx.space) == {nil, nil, nil}
      assert says(view, "cleared") == "Check-ins stopped The goal was cleared."
      assert role(view, "new") != []
    end

    test "Escape closes the dialog and leaves the sheet under it open", ctx do
      set!(ctx)
      view = visit(ctx.conn, ctx.admin, ctx.space)
      render_click(view, "open_space_sheet", %{})
      render_click(view, "space_sheet_page", %{"page" => "goal"})
      render_click(view, "space_goal_clear_ask", %{})

      # Both sheets hear the key, the lower one first.
      render_hook(view, "close_space_sheet", %{})
      render_hook(view, "space_goal_clear_cancel", %{})
      assert nodes(view, "", "#space-goal-clear") == []
      assert :sys.get_state(view.pid).socket.assigns.space_sheet == :goal
      render_hook(view, "close_space_sheet", %{})
      assert :sys.get_state(view.pid).socket.assigns.space_sheet == nil
    end

    test "says so when check-ins were off anyway", ctx do
      set!(ctx, %{mode: :off})
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "clear")

      assert view
             |> nodes(~s([data-role="space-goal-clear-text"]), "#space-goal-clear")
             |> words() =~
               "Its check-ins are already off."
    end
  end

  describe "Check in now" do
    defmodule Capture do
      @moduledoc false
      def handle(%{metadata: %{space_id: space_id}}),
        do: send(Application.get_env(:platform, :space_goal_pill_test_pid), {:sent, space_id})
    end

    setup ctx do
      Application.put_env(:platform, :space_goal_pill_test_pid, self())
      Application.put_env(:platform, :responsibility_router_native_dispatcher, {Capture, :handle})

      on_exit(fn ->
        Application.delete_env(:platform, :responsibility_router_native_dispatcher)
        Application.delete_env(:platform, :space_goal_pill_test_pid)
      end)

      [spec] = Platform.Responsibilities.Handlers.AgentsGoalHeartbeat.register()
      {:ok, _} = Platform.Responsibilities.upsert_by_key(spec)
      runtime = Repo.get!(AgentRuntime, ctx.leader.runtime_id).runtime_id
      on_exit(fn -> RuntimePresence.untrack(runtime) end)
      %{runtime: runtime}
    end

    test "sends one, also with check-ins off, then says it is waiting", ctx do
      set!(ctx, %{mode: :off})
      RuntimePresence.track(ctx.runtime)
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "check-in")
      render_async(view)

      space_id = ctx.space.id
      assert_receive {:sent, ^space_id}, 5_000
      assert says(view, "notice") == "Check-in sent to Lead."
      assert says(view, "last") =~ "Today,"

      press(view, "check-in")
      render_async(view)
      assert says(view, "error") == "Still waiting for a reply to the last check-in."
      refute_receive {:sent, _}, 50
    end

    test "says that the leader is offline", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      press(view, "check-in")
      render_async(view)

      assert says(view, "error") ==
               "The leader is offline, so nothing was sent. Try again when it is back."
    end
  end

  # ── the project ──────────────────────────────────────────────────────

  describe "the project" do
    setup ctx do
      {:ok, project} =
        Platform.Tasks.create_project(%{name: "Kitchen", org_id: TenancyFixtures.acme_org_id()})

      Map.put(ctx, :project, project)
    end

    test "is one of those this person may choose, or all", ctx do
      set!(ctx)
      view = open(ctx.conn, ctx.admin, ctx.space)
      offered = nodes(view, ~s(select[name="goal[project]"] option)) |> Enum.map(&words([&1]))
      assert hd(offered) == "All projects"

      assert Enum.sort(tl(offered)) ==
               ctx.by
               |> SpaceGoals.project_options(ctx.space)
               |> Map.get(:options)
               |> Enum.map(& &1.name)
               |> Enum.sort()

      view |> goal_form(%{project: ctx.project.id}) |> render_submit()
      assert Repo.reload!(ctx.space).metadata["goal_project_id"] == ctx.project.id

      render_submit(
        view,
        "space_goal_save",
        params(ctx.space, %{"project" => Ecto.UUID.generate()})
      )

      assert [error] = role(view, "error")
      assert words([error]) == "That project is not available in this channel's org."
      assert Floki.attribute(error, "data-field") == ["project"]
      assert Repo.reload!(ctx.space).metadata["goal_project_id"] == ctx.project.id

      view |> goal_form(%{project: ""}) |> render_submit()
      refute Map.has_key?(Repo.reload!(ctx.space).metadata, "goal_project_id")
    end

    test "one this person may not see is neither named nor dropped", ctx do
      everyone!(ctx)
      set!(ctx, %{text: "Close backlog items", project_id: ctx.project.id})

      # A member of one sub-org does not see the root org's projects.
      org = Platform.Tenancy.get_org_by_slug!("initech")
      member = person!()

      Repo.update_all(
        from(m in Platform.Tenancy.OrgMembership, where: m.user_id == ^member.id),
        set: [org_id: org.id]
      )

      seat!(ctx.space, "user", member.id)
      view = open(ctx.conn, member, ctx.space)
      assert SpaceGoals.get(ctx.space.id, viewer: {:user, member.id}).project_hidden

      assert nodes(view, ~s(select[name="goal[project]"][disabled])) |> words() ==
               "Unavailable project"

      assert page(view) =~ "This goal counts a project you can't see. Saving leaves it as it is."
      assert role(view, "measurement") == []

      view |> goal_form(%{text: "Close more backlog items"}) |> render_submit()
      assert %{goal: "Close more backlog items", metadata: metadata} = Repo.reload!(ctx.space)
      assert metadata["goal_project_id"] == ctx.project.id
      press(view, "preview")
      refute render(view) =~ "Kitchen"
    end
  end

  # ── masked names ─────────────────────────────────────────────────────

  test "a masked channel name stays masked in the dialog and in the check-in text", ctx do
    org = Platform.Tenancy.get_org_by_slug!("vandelay_ind")
    space = space!("channel", %{name: "vandelay-ind-menu", org_id: org.id})
    seat!(space, "user", ctx.admin.id)
    seat!(space, "agent", ctx.leader.id)
    {:ok, _} = SpaceGoals.set(ctx.by, space.id, %{text: @text, leader_agent_id: ctx.leader.id})
    view = open(ctx.conn, ctx.admin, space)
    press(view, "preview")
    press(view, "clear")

    shown = fn ->
      [nodes(view, ""), nodes(view, "", "#space-goal-clear")]
      |> List.flatten()
      |> Floki.raw_html()
    end

    assert shown.() |> String.split("vandelay-ind-menu") |> length() == 3
    render_click(view, "toggle_mask_names", %{"masked" => "true"})
    Platform.MaskAssertions.refute_name_anywhere(shown.(), "vandelay-ind")
    assert shown.() =~ "workspace"
  end

  # ── what counts ──────────────────────────────────────────────────────

  test "a goal that counts open tasks shows the count, any other shows none", ctx do
    set!(ctx, %{text: "Close backlog items"})
    view = open(ctx.conn, ctx.admin, ctx.space)
    assert says(view, "measurement") =~ "open tasks"
    set!(ctx)
    assert role(view, "measurement") == []
  end
end
