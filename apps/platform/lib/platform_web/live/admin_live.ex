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

  alias Platform.Hosting.{AgentGuard, AgentUsage}
  alias PlatformWeb.Components.AgentUsagePanel

  @impl true
  def mount(params, _session, socket) do
    # Task 01a113ea stage 3: the sign-in users tile exists only while the
    # page does (`Platform.SignInAdmin.Config.enabled?/0`); with the switch
    # off, `/admin` names neither the route nor pocket-id.
    {:ok,
     socket
     |> assign(:page_title, "Admin")
     |> assign(:sign_in_admin?, Platform.SignInAdmin.Config.enabled?())
     # Task 01a23366 stage 4: the cross-organisation agent report is for the
     # install's root admin only, so only they see its card.
     |> assign(:root_admin?, Platform.Tenancy.root_admin?(socket.assigns[:current_user_record]))
     # Task 01a223a2 stage 4: the one Meetings status row.
     |> assign(:meetings_line, meetings_line())
     # Task 01a241aa stage 3 (ADR 0065): one notice when runtime plugins
     # are off; the admin area only, never an app-wide banner. In the
     # template the notice and the Plugins card are written with no
     # whitespace of their own (and no HEEx comment, which eats the
     # whitespace before it), so an install without plugins renders /admin
     # byte for byte as before (rollup_unlinked_pages_identical_test.exs).
     # Task 01a25b38 stage 4: the notice also counts plugin jobs whose last
     # run failed (canvas N3/N3b); no jobs query where plugins are off.
     |> assign(
       :plugins_off_line,
       plugins_notice_line(Platform.Plugins.off_count(), failed_job_count())
     )
     # The Plugins card only where runtime plugins are on: elsewhere the page
     # would only say they are off (Settings › Admin still lists it).
     |> assign(:plugins_enabled?, Platform.Plugins.Config.enabled?())
     # Task 01a23287 stage 5: the Headquarters card, only on a rollup
     # location install; nothing renders on any other install.
     |> assign(:rollup_child?, Platform.Rollup.Link.role() == :child)
     # Task 01a22e24 stage 4: the Agent usage panel, nil (no panel) on a
     # self-hosted install. Task 01a22918 stage 4: a hosted install with
     # agent credits off gets the device-only lines; a suspended one keeps
     # its figures.
     |> assign(:agent_usage, AgentUsagePanel.load())
     # Task 01a29583 stage 4: buying or adding credits in that panel.
     |> PlatformWeb.CreditsBuying.init(params, "/admin#agent-usage")
     |> recheck_invoice()
     # Task 01a29583 stage 2: the usage card names what its page counts.
     |> assign(:usage_card, usage_card(Platform.Hosting.UsageMode.mode()))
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

  @doc false
  def plugins_off_line(n), do: plugins_notice_line(n, 0)

  @doc """
  The one rolling Plugins notice on `/admin` (canvas N1 to N3b): `off`
  plugins that are off and `failed` jobs whose last run failed, each count
  with its own plural, or nil when both are zero. N5 ("Nothing needs
  attention in Plugins.") is not drawn: this line is computed per render and
  has no seen state, so a cleared count shows no line (N1).
  """
  @spec plugins_notice_line(term(), term()) :: String.t() | nil
  def plugins_notice_line(off, failed) do
    case {notice_count(off), notice_count(failed)} do
      {0, 0} -> nil
      {off, 0} -> off_phrase(off) <> ". See Plugins."
      {0, failed} -> failed_phrase(failed) <> ". See Plugins."
      {off, failed} -> off_phrase(off) <> " and " <> failed_phrase(failed) <> ". See Plugins."
    end
  end

  # The usage page counts credits, or the calls on the install's own keys.
  defp usage_card(:credits), do: {"Usage", "Credits used this month, by agent."}

  defp usage_card(:api_key) do
    {"Usage / Cost Metering", "Per-task and per-agent usage events, latency, and cost rollups."}
  end

  defp notice_count(n) when is_integer(n) and n > 0, do: n
  defp notice_count(_), do: 0

  defp off_phrase(1), do: "1 plugin is off"
  defp off_phrase(n), do: "#{n} plugins are off"

  defp failed_phrase(1), do: "1 job failed"
  defp failed_phrase(n), do: "#{n} jobs failed"

  defp failed_job_count do
    if Platform.Plugins.Config.enabled?(), do: Platform.Plugins.Jobs.failed_count(), else: 0
  rescue
    _ -> 0
  end

  defp meetings_line do
    PlatformWeb.Components.Meetings.ServiceNotice.admin_line(
      Platform.Meetings.Readiness.summary()
    )
  rescue
    _ -> PlatformWeb.Components.Meetings.ServiceNotice.admin_line(nil)
  end

  # ── Agent usage (task 01a22e24 stage 4) ─────────────────────────────

  @impl true
  def handle_event("agent_usage_retry", _params, socket),
    do: {:noreply, assign(socket, :agent_usage, AgentUsagePanel.load())}

  def handle_event("agent_usage_open_limit", _params, socket) do
    {:noreply, update_panel(socket, &%{&1 | limit_open?: true, limit_error: nil})}
  end

  def handle_event("agent_usage_set_limit", %{"limit" => value}, socket) do
    user = socket.assigns[:current_user_record]

    with {credits, ""} <- Integer.parse(String.trim(to_string(value))),
         {:ok, _balance} <- AgentUsage.set_limit(user, credits * 1000) do
      {:noreply, assign(socket, :agent_usage, AgentUsagePanel.load())}
    else
      {:error, reason} ->
        {:noreply, update_panel(socket, &%{&1 | limit_error: limit_error(reason)})}

      _ ->
        {:noreply, update_panel(socket, &%{&1 | limit_error: "Enter a whole amount."})}
    end
  end

  def handle_event("agent_usage_resume", %{"agent_id" => agent_id}, socket) do
    with true <- Platform.UUID.valid?(agent_id),
         %Platform.Agents.Agent{} = agent <- Platform.Repo.get(Platform.Agents.Agent, agent_id),
         {:ok, _} <- AgentGuard.resume(socket.assigns[:current_user_record], agent) do
      {:noreply, assign(socket, :agent_usage, AgentUsagePanel.load())}
    else
      _ -> {:noreply, put_flash(socket, :error, "Could not resume that agent.")}
    end
  end

  # The last check may be minutes old, and the invoice paid since; so may a call
  # that was refused over it, which nothing but news or a success ends. The page
  # doesn't wait: news comes as `:hosting_entitlement`, a failure as nothing.
  defp recheck_invoice(socket) do
    buying = socket.assigns.buying

    if connected?(socket) and buying != nil and (buying.suspended? or buying.refused?),
      do: Platform.Hosting.CloudLink.recheck()

    socket
  end

  defp update_panel(socket, fun) do
    case socket.assigns[:agent_usage] do
      %{} = panel -> assign(socket, :agent_usage, fun.(panel))
      _ -> socket
    end
  end

  defp limit_error(:above_ceiling), do: "That is above the ceiling set by the install's owner."
  defp limit_error(:below_spent), do: "That is below what this month has already used."
  defp limit_error(:invalid), do: "Enter a whole amount."
  defp limit_error(:forbidden), do: "Only an admin can change the limit."
  defp limit_error(_), do: "The limit couldn't be changed right now."

  # Credits were switched on, or a payment moved on (task 01a29583 stage 4): the
  # panel's figures are read again beside the page. The old ones stay until the
  # new ones are here, and for good if the read fails; so does an open limit form.
  @impl true
  def handle_async(:agent_usage, {:ok, panel}, socket) do
    case {socket.assigns.agent_usage, panel} do
      {%{status: :ok}, %{status: :unavailable}} ->
        {:noreply, socket}

      {%{limit_open?: open?, limit_error: error}, %{status: :ok}} ->
        {:noreply,
         assign(socket, :agent_usage, %{panel | limit_open?: open?, limit_error: error})}

      _ ->
        {:noreply, assign(socket, :agent_usage, panel)}
    end
  end

  def handle_async(:agent_usage, {:exit, _reason}, socket), do: {:noreply, socket}

  # Burrow redesign 24 stage 4: a stray message (a shell broadcast, a late reply)
  # must not crash the page.
  @impl true
  def handle_info(:hosting_entitlement, socket),
    do: {:noreply, start_async(socket, :agent_usage, fn -> AgentUsagePanel.load() end)}

  def handle_info(_msg, socket), do: {:noreply, socket}
end
