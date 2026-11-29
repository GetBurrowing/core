defmodule PlatformWeb.AdminLive do
  @moduledoc """
  Admin landing surface — root-admin-only.

  Routed from the icon-rail's Admin tile. Surfaces section headers + links
  to the existing root-admin-only admin sub-surfaces (Agent Resources, Agent
  Federation, Usage/Cost Metering, Prompts) so power users can reach any of
  them without typing URLs.

  Lightweight first-pass per design review 2026-05-17 — fill out per sub-surface as
  they get scoped. The root-admin-only gate is inherited from the `:admin`
  live_session's `PlatformWeb.LiveAuth.ensure_admin` hook.
  """
  use PlatformWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    # Task 01a113ea stage 3: the sign-in users tile exists only while the
    # page does (`Platform.SignInAdmin.Config.enabled?/0`); with the switch
    # off, `/admin` names neither the route nor pocket-id.
    {:ok,
     socket
     |> assign(:page_title, "Admin")
     |> assign(:sign_in_admin?, Platform.SignInAdmin.Config.enabled?())
     # Task 01a223a2 stage 4: the one Meetings status row.
     |> assign(:meetings_line, meetings_line())
     # Task 01a10315 stage 5 / 01a19505: "Connect your AI" until the Burrow
     # agent is connected, for root admins (the only ones who can open it). It
     # stays while Burrow runs on the starter allowance: the owner's own plan
     # is not connected yet.
     |> assign(
       :connect_ai?,
       Platform.Tenancy.root_admin?(socket.assigns[:current_user_record]) and
         (not Platform.Agents.Burrow.connected?() or
            Platform.Agents.Burrow.Starter.active?(Platform.Agents.Burrow.get()))
     )}
  end

  defp meetings_line do
    PlatformWeb.Components.Meetings.ServiceNotice.admin_line(
      Platform.Meetings.Readiness.summary()
    )
  rescue
    _ -> PlatformWeb.Components.Meetings.ServiceNotice.admin_line(nil)
  end

  # Burrow redesign 24 stage 4: the index subscribes to nothing, but a stray
  # message (a shell broadcast, a late reply) must not crash the page.
  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}
end
