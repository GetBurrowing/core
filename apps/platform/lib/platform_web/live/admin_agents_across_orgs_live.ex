defmodule PlatformWeb.AdminAgentsAcrossOrgsLive do
  @moduledoc """
  `/admin/agents-across-orgs` (task 01a23366 stage 4): a read-only list, for
  the install operator, of agents sitting in another organisation's
  channels. Backed by `Platform.Agents.CrossOrgReport`.

  ## Authorization

  The route is in the `:admin` live_session (ModuleGate), which admits any
  holder of the admin module. This page is narrower: `mount/3` re-checks
  `Platform.Tenancy.root_admin?/1` and redirects everyone else, org admins
  included, because the page names other organisations' channels. The view
  handles no events: there is nothing to submit.

  ## Read-only

  No remove buttons, no checkboxes, no export. Each channel name links to the
  channel, where its members list decides removals; the footer says so.
  Colour is `base-content` for labels and `secondary` for meta, never a
  warning or error colour: the page is an inventory, not an alarm.
  """

  use PlatformWeb, :live_view

  alias Platform.Agents.CrossOrgReport
  alias Platform.Tenancy

  @impl true
  def mount(_params, _session, socket) do
    if Tenancy.root_admin?(socket.assigns[:current_user_record]) do
      outside = CrossOrgReport.outside_org()
      unrecorded = CrossOrgReport.unrecorded()
      totals = CrossOrgReport.counts(outside ++ unrecorded)

      {:ok,
       socket
       |> assign(:page_title, "Agents in another organisation's channels")
       |> assign(:org_names, Map.new(Tenancy.list_orgs(), &{&1.id, &1.name}))
       |> assign(:totals, totals)
       |> assign(:outside_groups, group_by_agent(outside))
       |> assign(:unrecorded_groups, group_by_agent(unrecorded))}
    else
      {:ok,
       socket
       |> put_flash(:error, "Only this install's root admin can open this report.")
       |> redirect(to: ~p"/admin")}
    end
  end

  # Rows arrive ordered by agent, then channel; keep that order.
  defp group_by_agent(rows) do
    rows
    |> Enum.chunk_by(& &1.agent.id)
    |> Enum.map(fn [first | _] = group -> %{row: first, rows: group} end)
  end

  @doc false
  def org_label(_org_names, nil), do: "no organisation"
  def org_label(org_names, org_id), do: Map.get(org_names, org_id, "an unknown organisation")

  @doc false
  def owner_label(_org_names, nil), do: "owner has no organisation (derived)"

  def owner_label(org_names, org_id),
    do: "owner's organisation #{org_label(org_names, org_id)} (derived)"

  @doc false
  def added_on(nil), do: nil
  def added_on(%DateTime{} = at), do: Calendar.strftime(at, "%-d %b %Y")

  @doc false
  def plural(1, word), do: "1 #{word}"
  def plural(n, word), do: "#{n} #{word}s"
end
