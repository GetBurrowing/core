defmodule PlatformWeb.AdminGoalsLiveTest do
  @moduledoc """
  `/admin/goals` (task 01a2cdeb-95e6 stage 5): what an install admin reads about
  every goal, what a private one does not tell, and that the server refuses what
  the page would not offer. The rules are `Platform.SpaceGoals`' and tested
  there; the form is the Goal pill's (`chat_live_space_goal_test.exs`).
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Platform.InsightFixtures, only: [person!: 1, person!: 2]

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Audit.Event
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.CheckIns
  alias Platform.SpaceGoals.Policy
  alias Platform.SpaceGoals.Setting
  alias Platform.Tenancy.OrgMembership
  alias Platform.TenancyFixtures

  @path "/admin/goals"
  @secret "Plan the surprise party"

  defmodule Claims do
    @moduledoc false
    def claims_space_goal?(id), do: id == Application.get_env(:platform, :space_goal_test_claim)

    def rail_items do
      [
        %{
          key: :meals,
          label: "Meals",
          path: "/m/meals",
          hero_icon: "hero-flag",
          icon: "hero-flag",
          root_only?: false,
          flag: nil,
          section: :more,
          active: :meals,
          match: [],
          description: "",
          order: 90
        }
      ]
    end

    # The navigation round the page asks for the rest.
    required =
      Platform.Extension.behaviour_info(:callbacks) --
        Platform.Extension.behaviour_info(:optional_callbacks)

    for {name, arity} <- required, name != :rail_items do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)) do
        _ = unquote(args)
        []
      end
    end
  end

  setup do
    admin = TenancyFixtures.root_admin!()
    owner = TenancyFixtures.root_admin!()
    %{admin: admin, owner: owner, by: {:user, owner.id}, lead: agent!("Lead")}
  end

  # ── fixtures ─────────────────────────────────────────────────────────

  defp n, do: System.unique_integer([:positive])

  defp agent!(name, attrs \\ %{}) do
    n = n()

    owner =
      Repo.insert!(%User{
        email: "admin-goals-#{n}@example.com",
        name: "Owner #{n}",
        oidc_sub: "oidc-admin-goals-#{n}"
      })

    runtime =
      Repo.insert!(%AgentRuntime{
        runtime_id: "admin-goals-rt-#{n}",
        owner_user_id: owner.id,
        status: "active"
      })

    agent = %Agent{
      slug: "admin-goals-#{n}",
      name: name,
      status: "active",
      runtime_type: "external",
      runtime_id: runtime.id
    }

    Repo.insert!(struct!(agent, attrs))
  end

  defp seat!(space, type, %{id: id} = who) do
    Repo.insert!(%Participant{
      space_id: space.id,
      participant_type: type,
      participant_id: id,
      role: "member",
      display_name: who.name,
      joined_at: DateTime.utc_now()
    })
  end

  # A space with the owner and the leader in it, and its goal, set by the owner.
  # The admin of these tests is in none of them.
  defp goal!(ctx, text, attrs \\ %{}, opts \\ []) do
    n = n()
    kind = opts[:kind] || "channel"
    leader = opts[:leader] || ctx.lead
    name = if kind == "channel", do: "#{opts[:name] || "room"}-#{n}"

    space =
      Repo.insert!(%Space{
        kind: kind,
        name: name,
        slug: name,
        org_id: TenancyFixtures.acme_org_id()
      })

    seat!(space, "user", ctx.owner)
    seat!(space, "agent", leader)

    {:ok, _} =
      SpaceGoals.set(
        ctx.by,
        space.id,
        Map.merge(%{text: text, leader_agent_id: leader.id}, attrs)
      )

    space
  end

  defp row!(space), do: Repo.get_by!(Setting, space_id: space.id)
  defp clock!(space, changes), do: Repo.update!(Ecto.Changeset.change(row!(space), changes))
  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp say!(space, agent, text) do
    seat = Repo.get_by!(Participant, space_id: space.id, participant_id: agent.id)

    {:ok, _} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: seat.id,
        content_type: "text",
        content: text
      })
  end

  defp stored(space) do
    space = Repo.reload!(space)
    {space.goal, space.leader_agent_id, Repo.get_by(Setting, space_id: space.id)}
  end

  # ── driving ──────────────────────────────────────────────────────────

  defp visit(user) do
    build_conn() |> init_test_session(current_user_id: user.id) |> live(@path)
  end

  defp open(user) do
    {:ok, view, _html} = visit(user)
    view
  end

  defp nodes(view, selector),
    do: view |> render() |> Floki.parse_document!() |> Floki.find(selector)

  defp words(nodes),
    do: nodes |> Floki.text(sep: " ") |> String.replace(~r/\s+/, " ") |> String.trim()

  # A cell reads the same in the table and on the phone's card.
  defp cell(view, space, cell) do
    [table, card] =
      for prefix <- ["row", "card"],
          do: view |> nodes("#goal-#{prefix}-#{space.id} [data-cell=#{cell}]") |> words()

    assert String.replace(table, " · ", " ") == String.replace(card, " · ", " ")
    table
  end

  defp listed(view) do
    for row <- nodes(view, "[data-role=goals-table] tbody tr"),
        do: row |> Floki.attribute("data-goal") |> hd()
  end

  defp press(view, space, role),
    do: view |> element("#goal-row-#{space.id} [data-role=goal-#{role}]") |> render_click()

  defp filter(view, params),
    do: view |> form("#goals-filter", %{filter: params}) |> render_change()

  defp flash(view), do: view |> nodes("[role=alert], #flash-info, #flash-error") |> words()

  # ── who may ──────────────────────────────────────────────────────────

  describe "who may open it" do
    test "an install admin; an org admin, a member and a guest are sent away", ctx do
      goal!(ctx, @secret)
      assert {:ok, _view, _html} = visit(ctx.admin)

      org_admin = person!("member")

      Repo.insert!(
        OrgMembership.changeset(%OrgMembership{}, %{
          user_id: org_admin.id,
          org_id: TenancyFixtures.tenant_org_id("initech"),
          role: "admin"
        })
      )

      for user <- [org_admin, person!("member"), person!("member", external: true)] do
        conn = build_conn() |> init_test_session(current_user_id: user.id) |> get(@path)
        assert conn.status in [302, 403, 404]
        refute conn.resp_body =~ @secret
        refute Plug.Conn.get_resp_header(conn, "location") == [@path]
        assert SpaceGoals.list_all({:user, user.id}) == {:error, :forbidden}
      end
    end

    test "a forged event by someone who lost the role changes nothing", ctx do
      space = goal!(ctx, "Keep this")
      before = stored(space)

      events = [
        {"space_goal_clear", %{"space_id" => space.id}},
        {"space_goal_save",
         %{"goal" => %{"space_id" => space.id, "text" => "Forged", "leader" => ctx.lead.id}}},
        {"save_policy", %{"policy" => %{"who_can_set" => "everyone"}}},
        {"space_goal_edit", %{"space_id" => space.id}}
      ]

      for {event, params} <- events do
        former = TenancyFixtures.root_admin!()
        view = open(former)
        if event == "space_goal_save", do: press(view, space, "edit")

        Repo.update_all(from(m in OrgMembership, where: m.user_id == ^former.id),
          set: [role: "member"]
        )

        assert {event, {:error, {:redirect, %{to: "/admin"}}}} =
                 {event, render_click(view, event, params)}

        assert {event, stored(space)} == {event, before}
        assert Policy.get() == "admins"
      end
    end
  end

  # ── what it lists ────────────────────────────────────────────────────

  describe "the list" do
    test "says so when there is no goal", ctx do
      view = open(ctx.admin)

      assert nodes(view, "[data-role=goals-none-set]") |> words() ==
               "No goals are set on this install."

      assert nodes(view, "[data-role=goals-table]") == []
      assert nodes(view, "#goals-policy") != []
    end

    test "a goal with everything that is known about it", ctx do
      space = goal!(ctx, "Book six stalls", %{every_minutes: 240, priority: 85})
      clock!(space, set_at: ago(40 * 86_400))
      say!(space, ctx.lead, "Four are booked.\nNext: chase the permits")
      view = open(ctx.admin)

      assert cell(view, space, "space") == "#" <> space.name
      assert cell(view, space, "goal") =~ "Book six stalls"
      assert cell(view, space, "state") == "Active"
      assert cell(view, space, "leader") == "Lead"
      assert cell(view, space, "cadence") == "Every 4 hours"
      assert cell(view, space, "priority") == "Very high 85 of 100"
      assert cell(view, space, "set-by") =~ ctx.owner.name
      assert cell(view, space, "last") == "Not yet Next: chase the permits"

      clock!(space, last_check_at: DateTime.utc_now())
      assert cell(open(ctx.admin), space, "last") =~ ~r/^Today, \d+:\d\d (AM|PM) Next: chase/

      # The admin is not in this channel, and can open it.
      path = "/chat/" <> Chat.space_path_segment(space)
      assert nodes(view, ~s(#goal-row-#{space.id} a[href="#{path}"])) |> words() == "Open space"
    end

    test "old goal text without a settings row is off, set by nobody known", ctx do
      space = goal!(ctx, "Sort the old notes")
      Repo.delete!(row!(space))
      view = open(ctx.admin)

      assert listed(view) == [space.id]
      assert cell(view, space, "state") == "Check-ins off"
      assert cell(view, space, "cadence") == "Off"
      assert cell(view, space, "set-by") == "Not recorded"
      assert cell(view, space, "last") == "Not yet No Next line yet"
    end

    test "a goal an agent set carries the agent badge", ctx do
      space = goal!(ctx, "First")
      :ok = SpaceGoals.clear(ctx.by, space.id)
      {:ok, _} = SpaceGoals.set({:agent, ctx.lead.id}, space.id, %{text: "Second"})
      assert cell(open(ctx.admin), space, "set-by") =~ "Lead agent"
    end

    test "an archived space and one on its way out are not listed", ctx do
      kept = goal!(ctx, "Kept")
      now = DateTime.utc_now()

      for change <- [[archived_at: now], [deletion_scheduled_at: now]] do
        ctx |> goal!("Gone") |> Ecto.Changeset.change(change) |> Repo.update!()
      end

      assert listed(open(ctx.admin)) == [kept.id]
    end

    test "a leader who was archived, left or was deleted keeps the goal on the list", ctx do
      [archived, left, deleted] = for name <- ~w(Archie Lefty Delia), do: agent!(name)
      a = goal!(ctx, "A", %{}, leader: archived)
      b = goal!(ctx, "B", %{}, leader: left)
      c = goal!(ctx, "C", %{}, leader: deleted)
      Repo.update!(Ecto.Changeset.change(archived, status: "archived"))
      Repo.delete_all(from(p in Participant, where: p.participant_id == ^left.id))
      Repo.delete!(deleted)
      view = open(ctx.admin)

      assert cell(view, a, "leader") == "Archie (archived)"
      assert cell(view, b, "leader") == "Lefty (left the space)"
      assert cell(view, c, "leader") == "No leader"
      for space <- [a, b, c], do: assert(cell(view, space, "state") == "No leader · paused")
    end

    test "a goal with a leader that can't be reached says why, not that it has none", ctx do
      [resting, mute, off] = for name <- ~w(Rest Mute Cant), do: agent!(name)
      a = goal!(ctx, "A", %{}, leader: resting)
      b = goal!(ctx, "B", %{}, leader: mute)
      c = goal!(ctx, "C", %{}, leader: off)
      d = goal!(ctx, "D")
      Repo.update!(Ecto.Changeset.change(resting, status: "paused"))
      Repo.update!(Ecto.Changeset.change(off, runtime_type: "built_in", runtime_id: nil))

      Repo.update_all(from(p in Participant, where: p.participant_id == ^mute.id),
        set: [silenced: true]
      )

      Repo.update!(Ecto.Changeset.change(d, agents_awake: false))
      view = open(ctx.admin)

      assert cell(view, a, "leader") == "Rest (paused)"
      assert cell(view, a, "why") =~ "Rest is paused. Check-ins resume"
      assert cell(view, b, "leader") == "Mute"
      assert cell(view, b, "why") =~ "Mute is silenced in this space."
      assert cell(view, c, "leader") == "Cant (can't receive check-ins)"
      assert cell(view, d, "why") =~ "Agents are turned off in this space."
      for space <- [a, b, c, d], do: assert(cell(view, space, "state") == "Paused")
    end

    test "quiet says for how many days", ctx do
      space = goal!(ctx, "Quiet")

      for {seconds, text} <- [{86_400 + 60, "1 day"}, {4 * 86_400 + 60, "4 days"}] do
        clock!(space, unanswered_since: ago(seconds))
        assert cell(open(ctx.admin), space, "state") == "Quiet · no reply in #{text}"
      end
    end

    test "a claimed goal names the module by the module's own name", ctx do
      space = goal!(ctx, "Claimed")
      view = open(ctx.admin)
      before = Application.get_env(:platform, :extensions)
      Application.put_env(:platform, :extensions, [Claims])
      Application.put_env(:platform, :space_goal_test_claim, space.id)

      on_exit(fn ->
        Application.delete_env(:platform, :space_goal_test_claim)

        if before,
          do: Application.put_env(:platform, :extensions, before),
          else: Application.delete_env(:platform, :extensions)
      end)

      send(view.pid, {:space_goal_changed, %{space_id: space.id, action: :changed}})
      assert cell(view, space, "state") == "Run by the Meals module"
      filter(view, %{state: "claimed"})
      assert listed(view) == [space.id]

      press(view, space, "edit")

      assert nodes(view, "#space-goal-edit [data-role=space-goal-claimed]") |> words() ==
               "Check-ins for this space are run by the Meals module."
    end

    test "a DM and a group are named by who is in them", ctx do
      dm = goal!(ctx, "D", %{}, kind: "dm")
      group = goal!(ctx, "G", %{}, kind: "group")
      for space <- [dm, group], do: seat!(space, "user", ctx.admin)
      view = open(ctx.admin)

      assert cell(view, dm, "space") == "Lead (DM with #{ctx.owner.name}, #{ctx.admin.name})"
      assert cell(view, group, "space") == "#{ctx.owner.name}, Lead, #{ctx.admin.name} (group)"
    end

    test "the queries do not grow with the goals, but for each Next: line", ctx do
      count = fn ->
        me = self()
        ref = make_ref()

        :telemetry.attach(
          "admin-goals-queries",
          [:platform, :repo, :query],
          fn _, _, _, _ -> if self() == me, do: send(me, ref) end,
          nil
        )

        {:ok, goals} = SpaceGoals.list_all({:user, ctx.admin.id})
        :telemetry.detach("admin-goals-queries")
        {length(goals), count_messages(ref, 0)}
      end

      for kind <- ["channel", "dm", "group"], do: goal!(ctx, "One", %{}, kind: kind)
      {3, few} = count.()
      for i <- 1..4, do: goal!(ctx, "Hidden #{i}", %{}, kind: "dm", leader: agent!("L#{i}"))
      assert count.() == {7, few}
      for i <- 1..3, do: goal!(ctx, "Open #{i}", %{}, leader: agent!("M#{i}"))
      assert count.() == {10, few + 3}
    end
  end

  defp count_messages(ref, count) do
    receive do
      ^ref -> count_messages(ref, count + 1)
    after
      0 -> count
    end
  end

  # ── private goals ────────────────────────────────────────────────────

  describe "a goal in a conversation the admin is not in" do
    setup ctx do
      channel = goal!(ctx, @secret <> " in a closed channel")
      {:ok, _} = Platform.Access.Restrictions.restrict_space(channel, ["guest"])

      hidden = [
        goal!(ctx, @secret, %{}, kind: "dm"),
        goal!(ctx, @secret <> " too", %{}, kind: "group"),
        channel
      ]

      for space <- hidden, do: say!(space, ctx.lead, "Next: hide the #{@secret} cake")
      %{hidden: hidden}
    end

    test "is listed without its words, and offers Clear alone", ctx do
      {:ok, view, dead} = visit(ctx.admin)
      assert Enum.sort(listed(view)) == ctx.hidden |> Enum.map(& &1.id) |> Enum.sort()

      for space <- ctx.hidden do
        assert cell(view, space, "goal") =~
                 "Private goal. Only people who are in the space can see it."

        called = if space.kind == "channel", do: "channel", else: "conversation"
        assert cell(view, space, "actions") == "Private #{called} Clear goal"
        assert cell(view, space, "last") == "Not yet"
        before = Repo.all(from(p in Participant, where: p.space_id == ^space.id, select: p.id))

        html = press(view, space, "clear")
        name = cell(view, space, "space")

        assert nodes(view, "[data-role=space-goal-clear-text]") |> words() =~
                 "The goal in #{name}."

        refute html =~ @secret
        render_click(view, "space_goal_clear_cancel")

        # Nobody was added to look at it.
        assert Repo.all(from(p in Participant, where: p.space_id == ^space.id, select: p.id)) ==
                 before
      end

      for params <- [%{state: "active"}, %{sort: "priority"}, %{sort: "waiting"}],
          do: refute(filter(view, params) =~ @secret)

      refute dead =~ @secret
      refute inspect(:sys.get_state(view.pid).socket.assigns) =~ @secret
      {:ok, goals} = SpaceGoals.list_all({:user, ctx.admin.id})
      refute inspect(goals) =~ @secret

      assert Enum.all?(
               goals,
               &match?(%{goal: %{hidden: true, text: nil}, next: nil, path: nil}, &1)
             )
    end

    test "can't be edited by a forged event, which tells nothing either", ctx do
      view = open(ctx.admin)

      for space <- ctx.hidden do
        before = stored(space)

        log =
          capture_log(fn ->
            refute render_click(view, "space_goal_edit", %{"space_id" => space.id}) =~ @secret

            params = %{"space_id" => space.id, "text" => "Forged", "leader" => ctx.lead.id}
            refute render_click(view, "space_goal_save", %{"goal" => params}) =~ @secret
          end)

        refute log =~ @secret
        assert nodes(view, "#space-goal-edit") == []
        assert stored(space) == before
      end
    end

    test "can be cleared", ctx do
      view = open(ctx.admin)

      for space <- ctx.hidden do
        press(view, space, "clear")
        view |> element("[data-role=space-goal-clear-confirm]") |> render_click()
        assert stored(space) == {nil, nil, nil}
      end

      assert nodes(view, "[data-role=goals-none-set]") != []
    end

    test "an admin who is in it reads and edits it", ctx do
      [dm | _] = ctx.hidden
      seat!(dm, "user", ctx.admin)
      view = open(ctx.admin)
      assert cell(view, dm, "goal") =~ @secret
      assert cell(view, dm, "actions") == "Open space Edit Clear goal"
      press(view, dm, "edit")
      # The only agent of a DM leads, here too.
      assert nodes(view, "#space-goal-edit select[name='goal[leader]'][disabled]") != []
    end

    test "one that becomes private closes its open dialog", ctx do
      [dm | _] = ctx.hidden
      seat = seat!(dm, "user", ctx.admin)
      view = open(ctx.admin)
      assert press(view, dm, "edit") =~ @secret
      Repo.delete!(seat)
      send(view.pid, {:space_goal_changed, %{space_id: dm.id, action: :changed}})

      refute render(view) =~ @secret
      assert nodes(view, "#space-goal-edit") == []
    end
  end

  # ── edit ─────────────────────────────────────────────────────────────

  describe "Edit" do
    test "changes a goal of a space the admin is not in, and joins nothing", ctx do
      space = goal!(ctx, "Ship the page", %{every_minutes: 60})
      next = agent!("Next")
      seat!(space, "agent", next)
      view = open(ctx.admin)
      press(view, space, "edit")

      assert nodes(view, "#space-goal-edit [data-role=space-goal-edit-space]") |> words() ==
               "#" <> space.name

      view
      |> form("#space-goal-edit form", %{
        goal: %{text: "Ship two pages", leader: next.id, priority: "90"}
      })
      |> render_submit()

      assert nodes(view, "#space-goal-edit") == []
      assert cell(view, space, "goal") =~ "Ship two pages"
      assert cell(view, space, "leader") == "Next"
      assert {"Ship two pages", leader_id, %{priority: 90, every_minutes: 60}} = stored(space)
      assert leader_id == next.id
      refute Chat.participant?(space.id, ctx.admin.id)
    end

    test "a refusal keeps what was typed, and Cancel drops it", ctx do
      space = goal!(ctx, "Ship the page")
      before = stored(space)
      view = open(ctx.admin)
      press(view, space, "edit")
      form = form(view, "#space-goal-edit form", %{goal: %{text: "  ", priority: "12"}})
      render_submit(form)

      assert nodes(view, "#space-goal-edit [data-role=space-goal-error]") |> words() ==
               "Write the goal first."

      assert nodes(view, "#space-goal-edit [data-goal-number]") |> words() == "12"
      assert stored(space) == before
      render_click(view, "space_goal_edit_close")
      assert nodes(view, "#space-goal-edit") == []
      press(view, space, "edit")
      assert nodes(view, "#space-goal-edit [data-goal-number]") |> words() == "50"
    end

    test "gives a goal whose leader was archived a new one, and its check-ins resume", ctx do
      old = agent!("Old")
      space = goal!(ctx, "Ship the page", %{every_minutes: 1}, leader: old)
      next = agent!("Next")
      seat!(space, "agent", next)
      online!(next)

      clock!(space,
        last_check_at: ago(9000),
        next_check_at: ago(8000),
        unanswered_since: ago(9000)
      )

      Repo.update!(Ecto.Changeset.change(old, status: "archived"))
      assert CheckIns.claim_due(DateTime.utc_now()) == []

      view = open(ctx.admin)
      press(view, space, "edit")
      view |> form("#space-goal-edit form", %{goal: %{leader: next.id}}) |> render_submit()
      assert cell(view, space, "state") == "Active"
      assert [%{space_id: id, leader_id: leader_id}] = CheckIns.claim_due(DateTime.utc_now())
      assert {id, leader_id} == {space.id, next.id}
      assert CheckIns.claim_due(DateTime.utc_now()) == []
    end
  end

  # ── clear ────────────────────────────────────────────────────────────

  defp online!(agent) do
    runtime = Repo.get!(AgentRuntime, agent.runtime_id)
    :ok = RuntimePresence.track(runtime.runtime_id)
    on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)
  end

  describe "Clear goal" do
    test "asks first, naming goal, space and leader, and then stops the check-ins", ctx do
      online!(ctx.lead)
      space = goal!(ctx, "Ship the page", %{every_minutes: 1})
      say!(space, ctx.lead, "A message that stays")
      due = fn -> clock!(space, next_check_at: ago(60), unanswered_since: nil) end
      view = open(ctx.admin)
      press(view, space, "clear")

      assert nodes(view, "[data-role=space-goal-clear-text]") |> words() ==
               "“Ship the page” in ##{space.name}. Lead stops getting check-ins for it at once. Messages in the space stay."

      render_click(view, "space_goal_clear_cancel")
      assert nodes(view, "#space-goal-clear") == []
      # Cancel changed nothing: it is still sent.
      due.()
      assert [_] = CheckIns.claim_due(DateTime.utc_now())

      due.()
      press(view, space, "clear")
      view |> element("[data-role=space-goal-clear-confirm]") |> render_click()
      assert flash(view) =~ "Goal cleared. Check-ins stopped."
      assert stored(space) == {nil, nil, nil}
      assert CheckIns.claim_due(DateTime.utc_now()) == []
      assert nodes(view, "#goal-row-#{space.id}") == []
      assert Chat.list_messages(space.id) != []
      refute Chat.participant?(space.id, ctx.admin.id)
    end

    test "says that a paused one was paused already", ctx do
      space = goal!(ctx, "Ship the page")
      Repo.update!(Ecto.Changeset.change(ctx.lead, status: "archived"))
      view = open(ctx.admin)
      press(view, space, "clear")

      assert nodes(view, "[data-role=space-goal-clear-text]") |> words() =~
               "Its check-ins are already paused."
    end

    test "a space archived meanwhile: it says that it did not work", ctx do
      space = goal!(ctx, "Ship the page")
      view = open(ctx.admin)
      Repo.update!(Ecto.Changeset.change(space, archived_at: DateTime.utc_now()))
      render_click(view, "space_goal_clear", %{"space_id" => space.id})
      assert flash(view) =~ "Could not clear the goal. Try again."
      assert Repo.reload!(space).goal == "Ship the page"
    end

    test "a goal cleared elsewhere leaves the list and its dialog by itself", ctx do
      space = goal!(ctx, "Ship the page")
      view = open(ctx.admin)
      press(view, space, "clear")
      :ok = SpaceGoals.clear(ctx.by, space.id)
      assert nodes(view, "#space-goal-clear") == []
      assert nodes(view, "#goal-row-#{space.id}") == []
    end
  end

  # ── filters, order, note ─────────────────────────────────────────────

  describe "filters and sorts" do
    setup ctx do
      zoe = agent!("Zoe")
      gone = agent!("Gone")
      a = goal!(ctx, "A", %{priority: 20})
      b = goal!(ctx, "B", %{priority: 80})
      c = goal!(ctx, "C", %{priority: 99, mode: :off}, leader: zoe)
      d = goal!(ctx, "D", %{priority: 60}, leader: gone)
      Repo.update!(Ecto.Changeset.change(gone, status: "archived"))
      clock!(a, last_check_at: ago(100))
      clock!(b, last_check_at: ago(300))
      clock!(c, last_check_at: ago(200))
      # Never checked in on: it has waited since it was set.
      clock!(d, set_at: ago(250))
      %{zoe: zoe, ids: Enum.map([a, b, c, d], & &1.id), view: open(ctx.admin)}
    end

    test "each sort, by leader first", %{view: view, ids: [a, b, c, d]} do
      assert listed(view) == [b, a, c, d]
      filter(view, %{sort: "priority"})
      assert listed(view) == [c, b, d, a]
      filter(view, %{sort: "waiting"})
      assert listed(view) == [b, d, c, a]
    end

    test "each filter, the count, and the way back", %{view: view, ids: [a, b, c, d]} = ctx do
      count = fn -> view |> nodes("[data-role=goals-count]") |> words() end
      assert count.() == "4 of 4 goals"

      for {params, ids} <- [
            {%{leader: ctx.lead.id}, [b, a]},
            {%{leader: "none"}, [d]},
            {%{leader: "", state: "active"}, [b, a]},
            {%{state: "off"}, [c]},
            {%{state: "no_leader"}, [d]},
            {%{state: "quiet"}, []}
          ] do
        filter(view, params)
        assert {params, listed(view)} == {params, ids}
        assert count.() == "#{length(ids)} of 4 goals"
      end

      assert nodes(view, "[data-role=goals-no-match]") |> words() == "No goals match. Show all"
      view |> element("[data-role=goals-show-all]") |> render_click()
      assert count.() == "4 of 4 goals"
    end

    test "a filter for a leader who leads nothing any more goes away", ctx do
      [_, _, c, _] = ctx.ids
      filter(ctx.view, %{leader: ctx.zoe.id})
      assert listed(ctx.view) == [c]
      :ok = SpaceGoals.clear(ctx.by, c)
      assert length(listed(ctx.view)) == 3
      assert nodes(ctx.view, "#goals-leader option[selected]") |> words() == "All leaders"
    end

    test "the note lists who leads several, in the order their check-ins go out", ctx do
      [_, _, c, _] = ctx.ids
      assert nodes(ctx.view, "[data-role=goals-order-leader] h3") |> words() == "Lead"

      assert nodes(ctx.view, "[data-role=goals-order-leader] li") |> words() =~
               ~r/^High 80 of 100 · B .* Very low 20 of 100 · A /

      for id <- [hd(ctx.ids), c], do: :ok = SpaceGoals.clear(ctx.by, id)

      assert nodes(ctx.view, "[data-role=goals-order-none]") |> words() ==
               "No agent leads more than one goal right now."
    end
  end

  # ── the setting ──────────────────────────────────────────────────────

  describe "which people can set goals" do
    defp policy(view, who), do: view |> form("#goals-policy", %{policy: %{who_can_set: who}})
    defp chosen(view), do: nodes(view, "#goals-policy input[checked]") |> Floki.attribute("value")

    test "starts at admins, is stored and audited, and touches no goal", ctx do
      space = goal!(ctx, "Ship the page")
      before = stored(space)
      view = open(ctx.admin)
      other = open(ctx.owner)
      assert chosen(view) == ["admins"]
      assert nodes(view, "#goals-policy legend") |> words() == "Which people can set goals"

      for who <- ["everyone", "admins"] do
        view |> policy(who) |> render_change()
        assert {Policy.get(), chosen(view)} == {who, [who]}
        assert chosen(open(ctx.admin)) == [who]
        # Another admin's open page follows.
        assert chosen(other) == [who]
      end

      assert stored(space) == before

      assert Repo.all(
               from(e in Event,
                 where: e.event_type == "platform.chat.space_goal_policy_changed",
                 order_by: e.id,
                 select: {e.actor_id, e.metadata["after"]}
               )
             ) == [{ctx.admin.id, "everyone"}, {ctx.admin.id, "admins"}]
    end

    test "a value it does not know is refused, and the page says what still holds", ctx do
      view = open(ctx.admin)
      render_change(view, "save_policy", %{"policy" => %{"who_can_set" => "guests"}})

      assert nodes(view, "[data-role=goals-policy-error]") |> words() ==
               "Couldn't save. Setting goals is still limited to admins."

      assert {Policy.get(), chosen(view)} == {"admins", ["admins"]}
    end
  end
end
