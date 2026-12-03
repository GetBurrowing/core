# Dev seed for the cross-organisation agent report (task 01a23366 stage 4).
#
#     mix run dev/cross_org_report_seed.exs
#
# The report test (test/platform/agents/cross_org_report_test.exs) evaluates
# this file inside its sandbox, so the seed and the test cannot drift.
#
# DEV DATABASE ONLY. Re-running it reuses every row it created (matched by
# slug), so it is safe to run twice. It creates:
#
#   * orgs "Report Org A" and "Report Org B", each with a channel;
#   * (i)   an org-A agent rostered in A's channel: must appear NOWHERE in
#           the report (the same-org positive control);
#   * (ii)  an org-A agent whose participant row in B's channel is inserted
#           directly, bypassing the org-scoped roster and summon paths: the
#           one row of section 1 ("outside_org");
#   * (iii) a legacy agent with no recorded org, owned by a user who is a
#           member of org A only, in B's channel (the one row of section 2,
#           "unrecorded") and in A's channel (absent from section 2: the
#           owner's org matches);
#   * an admin of org B (no root membership), to show the page redirects.

import Ecto.Query

alias Platform.Accounts.User
alias Platform.Agents.{Agent, AgentRuntime}
alias Platform.Chat.{Participant, Space}
alias Platform.Repo
alias Platform.Tenancy
alias Platform.Tenancy.{Org, OrgMembership}

if Mix.env() == :prod, do: raise("cross_org_report_seed.exs is a dev seed")

root = Tenancy.get_root_org() || raise "no root org: run the normal dev seeds first"

org! = fn slug, name ->
  Repo.get_by(Org, slug: slug) ||
    %Org{}
    |> Org.changeset(%{name: name, slug: slug, parent_org_id: root.id})
    |> Repo.insert!()
end

user! = fn email, name ->
  Repo.get_by(User, email: email) ||
    %User{}
    |> User.changeset(%{email: email, name: name, oidc_sub: "dev-" <> email})
    |> Repo.insert!()
end

member! = fn user, org, role ->
  Repo.get_by(OrgMembership, user_id: user.id, org_id: org.id) ||
    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org.id, role: role})
    |> Repo.insert!()
end

channel! = fn slug, name, org ->
  Repo.get_by(Space, slug: slug) ||
    %Space{}
    |> Space.changeset(%{name: name, slug: slug, kind: "channel", org_id: org.id})
    |> Repo.insert!()
end

agent! = fn slug, name, org_id ->
  Repo.get_by(Agent, slug: slug) ||
    %Agent{}
    |> Agent.changeset(%{slug: slug, name: name, status: "active", org_id: org_id})
    |> Repo.insert!()
end

# Inserted directly, as the report's "bypassed" case needs; never deletes or
# rewrites an existing row.
participant! = fn space, agent ->
  exists? =
    Repo.exists?(
      from(p in Participant,
        where:
          p.space_id == ^space.id and p.participant_type == "agent" and
            p.participant_id == ^agent.id
      )
    )

  unless exists? do
    %Participant{}
    |> Participant.changeset(%{
      space_id: space.id,
      participant_type: "agent",
      participant_id: agent.id,
      display_name: agent.name,
      role: "member",
      joined_at: DateTime.utc_now()
    })
    |> Repo.insert!()
  end
end

org_a = org!.("report-org-a", "Report Org A")
org_b = org!.("report-org-b", "Report Org B")
a_channel = channel!.("report-a-general", "report-a-general", org_a)
b_channel = channel!.("report-b-general", "report-b-general", org_b)

# (i) same-org agent, rostered in its own org's channel.
same_org = agent!.("report-same-org-agent", "Same Org Agent", org_a.id)
participant!.(a_channel, same_org)

# (ii) org-A agent placed directly in B's channel.
outside = agent!.("report-outside-agent", "Outside Agent", org_a.id)
participant!.(b_channel, outside)

# (iii) legacy agent with no org, owned by an org-A-only user.
owner = user!.("report-owner-a@example.com", "Report Owner A")
member!.(owner, org_a, "member")
legacy = agent!.("report-legacy-agent", "Legacy Agent", nil)

runtime =
  Repo.get_by(AgentRuntime, runtime_id: "report-legacy-runtime") ||
    Repo.insert!(%AgentRuntime{
      runtime_id: "report-legacy-runtime",
      owner_user_id: owner.id,
      agent_id: legacy.id,
      status: "active"
    })

if legacy.runtime_id != runtime.id do
  legacy |> Ecto.Changeset.change(runtime_id: runtime.id) |> Repo.update!()
end

participant!.(b_channel, legacy)
participant!.(a_channel, legacy)

# An org-B admin with no root membership: the report must redirect them.
b_admin = user!.("report-admin-b@example.com", "Report Admin B")
member!.(b_admin, org_b, "admin")

IO.puts("cross-org report seed: orgs #{org_a.id} #{org_b.id}")
IO.puts("  (i) same-org #{same_org.id}  (ii) outside #{outside.id}  (iii) legacy #{legacy.id}")

# The ids, as the value of this script (the report test evaluates it).
%{
  org_a: org_a.id,
  org_b: org_b.id,
  a_channel: a_channel.id,
  b_channel: b_channel.id,
  same_org: same_org.id,
  outside: outside.id,
  legacy: legacy.id,
  b_admin: b_admin.id
}
