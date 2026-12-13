defmodule PlatformWeb.ControlCenter.FederateWhereItJoinsTest do
  @moduledoc """
  "Where it joins" on the federate form (task 01a23366 stage 5). The form
  shows which channels a new agent enters before it is connected, and the
  submit honours the choice. The org rule itself is pinned by "agent org rule
  nil table" (agent_org_rule_test.exs); the roster wiring by
  agent_org_roster_test.exs. This file proves the form and its handler.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat.{Participant, Space}
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias Platform.TenancyFixtures

  setup do
    n = System.unique_integer([:positive])
    org_a = TenancyFixtures.tenant_org_id("joins-org-a-#{n}")
    org_b = TenancyFixtures.tenant_org_id("joins-org-b-#{n}")

    %{
      n: n,
      org_a: org_a,
      org_b: org_b,
      a_channels: for(i <- 1..3, do: channel!(org_a, "a#{i}")),
      b_channels: for(i <- 1..2, do: channel!(org_b, "b#{i}")),
      no_org_channel: channel!(nil, "none")
    }
  end

  defp channel!(org_id, label) do
    %Space{}
    |> Space.changeset(%{
      name: "Joins #{label}",
      slug: "joins-#{label}-#{System.unique_integer([:positive])}",
      kind: "channel",
      org_id: org_id
    })
    |> Repo.insert!()
  end

  defp member!(org_ids) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "joins-#{n}@example.com",
        name: "Joins #{n}",
        oidc_sub: "oidc-joins-#{n}"
      })

    for org_id <- org_ids do
      %OrgMembership{}
      |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: "admin"})
      |> Repo.insert!()
    end

    user
  end

  defp open_federate_form(conn, user) do
    conn = init_test_session(conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, ~p"/control")
    render_click(view, "open_onboarding_chooser", %{})
    render_click(view, "choose_onboarding", %{"flow" => "federate"})
    view
  end

  defp submit!(view, n, extra \\ %{}) do
    runtime_id = "joins-rt-#{n}-#{System.unique_integer([:positive])}"
    name = "Joins Agent #{System.unique_integer([:positive])}"

    html =
      view
      |> form("#federate-form",
        federate: Map.merge(%{runtime_id: runtime_id, agent_name: name}, extra)
      )
      |> render_submit()

    {html, runtime_id, name}
  end

  defp agent_by_name!(name), do: Repo.get_by!(Agent, name: name)

  defp channel_ids(agent_id) do
    Repo.all(
      from(p in Participant,
        where: p.participant_type == "agent" and p.participant_id == ^agent_id,
        select: p.space_id
      )
    )
    |> Enum.sort()
  end

  defp count_text(view),
    do:
      view
      |> element("[data-role=roster-count]")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.text()
      |> String.split()
      |> Enum.join(" ")

  test "the default submit rosters the agent into the actor's org channels only", ctx do
    view = open_federate_form(build_conn(), member!([ctx.org_a]))

    assert has_element?(view, "#federate-roster-org-channels[checked]")
    {_html, _rt, name} = submit!(view, ctx.n)

    agent = agent_by_name!(name)
    assert agent.org_id == ctx.org_a
    assert channel_ids(agent.id) == Enum.sort(Enum.map(ctx.a_channels, & &1.id))
  end

  test "No channels connects the agent to no channel", ctx do
    user = member!([ctx.org_a])
    view = open_federate_form(build_conn(), user)
    {_html, _rt, name} = submit!(view, ctx.n, %{roster: "none"})

    agent = agent_by_name!(name)
    assert agent.org_id == ctx.org_a
    assert channel_ids(agent.id) == []

    # The Agents list says so, in its own words.
    {:ok, list, _html} =
      build_conn()
      |> init_test_session(current_user_id: user.id)
      |> live(~p"/control")

    assert has_element?(
             list,
             "#agent-row-#{agent.slug} [data-role=row-no-channels]",
             "In no channels"
           )
  end

  test "the rendered count equals the seeded count, names the org, and offers no picker for one org",
       ctx do
    view = open_federate_form(build_conn(), member!([ctx.org_a]))
    org_a_name = Repo.get!(Platform.Tenancy.Org, ctx.org_a).name

    assert Platform.Federation.roster_channel_count(ctx.org_a) == 3
    assert count_text(view) == "Joins 3 channels now."
    assert has_element?(view, "[data-role=where-it-joins]", "All channels in #{org_a_name}")

    assert has_element?(
             view,
             "[data-role=roster-scope-note]",
             "Never added to another organisation's channels."
           )

    refute has_element?(view, "#federate-org")
    refute render(view) =~ "your organisation"

    assert has_element?(
             view,
             "#federate-roster-org-channels[aria-describedby=federate-roster-org-channels-desc]"
           )

    assert has_element?(view, "[data-role=roster-count][aria-live=polite]")
  end

  test "with two orgs the select lists exactly them and switching recomputes the count", ctx do
    view = open_federate_form(build_conn(), member!([ctx.org_a, ctx.org_b]))

    options =
      view
      |> element("#federate-org")
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("option")
      |> Enum.map(&(&1 |> Floki.attribute("value") |> hd()))
      |> Enum.sort()

    assert options == Enum.sort([ctx.org_a, ctx.org_b])

    view |> form("#federate-form", federate: %{org_id: ctx.org_b}) |> render_change()
    assert count_text(view) == "Joins 2 channels now."

    view |> form("#federate-form", federate: %{org_id: ctx.org_a}) |> render_change()
    assert count_text(view) == "Joins 3 channels now."
  end

  test "an org with no channels says it joins none", _ctx do
    lone_org = TenancyFixtures.tenant_org_id("joins-empty-#{System.unique_integer([:positive])}")
    view = open_federate_form(build_conn(), member!([lone_org]))

    assert count_text(view) == "Joins no channels now."
  end

  test "a forged org_id is refused and leaves no runtime", ctx do
    view = open_federate_form(build_conn(), member!([ctx.org_a]))
    runtime_id = "joins-forged-#{ctx.n}"

    html =
      render_submit(view, "submit_federate", %{
        "federate" => %{
          "runtime_id" => runtime_id,
          "agent_name" => "Forged #{ctx.n}",
          "org_id" => ctx.org_b
        }
      })

    assert html =~ "You can&#39;t connect an agent in that organisation."
    assert Repo.all(from(r in AgentRuntime, where: r.runtime_id == ^runtime_id)) == []
    refute Repo.get_by(Agent, name: "Forged #{ctx.n}")

    # Positive control: nothing reached B's or the no-org channel either.
    for space <- [ctx.no_org_channel | ctx.b_channels] do
      refute Repo.exists?(
               from(p in Participant,
                 where: p.space_id == ^space.id and p.participant_type == "agent"
               )
             )
    end
  end
end
