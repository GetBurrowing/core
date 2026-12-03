defmodule PlatformWeb.SettingsLive do
  @moduledoc """
  `/settings`: the viewer's own account (task 01a1557a-807f stage 1, re-skinned
  to the masters by task 01a1557a-e538 stage 3: master-mobile.html v3
  :609-627).

  ## Sections

    * Header: a back button (`open_more_sheet`, handled by `ShellLive` on every
      shell page, so it reopens the More sheet this page was reached from) and
      the one `<h1>`, visible below lg and `lg:sr-only` at lg.
    * Profile head: xl avatar, display name and email. Read-only: `name` is
      rewritten from OIDC at every sign-in and there is no status model, so an
      editor here would lie.
    * Appearance: Theme. `phx-click="toggle_theme_picker"` opens the existing
      picker (ShellLive's `:drawer_events` hook). The row's value names the
      stored preset and mode, read from `:current_user_record`, which
      ShellLive's `set_theme` replaces, so the value follows a change without
      a reload.
    * Chat: Move new messages to the top (task 01a1b6fd stage 2).
    * Account: Notifications, Mask names, Learned defaults (task 01a1b6a1
      stage 4: a sheet, `PlatformWeb.SettingsLive.LearnedDefaultsComponent`,
      also opened by `?sheet=learned_defaults`, where every ✦ "Why this?"
      line links), Usage, Admin.
    * Help: Send feedback (task 01a1a6a5 stage 5), only while feedback is
      enabled (see Gating). Then Sign out, last.

  ## Send feedback

  The row opens a sheet holding one form: a two-option kind radiogroup
  ("Something's not working" = problem, "Something would help" = idea), the
  text, and an optional area (`Platform.Feedback.Submission.areas/0`).
  `submit_feedback` calls `Platform.Feedback.PersonForm.submit/2` and
  nothing else: redaction, dedupe, the per-person cap and the broker all run
  behind it, and this LiveView holds no credential and makes no GitHub call.
  A created or duplicate answer replaces the form with a confirmation and a
  link to the issue; rate limited and every other error show a fixed
  sentence and keep the typed text. A raw error code, the redaction report
  or any server text is never rendered.

  ## Notifications (task 01a1557a-e538 stage 4)

  A row that opens a sheet: the "Push on this device" switch, whose state,
  line and action follow the device's push state (`push_state/1`, from the
  shell assigns the PushSubscribe hook keeps), then a `radiogroup` of the
  three levels (`Accounts.notification_level/1`), saved on change through
  `Accounts.put_notification_level/2`, with only the selected level's helper.
  Turning push off is web push only and per browser: `disable_notifications`
  makes the hook unsubscribe and set an opt-out, and ShellLive forgets that
  endpoint for this user with `Platform.Push.unsubscribe_for_user/2`. On the
  native apps the switch is display-only when on.

  ## Mask names

  A `role="switch"` button. Its state is `Accounts.mask_names?/1`, the same
  per-user, 12-hour preference ChatLive and TasksLive seed from on mount.
  `set_mask_names` writes it through `Accounts.put_mask_names/2`, the ONE
  write path for that key. While it is on, the helper also says when it ends,
  in the viewer's own zone (the socket's `timezone` connect param), for
  example "On until 9:41 pm".

  ## Chat: Move new messages to the top (task 01a1b6fd stage 2)

  One `role="switch"` row. Its state is `Accounts.float_new_messages?/1`
  (default on), the setting the chat list's unread-first order reads
  (`PlatformWeb.ChatLive.Partials.ChatList`, `## Order`).
  `set_float_new_messages` writes it through
  `Accounts.put_float_new_messages/2`, which broadcasts `:sidebar_changed` so
  every open chat session re-reads it. Same read-back as Email: the switch
  shows what is STORED, and a failed write reverts it and says so.

  ## Gating

  The page itself is ungated (`PlatformWeb.ModuleGate`'s `@ungated` says
  why). Usage and every Admin sheet row render only when
  `PlatformWeb.ModuleGate.mounts?/2` says the destination's LiveView would
  mount for this actor: the same mapping and the same
  `Platform.Access.module_access?/3` call the mount gate runs, so the row and
  the page cannot disagree (the one pinned exception is 01a15be9, a
  project-scoped prompts.manage holder). The Help section, its Send feedback
  row, the feedback sheet and `?sheet=feedback` exist only while
  `Platform.Feedback.Policy.enabled?/0` holds, read in `mount/3`; the
  `submit_feedback` handler asks the policy again, so a forged event on a
  disabled install does nothing. Users also needs the sign-in admin
  switch (`Platform.SignInAdmin.Config.enabled?/0`), without which its route
  answers 404. The Admin row is absent when no sheet row is visible.

  ## Sign out

  The row is a button that opens a confirm sheet; it never signs out by
  itself. The sheet's confirm is a plain GET link to `/auth/logout` (the only
  logout route; there is no DELETE route), so it carries no phx-click.

  ## Delete account

  Task 01a1934d stage 2 (App Store guideline 5.1.1(v)). The row opens the
  `:delete_account` sheet, which says what is removed and that it can't be
  undone. Its form is a plain CSRF-protected `POST /account/delete`
  (`PlatformWeb.AccountDeletionController`), not a LiveView event; the submit
  stays disabled until the person types DELETE (`delete_account_typed`). A sole
  root admin sees the refusal inline and the submit stays disabled.
  `?sheet=delete_account` (where the controller sends a refused request)
  reopens it.

  ## Blocked people

  Task 01a1934d stage 3 (App Store guideline 1.2). The row opens the
  `:blocked_people` sheet, which lists the people this person blocked and the
  agents they muted, each with Unblock or Unmute. The sheet, its list and its
  Unblock event live in `PlatformWeb.ChatLive.BlockedPeopleComponent`; this
  module owns only the row and the `@sheet` state. `?sheet=blocked_people`
  opens it.

  ## Sheet state

  One `@sheet` assign (`nil | :notifications | :admin | :sign_out |
  :feedback`), set to nil in `mount/3` unless `?sheet=notifications`,
  `?sheet=admin` or (while feedback is enabled) `?sheet=feedback` names one;
  `?sheet=appearance` opens the theme picker instead. Any other value is
  ignored.
  Every link here carries NO phx-click (a bare-string phx-click on a
  `navigate` link throws in LiveView, and a `JS.push` on a redirect link never
  arrives), so navigating away remounts and that is what closes a sheet.
  """
  use PlatformWeb, :live_view

  import PlatformWeb.Components.Sheet
  import PlatformWeb.Components.SupportAccessComponents

  alias Platform.Accounts
  alias Platform.Accounts.ThemePreference
  alias Platform.Feedback.PersonForm
  alias Platform.Feedback.Policy
  alias Platform.Feedback.Submission
  alias Platform.SupportAccess
  alias Platform.SupportAccess.Settings, as: SupportSettings
  alias PlatformWeb.SupportAccessCopy
  alias PlatformWeb.Components.NotificationState
  alias PlatformWeb.MeetingLive.CalendarWindow
  alias PlatformWeb.ModuleGate

  @usage_row %{
    role: "settings-usage",
    label: "Usage",
    path: "/control/usage",
    view: PlatformWeb.UsageLive
  }

  # The Admin sheet's rows, alphabetical by label. Labels are the /admin hub's
  # tile titles in sentence case, so the hub and Settings agree. `:sign_in`
  # marks the row that also needs the sign-in admin switch. `:desktop_only`
  # marks a row hidden below lg (the theme editor is desktop only).
  @admin_rows [
    %{label: "Access", path: "/access", view: PlatformWeb.AccessLive},
    %{
      label: "Agent federation",
      path: "/admin/federation",
      view: PlatformWeb.AdminFederationLive
    },
    %{label: "Branding", path: "/admin/branding", view: PlatformWeb.AdminBrandingLive},
    %{label: "Cohost", path: "/admin/meeting-cohost", view: PlatformWeb.AdminMeetingCohostLive},
    %{label: "Custom roles", path: "/access/roles", view: PlatformWeb.AccessRolesLive},
    %{
      label: "External logins",
      path: "/admin/external-logins",
      view: PlatformWeb.ExternalRecoveryLive
    },
    %{label: "Insights", path: "/admin/insights", view: PlatformWeb.AdminInsightsLive},
    %{
      label: "Link previews",
      path: "/admin/link-unfurls",
      view: PlatformWeb.AdminLinkUnfurlsLive
    },
    %{label: "Orgs", path: "/admin/orgs", view: PlatformWeb.AdminOrgsLive},
    %{label: "Pipeline", path: "/tasks/pipeline", view: PlatformWeb.PipelineLive},
    %{label: "Prompts", path: "/admin/prompts", view: PlatformWeb.AdminPromptsLive},
    %{label: "Prototypes", path: "/admin/prototypes", view: PlatformWeb.AdminPrototypesLive},
    %{label: "Recovery", path: "/admin/recovery", view: PlatformWeb.RecoveryLive},
    %{
      label: "Themes",
      path: "/admin/themes",
      view: PlatformWeb.AdminThemesLive,
      desktop_only: true
    },
    %{label: "Updates", path: "/admin/updates", view: PlatformWeb.AdminUpdatesLive},
    %{label: "User access", path: "/admin/users", view: PlatformWeb.UserAccessLive},
    %{
      label: "Users",
      path: "/admin/sign-in-users",
      view: PlatformWeb.AdminSignInUsersLive,
      sign_in: true
    },
    %{label: "Vault", path: "/admin/vault", view: PlatformWeb.AdminVaultLive}
  ]

  # The one sentence for every feedback error other than rate limited. No
  # error code, redaction report or server text is ever rendered.
  @feedback_failed "Couldn't send your feedback right now. Try again later."

  @impl true
  def mount(params, _session, socket) do
    scope = socket.assigns[:access_scope]

    zone =
      if connected?(socket),
        do: CalendarWindow.resolve_time_zone((get_connect_params(socket) || %{})["timezone"])

    {:ok,
     socket
     |> assign(:page_title, "Settings")
     |> assign(:app_name, Platform.Branding.app_name())
     |> assign(
       :passkey_settings_url,
       if(Platform.SignIn.EmailSetup.enabled?(),
         do: String.trim_trailing(Platform.OIDC.issuer(), "/") <> "/settings/account",
         else: nil
       )
     )
     |> assign(:sheet, nil)
     |> assign(:delete_confirm, "")
     |> assign(:delete_sole_admin?, false)
     |> assign(:delete_failed?, false)
     |> assign(:passkey_add?, false)
     |> assign(:time_zone, zone)
     |> assign(:mask_error, nil)
     |> assign(:level_error, nil)
     |> assign(:mask_names?, Accounts.mask_names?(socket.assigns[:current_user_record]))
     |> assign(:email_error, nil)
     |> assign(:float_error, nil)
     |> assign(
       :float_new_messages?,
       Accounts.float_new_messages?(socket.assigns[:current_user_record])
     )
     |> assign(
       :email_notifications?,
       Accounts.email_notifications?(socket.assigns[:current_user_record])
     )
     |> assign(:usage_row, if(ModuleGate.mounts?(scope, @usage_row.view), do: @usage_row))
     |> assign(:admin_rows, visible_admin_rows(scope))
     |> assign(:feedback_enabled, Policy.enabled?())
     |> assign(
       :install_owner?,
       Platform.InstructionPacks.Owner.authorize(socket.assigns[:current_user_record]) == :ok
     )
     |> reset_feedback()
     |> assign(:support_error, nil)
     |> assign(:support_activity, [])
     |> assign_support()
     |> assign_switcher_keys()
     |> open_from_params(params)}
  end

  # Task 01a1e58b stage 3: `?passkey=add` is where an email-code sign-in
  # lands (`AuthController`), prompting the person to add a passkey for this
  # device. The callout also needs `@passkey_settings_url`.
  @impl true
  def handle_params(params, _uri, socket),
    do: {:noreply, assign(socket, :passkey_add?, params["passkey"] == "add")}

  # Task 01a1ccd4 stage 2: the badge keys other installs' switchers hold for
  # this one (`Platform.Switcher`). Minimal rows; stage 3 styles them.
  defp assign_switcher_keys(socket) do
    keys =
      case socket.assigns[:current_user_record] do
        %Accounts.User{} = user -> Platform.Switcher.list_for_user(user)
        _ -> []
      end

    socket
    |> assign(:switcher_key_count, length(keys))
    |> stream(:switcher_keys, keys, reset: true)
  end

  # ── Support (task 01a1b362 stage 2) ─────────────────────────────────

  @doc false
  # Who sees and flips the Support card: an install admin who is not a vendor
  # support user, on an install with a vendor key configured (without one,
  # nothing can get in and the card would describe a door that isn't there).
  # `SupportSettings.update/2` and `SupportAccess.end_session/2` re-check
  # the first two, so a forged event from anyone else changes nothing.
  def support_admin?(%Accounts.User{support_vendor: true}), do: false

  def support_admin?(%Accounts.User{} = user),
    do:
      Platform.SupportAccess.Config.configured?() and
        Platform.Access.authorize_install(user) == :ok

  def support_admin?(_), do: false

  defp assign_support(socket) do
    if support_admin?(socket.assigns[:current_user_record]) do
      now = DateTime.utc_now()
      settings = SupportSettings.get()
      active = SupportAccess.active_sessions_all(now)

      socket
      |> assign(:support_admin?, true)
      |> assign(:support_settings, settings)
      |> assign(:support_active, active)
      |> assign(
        :support_visits,
        visits(SupportAccess.recent_sessions(5), SupportAccess.recent_refusals(5), now)
      )
    else
      socket
      |> assign(:support_admin?, false)
      |> assign(:support_settings, nil)
      |> assign(:support_active, [])
      |> assign(:support_visits, [])
    end
  end

  @doc false
  # Called by ShellLive's `:support_access` hook on `{:support_access_changed,
  # _}`: a session started or ended, or the switch changed in another tab.
  def on_support_access_changed(socket) do
    socket = assign_support(socket)

    if socket.assigns.sheet == :support_activity and socket.assigns.support_admin?,
      do: assign(socket, :support_activity, SupportAccess.activity()),
      else: socket
  end

  # `?sheet=` (the command palette's Settings items, Burrow redesign 23):
  # opens what the matching row's click opens. Anything else is ignored.
  defp open_from_params(socket, %{"sheet" => "notifications"}),
    do: assign(socket, :sheet, :notifications)

  defp open_from_params(socket, %{"sheet" => "admin"}), do: assign(socket, :sheet, :admin)

  defp open_from_params(socket, %{"sheet" => "learned_defaults"}),
    do: assign(socket, :sheet, :learned_defaults)

  defp open_from_params(%{assigns: %{feedback_enabled: true}} = socket, %{"sheet" => "feedback"}),
    do: assign(socket, :sheet, :feedback)

  defp open_from_params(%{assigns: %{install_owner?: true}} = socket, %{"sheet" => "sharing"}),
    do: assign(socket, :sheet, :sharing)

  defp open_from_params(socket, %{"sheet" => "delete_account"} = params),
    do: socket |> open_delete_account() |> assign(:delete_failed?, params["error"] == "failed")

  defp open_from_params(socket, %{"sheet" => "blocked_people"}),
    do: assign(socket, :sheet, :blocked_people)

  defp open_from_params(socket, %{"sheet" => "appearance"}),
    do: assign(socket, :theme_picker_open, true)

  defp open_from_params(socket, _params), do: socket

  @doc false
  # Public for the test that checks each row against a real mount.
  def admin_rows, do: @admin_rows

  @doc false
  # Public for the test that checks each row against a real mount.
  def visible_admin_rows(scope) do
    sign_in? = Platform.SignInAdmin.Config.enabled?()

    Enum.filter(@admin_rows, fn row ->
      ModuleGate.mounts?(scope, row.view) and (not Map.get(row, :sign_in, false) or sign_in?)
    end)
  end

  @doc """
  The Admin row's value: the first three visible labels, lower-case, joined
  by ", " (prototype :625, 'prompts, orgs, branding').
  """
  @spec admin_summary([map()]) :: String.t()
  def admin_summary(rows),
    do: rows |> Enum.take(3) |> Enum.map_join(", ", &String.downcase(&1.label))

  @doc """
  The Theme row's value, '{preset name} · {mode}', for example
  'Burrow sand · Light'. An org preset (task 01a1557a-fe9b stage 3) shows
  that theme's name from `org_themes`, the published themes the person can
  see: 'Ocean · Dark'.
  """
  @spec theme_value(map(), [Platform.Theming.OrgTheme.t()]) :: String.t()
  def theme_value(%{"preset" => preset, "mode" => mode}, org_themes \\ []) do
    rows =
      ThemePreference.presets() ++
        Enum.map(org_themes, &%{id: Platform.Theming.OrgTheme.preset_id(&1), name: &1.name})

    name = Enum.find_value(rows, preset, fn p -> p.id == preset && p.name end)

    "#{name} · #{String.capitalize(mode)}"
  end

  # The stored preference read against the same visible set the picker
  # shows (ShellLive's `:org_themes`), so the row and the picker agree.
  defp theme_row_value(assigns) do
    org_themes = assigns[:org_themes] || []
    visible = Enum.map(org_themes, &Platform.Theming.OrgTheme.preset_id/1)

    assigns[:current_user_record]
    |> Accounts.theme_preference(visible)
    |> theme_value(org_themes)
  end

  @doc """
  When the mask ends, in the viewer's zone: "On until 9:41 pm". Without a
  known zone the time is UTC and says so. nil when masking is off at `now`.
  """
  @spec mask_until_label(Accounts.User.t() | nil, String.t() | nil, DateTime.t()) ::
          String.t() | nil
  def mask_until_label(user, zone, now \\ DateTime.utc_now()) do
    with true <- Accounts.mask_names?(user, now),
         %DateTime{} = until <- Accounts.mask_names_until(user) do
      "On until " <> PlatformWeb.MaskNamesLabel.clock(until, zone)
    else
      _ -> nil
    end
  end

  @impl true
  def handle_event("revoke_switcher_key", %{"id" => id}, socket) do
    case socket.assigns[:current_user_record] do
      %Accounts.User{} = user ->
        case Platform.Switcher.revoke(user, id) do
          {:ok, key} ->
            {:noreply,
             socket
             |> stream_delete(:switcher_keys, key)
             |> update(:switcher_key_count, &max(&1 - 1, 0))}

          {:error, :not_found} ->
            {:noreply, assign_switcher_keys(socket)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("set_mask_names", params, socket) do
    masked? = params["masked"] in ["true", true]
    # The shell's one web writer refreshes `:current_user_record` on success
    # and leaves it alone on error, so the stored state is read back from it.
    # If it now reads what was asked for, show it; if not, the write failed.
    socket = PlatformWeb.ShellLive.put_mask_names(socket, masked?)
    stored? = Accounts.mask_names?(socket.assigns[:current_user_record])

    if stored? == masked? do
      {:noreply, socket |> assign(:mask_names?, stored?) |> assign(:mask_error, nil)}
    else
      # Revert: the switch keeps showing what is stored.
      {:noreply, assign(socket, :mask_error, "Couldn't save. Your setting hasn't changed.")}
    end
  end

  # Meeting invitation emails (task 01a1a933 stage 4), default on. Same
  # read-back as the mask toggle: the switch shows what is STORED, so a
  # failed write reverts it and says so.
  def handle_event("set_email_notifications", params, socket) do
    enabled? = params["enabled"] in ["true", true]

    case socket.assigns[:current_user_record] do
      %Accounts.User{id: user_id} ->
        case Accounts.put_email_notifications(user_id, enabled?) do
          {:ok, user} ->
            {:noreply,
             socket
             |> assign(:current_user_record, user)
             |> assign(:email_notifications?, Accounts.email_notifications?(user))
             |> assign(:email_error, nil)}

          {:error, _} ->
            {:noreply,
             assign(socket, :email_error, "Couldn't save. Your setting hasn't changed.")}
        end

      _ ->
        {:noreply, assign(socket, :email_error, "Couldn't save. Your setting hasn't changed.")}
    end
  end

  # Chat: move new messages to the top (task 01a1b6fd stage 2). The same
  # read-back as Email: the switch shows what is STORED.
  def handle_event("set_float_new_messages", params, socket) do
    enabled? = params["enabled"] in ["true", true]

    with %Accounts.User{id: user_id} <- socket.assigns[:current_user_record],
         {:ok, user} <- Accounts.put_float_new_messages(user_id, enabled?) do
      {:noreply,
       socket
       |> assign(:current_user_record, user)
       |> assign(:float_new_messages?, Accounts.float_new_messages?(user))
       |> assign(:float_error, nil)}
    else
      _ -> {:noreply, assign(socket, :float_error, "Couldn't save. Your setting hasn't changed.")}
    end
  end

  def handle_event("set_notification_level", %{"level" => level}, socket) do
    case Accounts.put_notification_level(socket.assigns[:current_user_record], level) do
      {:ok, %Accounts.User{} = updated} ->
        {:noreply, socket |> assign(:current_user_record, updated) |> assign(:level_error, nil)}

      {:error, _reason} ->
        # Revert: the radios keep showing what is stored.
        {:noreply, assign(socket, :level_error, "Couldn't save. Your setting hasn't changed.")}
    end
  end

  # One click, no confirm: the switch is undoable, and turning it off is the
  # safe direction. Settings.update/2 re-checks the actor.
  def handle_event("set_support_access", params, socket) do
    enabled? = params["enabled"] in ["true", true]
    user = socket.assigns[:current_user_record]

    if support_admin?(user) do
      case SupportSettings.update(user, %{enabled: enabled?}) do
        {:ok, _settings} ->
          {:noreply, socket |> assign(:support_error, nil) |> assign_support()}

        {:error, _} ->
          {:noreply,
           socket |> assign(:support_error, SupportAccessCopy.save_failed()) |> assign_support()}
      end
    else
      {:noreply, socket}
    end
  end

  # Ends every live session (an admin sign-in and a repair session can run
  # at once; the sentence names them together, so the one button ends both).
  def handle_event("end_support_session", _params, socket) do
    user = socket.assigns[:current_user_record]

    if support_admin?(user) do
      results =
        Enum.map(SupportAccess.active_sessions_all(), &SupportAccess.end_session(user, &1.id))

      error =
        if Enum.all?(results, &(match?({:ok, _}, &1) or &1 == {:error, :already_ended})),
          do: nil,
          else: SupportAccessCopy.end_failed()

      {:noreply, socket |> assign(:support_error, error) |> assign_support()}
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_support_activity", _params, socket) do
    if support_admin?(socket.assigns[:current_user_record]) do
      {:noreply,
       socket
       |> assign(:support_activity, SupportAccess.activity())
       |> assign(:sheet, :support_activity)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("open_notifications_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, :notifications)}

  def handle_event("open_admin_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, :admin)}

  def handle_event("open_sharing_sheet", _params, socket) do
    if Platform.InstructionPacks.Owner.authorize(socket.assigns[:current_user_record]) == :ok,
      do: {:noreply, assign(socket, :sheet, :sharing)},
      else: {:noreply, socket}
  end

  def handle_event("open_learned_defaults_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, :learned_defaults)}

  def handle_event("open_sign_out_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, :sign_out)}

  def handle_event("open_delete_account_sheet", _params, socket),
    do: {:noreply, open_delete_account(socket)}

  def handle_event("open_blocked_people_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, :blocked_people)}

  def handle_event("delete_account_typed", params, socket),
    do: {:noreply, assign(socket, :delete_confirm, to_string(params["confirm"] || ""))}

  def handle_event("close_settings_sheet", _params, socket),
    do: {:noreply, assign(socket, :sheet, nil)}

  def handle_event(
        "open_feedback_sheet",
        _params,
        %{assigns: %{feedback_enabled: true}} = socket
      ),
      do: {:noreply, socket |> reset_feedback() |> assign(:sheet, :feedback)}

  def handle_event("open_feedback_sheet", _params, socket), do: {:noreply, socket}

  def handle_event("validate_feedback", %{"feedback" => params}, socket),
    do: {:noreply, assign(socket, :feedback_form, feedback_form(params))}

  def handle_event("validate_feedback", _params, socket), do: {:noreply, socket}

  def handle_event("submit_feedback", params, socket) do
    form_params = feedback_params(params)
    user = socket.assigns[:current_user_record]

    # Re-checked here, not trusted from mount: a forged event on a disabled
    # install (or one disabled since this page mounted) does nothing.
    cond do
      not Policy.enabled?() ->
        {:noreply, socket}

      not match?(%{id: id} when is_binary(id), user) ->
        {:noreply, socket}

      String.trim(form_params["text"]) == "" ->
        {:noreply, assign(socket, :feedback_form, feedback_form(form_params))}

      true ->
        socket = assign(socket, :feedback_form, feedback_form(form_params))

        case PersonForm.submit(user, form_params) do
          {:ok, %{status: status, issue: %{url: url}}} when status in ["created", "duplicate"] ->
            {:noreply,
             socket
             |> assign(:feedback_result, %{status: status, url: url})
             |> assign(:feedback_error, nil)}

          {:error, %{code: :rate_limited} = error} ->
            {:noreply, assign(socket, :feedback_error, rate_limited_copy(error))}

          _other ->
            {:noreply, assign(socket, :feedback_error, @feedback_failed)}
        end
    end
  end

  @impl true
  def render(assigns) do
    record = assigns[:current_user_record] || %{}

    assigns =
      assigns
      |> assign(:display_name, assigns[:current_user] || Map.get(record, :name) || "Account")
      |> assign(:email, Map.get(record, :email))
      |> assign(:avatar_url, Map.get(record, :avatar_url))
      |> assign(:avatar_seed, Map.get(record, :id) || assigns[:current_user])
      |> assign(:viewer_user_id, Map.get(record, :id))
      |> assign(:theme_value, theme_row_value(assigns))
      |> assign(:level, Accounts.notification_level(assigns[:current_user_record]))
      |> assign(:push_state, push_state(assigns))
      |> assign(
        :mask_until,
        if(assigns.mask_names?,
          do: mask_until_label(assigns[:current_user_record], assigns.time_zone)
        )
      )

    ~H"""
    <div
      id="settings"
      class="h-full overflow-y-auto overscroll-contain bg-base-200 text-base-content pb-4 clears-tab-bar"
    >
      <div class="mx-auto w-full max-w-lg">
        <header class="flex h-[52px] items-center gap-2.5 px-4">
          <button
            type="button"
            phx-click="open_more_sheet"
            aria-label="Back to More"
            data-role="settings-back"
            data-native-back="back"
            class="-ml-2 flex size-11 shrink-0 items-center justify-center rounded-full active:bg-base-100 focus-visible-ring lg:hidden"
          >
            <span class="hero-chevron-left size-5 text-subtle" aria-hidden="true"></span>
          </button>
          <h1 class="min-w-0 flex-1 truncate text-[17px] font-semibold text-base-content lg:sr-only">
            Settings
          </h1>
        </header>

        <div
          data-role="settings-profile"
          class="flex flex-col items-center gap-2 px-4 pt-6 pb-2 text-center"
        >
          <.human_avatar name={@display_name} avatar_url={@avatar_url} seed={@avatar_seed} size="xl" />
          <p class="max-w-full truncate text-lg font-semibold text-base-content">{@display_name}</p>
          <p
            :if={is_binary(@email) and @email != @display_name}
            class="max-w-full truncate text-[13px] text-subtle"
          >
            {@email}
          </p>
        </div>

        <div
          :if={@passkey_add? and @passkey_settings_url}
          id="passkey-add-prompt"
          data-role="passkey-add-prompt"
          class="mx-4 mt-4 rounded-xl border border-edge bg-base-100 px-[18px] py-4 text-base-content"
        >
          <p class="text-[15px] font-semibold text-base-content">Add a passkey for this device</p>
          <p class="mt-1 text-[13px] text-subtle">
            You signed in with an email code. Add a passkey so next time is one tap.
          </p>
          <a
            href={@passkey_settings_url}
            target="_blank"
            rel="noopener"
            data-role="passkey-add-prompt-link"
            class="btn btn-primary mt-3 w-full sm:w-auto"
          >
            Add a passkey <.icon name="hero-arrow-top-right-on-square" class="size-4" />
          </a>
        </div>

        <p class={section_label_class()}>Appearance</p>
        <button
          type="button"
          data-role="settings-theme"
          phx-click="toggle_theme_picker"
          class={row_class()}
        >
          <span class="shrink-0">Theme</span>
          <span class="flex min-w-0 items-center gap-1">
            <span data-role="settings-theme-value" class={value_class()}>{@theme_value}</span>
            <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
          </span>
        </button>

        <p class={section_label_class()} data-role="settings-chat-label">Chat</p>
        <button
          type="button"
          role="switch"
          aria-checked={to_string(@float_new_messages?)}
          phx-click="set_float_new_messages"
          phx-value-enabled={to_string(!@float_new_messages?)}
          data-role="settings-float-new-messages"
          class={row_class()}
        >
          <span class="min-w-0">
            <span class="block">Move new messages to the top</span>
            <span class="block text-xs text-subtle">Off keeps your own order.</span>
          </span>
          <span class={track_class(@float_new_messages?)} aria-hidden="true">
            <span class={knob_class(@float_new_messages?)}></span>
          </span>
        </button>
        <p
          :if={@float_error}
          data-role="settings-float-new-messages-error"
          class="px-[18px] pb-2 text-xs text-subtle"
        >
          {@float_error}
        </p>

        <p class={section_label_class()}>Account</p>
        <button
          type="button"
          phx-click="open_notifications_sheet"
          data-role="settings-notifications"
          class={row_class()}
        >
          <span class="shrink-0">Notifications</span>
          <span class="flex min-w-0 items-center gap-1">
            <span data-role="settings-notifications-value" class={value_class()}>
              {notifications_value(@level, @push_state)}
            </span>
            <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
          </span>
        </button>
        <button
          type="button"
          role="switch"
          aria-checked={to_string(@mask_names?)}
          phx-click="set_mask_names"
          phx-value-masked={to_string(!@mask_names?)}
          data-role="settings-mask-names"
          class={row_class()}
        >
          <span class="min-w-0">
            <span class="block">Mask names</span>
            <span class="block text-xs text-subtle">
              Hides org names in Chat and Tasks, for screen sharing. Turns off after 12 hours.
            </span>
            <span :if={@mask_until} data-role="settings-mask-until" class="block text-xs text-subtle">
              {@mask_until}
            </span>
          </span>
          <span class={track_class(@mask_names?)} aria-hidden="true">
            <span class={knob_class(@mask_names?)}></span>
          </span>
        </button>
        <p
          :if={@mask_error}
          data-role="settings-mask-error"
          class="px-[18px] pb-2 text-xs text-subtle"
        >
          {@mask_error}
        </p>
        <button
          type="button"
          role="switch"
          aria-checked={to_string(@email_notifications?)}
          phx-click="set_email_notifications"
          phx-value-enabled={to_string(!@email_notifications?)}
          data-role="settings-email-notifications"
          class={row_class()}
        >
          <span class="min-w-0">
            <span class="block">Email me meeting invitations</span>
            <span class="block text-xs text-subtle">
              Invitations, cancellations and time changes, with a calendar invite attached.
            </span>
          </span>
          <span class={track_class(@email_notifications?)} aria-hidden="true">
            <span class={knob_class(@email_notifications?)}></span>
          </span>
        </button>
        <p
          :if={@email_error}
          data-role="settings-email-notifications-error"
          class="px-[18px] pb-2 text-xs text-subtle"
        >
          {@email_error}
        </p>

        <button
          type="button"
          phx-click="open_learned_defaults_sheet"
          data-role="settings-learned-defaults"
          class={row_class()}
        >
          <span class="shrink-0">Learned defaults</span>
          <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
        </button>

        <.link
          :if={@usage_row}
          navigate={@usage_row.path}
          data-role={@usage_row.role}
          class={row_class()}
        >
          <span class="shrink-0">{@usage_row.label}</span>
          <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
        </.link>

        <button
          :if={@admin_rows != []}
          type="button"
          phx-click="open_admin_sheet"
          data-role="settings-admin"
          class={row_class()}
        >
          <span class="shrink-0">Admin</span>
          <span class="flex min-w-0 items-center gap-1">
            <span class={value_class()}>{admin_summary(@admin_rows)}</span>
            <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
          </span>
        </button>

        <.support_card
          :if={@support_admin?}
          settings={@support_settings}
          active={@support_active}
          visits={@support_visits}
          zone={@time_zone}
          error={@support_error}
        />

        <div :if={@switcher_key_count > 0} data-role="settings-switcher-keys">
          <p class={section_label_class()}>Unread shown in other installs</p>
          <div id="settings-switcher-keys" phx-update="stream">
            <div
              :for={{dom_id, key} <- @streams.switcher_keys}
              id={dom_id}
              data-role="settings-switcher-key"
              class={row_class()}
            >
              <span class="min-w-0">
                <span class="block truncate">{key.label || key.bound_origin}</span>
                <span class="block truncate text-xs text-subtle">{key.bound_origin}</span>
              </span>
              <button
                type="button"
                phx-click="revoke_switcher_key"
                phx-value-id={key.id}
                data-role="settings-switcher-key-revoke"
                class="shrink-0 rounded-md border border-edge px-2 py-1 text-sm text-base-content active:bg-base-100 focus-visible-ring"
              >
                Remove
              </button>
            </div>
          </div>
        </div>

        <a
          :if={@passkey_settings_url}
          href={@passkey_settings_url}
          target="_blank"
          rel="noopener"
          data-role="settings-passkeys"
          class={row_class()}
        >
          <span class="min-w-0">
            <span class="block">Passkeys and sign-in</span>
            <span class="block text-xs text-subtle">
              Set up Face ID, Touch ID or a passkey on this device.
            </span>
          </span>
          <.icon name="hero-arrow-top-right-on-square" class="size-4 shrink-0 text-subtle" />
        </a>

        <p :if={@install_owner?} class={section_label_class()}>Sharing with Burrow</p>
        <button
          :if={@install_owner?}
          type="button"
          phx-click="open_sharing_sheet"
          data-role="settings-sharing"
          class={row_class()}
        >
          <span>Sharing with Burrow</span><span
            class="hero-chevron-right size-4 text-subtle"
            aria-hidden="true"
          ></span>
        </button>
        <%= if @feedback_enabled do %>
          <p class={section_label_class()} data-role="settings-help-label">Help</p>
          <button
            type="button"
            phx-click="open_feedback_sheet"
            data-role="settings-feedback"
            class={row_class()}
          >
            <span class="min-w-0">
              <span class="block">Send feedback</span>
              <span class="block text-xs text-subtle">
                Tell the Burrow team what's not working or what would help.
              </span>
            </span>
            <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
          </button>
        <% end %>

        <button
          type="button"
          phx-click="open_blocked_people_sheet"
          data-role="settings-blocked-people"
          class={["mt-4", row_class()]}
        >
          <span class="min-w-0">
            <span class="block">Blocked people</span>
            <span class="block text-xs text-subtle">
              People you blocked and agents you muted.
            </span>
          </span>
          <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
        </button>

        <button
          type="button"
          phx-click="open_sign_out_sheet"
          data-role="settings-sign-out"
          class={["mt-4", row_class()]}
        >
          <span class="shrink-0">Sign out</span>
        </button>

        <button
          type="button"
          phx-click="open_delete_account_sheet"
          data-role="settings-delete-account"
          class={["mt-4", row_class()]}
        >
          <span class="shrink-0">Delete account</span>
        </button>
      </div>

      <.sheet
        :if={@support_admin?}
        id="settings-support-activity-sheet"
        open={@sheet == :support_activity}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>{SupportAccessCopy.activity_title()}</:title>
        <p class={sheet_title_class()} aria-hidden="true">{SupportAccessCopy.activity_title()}</p>
        <ul data-role="support-activity-list" class="pb-4">
          <.activity_row :for={event <- @support_activity} event={event} zone={@time_zone} />
        </ul>
        <p
          :if={@support_activity == []}
          data-role="support-activity-empty"
          class="px-[18px] pb-4 text-[13px] text-subtle"
        >
          {SupportAccessCopy.activity_empty()}
        </p>
      </.sheet>

      <.sheet
        id="settings-notifications-sheet"
        open={@sheet == :notifications}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Notifications</:title>
        <p class={sheet_title_class()} aria-hidden="true">Notifications</p>
        <.push_row :if={@push_state != :absent} state={@push_state} user_agent={@user_agent} />

        <p class={[section_label_class(), "pt-4"]} id="settings-level-label">Notify me about</p>
        <div role="radiogroup" aria-labelledby="settings-level-label" data-role="settings-levels">
          <button
            :for={opt <- levels()}
            type="button"
            role="radio"
            aria-checked={to_string(opt.value == @level)}
            phx-click="set_notification_level"
            phx-value-level={opt.value}
            data-role="settings-level"
            data-level={opt.value}
            class={sheet_row_class()}
          >
            <span class="min-w-0">
              <span class="block">{opt.label}</span>
              <span
                :if={opt.value == @level}
                data-role="settings-level-helper"
                class="block text-xs text-subtle"
              >
                {opt.helper}
              </span>
            </span>
            <span class={radio_class(opt.value == @level)} aria-hidden="true">
              <span :if={opt.value == @level} class="size-2.5 rounded-full bg-primary"></span>
            </span>
          </button>
        </div>
        <p
          :if={@level_error}
          data-role="settings-level-error"
          class="px-[18px] pb-2 text-xs text-subtle"
        >
          {@level_error}
        </p>
      </.sheet>

      <.sheet
        id="settings-learned-defaults-sheet"
        open={@sheet == :learned_defaults}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Learned defaults</:title>
        <p class={sheet_title_class()} aria-hidden="true" data-role="learned-defaults-title">
          Learned defaults
        </p>
        <.live_component
          :if={@sheet == :learned_defaults and is_binary(@viewer_user_id)}
          module={PlatformWeb.SettingsLive.LearnedDefaultsComponent}
          id="learned-defaults"
          user_id={@viewer_user_id}
        />
      </.sheet>

      <.sheet
        id="settings-admin-sheet"
        open={@sheet == :admin}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Admin</:title>
        <p class={sheet_title_class()} aria-hidden="true">Admin</p>
        <nav aria-label="Admin pages">
          <.link
            :for={row <- @admin_rows}
            navigate={row.path}
            data-role="settings-admin-row"
            data-path={row.path}
            class={[sheet_row_class(), Map.get(row, :desktop_only, false) && "max-lg:hidden"]}
          >
            <span class="min-w-0 truncate">{row.label}</span>
            <span class="hero-chevron-right size-4 shrink-0 text-subtle" aria-hidden="true"></span>
          </.link>
        </nav>
      </.sheet>

      <.sheet
        :if={@feedback_enabled}
        id="settings-feedback-sheet"
        open={@sheet == :feedback}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Send feedback</:title>
        <p class={sheet_title_class()} aria-hidden="true">Send feedback</p>
        <div
          :if={@feedback_result}
          data-role="feedback-confirmation"
          data-status={@feedback_result.status}
          class="px-[18px] pb-4 text-[15px] text-base-content"
        >
          <p :if={@feedback_result.status == "created"}>Thanks, it's been sent.</p>
          <p :if={@feedback_result.status == "duplicate"}>
            Thanks. Someone already reported this, so we've linked you to it.
          </p>
          <a
            href={@feedback_result.url}
            target="_blank"
            rel="noopener"
            data-role="feedback-issue-link"
            class="mt-3 inline-flex items-center gap-1 font-semibold text-base-content underline underline-offset-2 focus-visible-ring"
          >
            View it on GitHub
            <span class="hero-arrow-top-right-on-square size-4" aria-hidden="true"></span>
          </a>
        </div>
        <.form
          :if={is_nil(@feedback_result)}
          for={@feedback_form}
          id="settings-feedback-form"
          phx-change="validate_feedback"
          phx-submit="submit_feedback"
          class="flex flex-col gap-4 px-[18px] pb-4"
        >
          <fieldset>
            <legend id="feedback-kind-label" class="pb-2 text-[13px] font-semibold text-base-content">
              What kind of feedback?
            </legend>
            <div
              role="radiogroup"
              aria-labelledby="feedback-kind-label"
              data-role="feedback-kind"
              class="flex flex-col gap-2"
            >
              <label
                :for={opt <- feedback_kinds()}
                class="flex min-h-11 cursor-pointer items-center gap-3 rounded-[var(--radius-field)] text-[15px] text-base-content"
              >
                <input
                  type="radio"
                  name={@feedback_form[:kind].name}
                  value={opt.value}
                  checked={@feedback_form[:kind].value == opt.value}
                  data-kind={opt.value}
                  class="radio radio-primary radio-sm focus-visible-ring"
                />
                <span>{opt.label}</span>
              </label>
            </div>
          </fieldset>

          <div class="flex flex-col gap-1">
            <label for="feedback-text" class="text-[13px] font-semibold text-base-content">
              What happened, or what would help?
            </label>
            <textarea
              id="feedback-text"
              name={@feedback_form[:text].name}
              required
              maxlength="2000"
              rows="5"
              data-role="feedback-text"
              aria-describedby="feedback-text-help"
              class="textarea w-full rounded-[var(--radius-field)] bg-base-100 text-[15px] text-base-content placeholder:text-subtle focus-visible-ring"
            >{@feedback_form[:text].value}</textarea>
            <p id="feedback-text-help" class="text-xs text-subtle">
              Don't include passwords or keys. Anything that looks like one is removed before sending.
            </p>
          </div>

          <div class="flex flex-col gap-1">
            <label for="feedback-area" class="text-[13px] font-semibold text-base-content">
              Which area? (optional)
            </label>
            <select
              id="feedback-area"
              name={@feedback_form[:area].name}
              data-role="feedback-area"
              class="select w-full rounded-[var(--radius-field)] bg-base-100 text-[15px] text-base-content focus-visible-ring"
            >
              <option value="" selected={@feedback_form[:area].value in [nil, ""]}>Not sure</option>
              <option
                :for={area <- Submission.areas()}
                value={area}
                selected={@feedback_form[:area].value == area}
              >
                {area_label(area)}
              </option>
            </select>
          </div>

          <p
            :if={@feedback_error}
            data-role="feedback-error"
            role="alert"
            class="flex items-start gap-2 text-[13px] text-base-content"
          >
            <span class="hero-exclamation-circle size-4 mt-0.5 shrink-0" aria-hidden="true"></span>
            <span>{@feedback_error}</span>
          </p>

          <button
            type="submit"
            data-role="feedback-submit"
            disabled={blank?(@feedback_form[:text].value)}
            phx-disable-with="Sending…"
            class="btn btn-primary min-h-11 w-full rounded-[var(--radius-field)] focus-visible-ring"
          >
            Send
          </button>
        </.form>
      </.sheet>

      <.sheet id="settings-sharing-sheet" open={@sheet == :sharing} on_close="close_settings_sheet">
        <:title>Sharing with Burrow</:title>
        <div :if={@sheet == :sharing} class="px-4 pb-6">
          <.live_component
            module={PlatformWeb.InstructionPacksComponent}
            id="settings-instruction-packs"
            actor={@current_user_record}
          />
        </div>
      </.sheet>
      <.sheet
        id="settings-sign-out-sheet"
        open={@sheet == :sign_out}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Sign out of {@app_name} on this device?</:title>
        <p class={sheet_title_class()} aria-hidden="true" data-role="settings-sign-out-title">
          Sign out of {@app_name} on this device?
        </p>
        <.link
          href={~p"/auth/logout"}
          data-role="settings-sign-out-confirm"
          class={[sheet_row_class(), "min-h-[52px] font-semibold"]}
        >
          Sign out
        </.link>
        <button
          type="button"
          phx-click="close_settings_sheet"
          data-role="settings-sign-out-cancel"
          class={[sheet_row_class(), "min-h-[52px]"]}
        >
          Cancel
        </button>
      </.sheet>

      <.live_component
        module={PlatformWeb.ChatLive.BlockedPeopleComponent}
        id="settings-blocked-people"
        open={@sheet == :blocked_people}
        user_id={@viewer_user_id}
      />

      <.sheet
        id="settings-delete-account-sheet"
        open={@sheet == :delete_account}
        placement={:bottom}
        on_close="close_settings_sheet"
        swipe_dismiss
        handle_close
      >
        <:title>Delete your {@app_name} account?</:title>
        <p
          class={sheet_title_class()}
          aria-hidden="true"
          data-role="settings-delete-account-title"
        >
          Delete your {@app_name} account?
        </p>
        <div class="flex flex-col gap-3 px-[18px] pb-2 text-[15px] text-base-content">
          <ul class="flex list-disc flex-col gap-1 pl-5" data-role="settings-delete-account-removed">
            <li>Your name, email address and photo are removed.</li>
            <li>You're signed out everywhere, and push notifications to your devices stop.</li>
            <li>
              Messages you sent stay in their spaces, shown as from "{Accounts.deleted_name()}".
            </li>
          </ul>
          <p class="font-semibold" data-role="settings-delete-account-irreversible">
            This can't be undone.
          </p>
          <p
            :if={@delete_sole_admin?}
            data-role="settings-delete-account-sole-admin"
            role="alert"
            class="flex items-start gap-2 text-[13px] text-base-content"
          >
            <span class="hero-exclamation-circle size-4 mt-0.5 shrink-0" aria-hidden="true"></span>
            <span>
              You're the only admin of this {@app_name}. Make someone else an admin before you delete your account.
            </span>
          </p>
          <p
            :if={@delete_failed?}
            data-role="settings-delete-account-failed"
            role="alert"
            class="flex items-start gap-2 text-[13px] text-base-content"
          >
            <span class="hero-exclamation-circle size-4 mt-0.5 shrink-0" aria-hidden="true"></span>
            <span>Couldn't delete your account. Nothing was changed. Try again later.</span>
          </p>
          <.form
            for={%{}}
            id="settings-delete-account-form"
            action={~p"/account/delete"}
            method="post"
            phx-change="delete_account_typed"
            class="flex flex-col gap-2"
          >
            <label for="settings-delete-account-confirm" class="text-[13px] font-semibold">
              Type DELETE to confirm
            </label>
            <input
              id="settings-delete-account-confirm"
              type="text"
              name="confirm"
              value={@delete_confirm}
              autocomplete="off"
              autocapitalize="characters"
              spellcheck="false"
              disabled={@delete_sole_admin?}
              data-role="settings-delete-account-input"
              class="input w-full rounded-[var(--radius-field)] bg-base-100 text-[15px] text-base-content focus-visible-ring"
            />
            <button
              type="submit"
              data-role="settings-delete-account-confirm"
              disabled={@delete_sole_admin? or not delete_confirmed?(@delete_confirm)}
              class="btn btn-error min-h-[52px] w-full rounded-[var(--radius-field)] text-[15px] font-semibold"
            >
              Delete account
            </button>
          </.form>
        </div>
        <button
          type="button"
          phx-click="close_settings_sheet"
          data-role="settings-delete-account-cancel"
          class={[sheet_row_class(), "min-h-[52px]"]}
        >
          Cancel
        </button>
      </.sheet>
    </div>
    """
  end

  @feedback_kinds [
    %{value: "problem", label: "Something's not working"},
    %{value: "idea", label: "Something would help"}
  ]

  @area_labels %{
    "chat" => "Chat",
    "tasks" => "Tasks",
    "calendar" => "Calendar",
    "meetings" => "Meetings",
    "inbox" => "Inbox",
    "voice" => "Voice",
    "canvases" => "Canvases",
    "agents" => "Agents",
    "settings" => "Settings",
    "other" => "Something else"
  }

  @doc false
  def feedback_kinds, do: @feedback_kinds

  @doc false
  def area_label(area), do: Map.get(@area_labels, area, String.capitalize(area))

  @doc """
  The rate-limited sentence, with the wait rounded up to whole minutes (at
  least 1).
  """
  @spec rate_limited_copy(map()) :: String.t()
  def rate_limited_copy(error) do
    minutes =
      case Map.get(error, :retry_after_seconds) do
        s when is_integer(s) and s > 0 -> max(1, div(s + 59, 60))
        _ -> 60
      end

    "You've sent a lot of feedback recently. Try again in about #{minutes} minutes."
  end

  defp reset_feedback(socket) do
    socket
    |> assign(:feedback_form, feedback_form(%{}))
    |> assign(:feedback_result, nil)
    |> assign(:feedback_error, nil)
  end

  defp feedback_params(%{"feedback" => params}) when is_map(params),
    do: normalize_feedback(params)

  defp feedback_params(_params), do: normalize_feedback(%{})

  defp normalize_feedback(params) do
    kind = if params["kind"] == "idea", do: "idea", else: "problem"
    text = if is_binary(params["text"]), do: params["text"], else: ""
    area = if params["area"] in Submission.areas(), do: params["area"], else: ""
    %{"kind" => kind, "text" => text, "area" => area}
  end

  defp feedback_form(params), do: to_form(normalize_feedback(params), as: :feedback)

  defp blank?(value), do: not is_binary(value) or String.trim(value) == ""

  @levels [
    %{
      value: "all",
      label: "All messages",
      word: "all messages",
      helper: "A push for every message in your spaces while you're not in that space."
    },
    %{
      value: "mentions",
      label: "Mentions and direct messages",
      word: "mentions and DMs",
      helper: "A push when someone mentions you, uses @here, or messages you directly."
    },
    %{
      value: "direct",
      label: "Only direct mentions",
      word: "direct mentions only",
      helper:
        "You'll still get a push when someone mentions you directly. " <>
          "Calls still ring; everything else waits in your Inbox."
    }
  ]

  @doc false
  def levels, do: @levels

  @doc """
  The device's push state for the "Push on this device" row, from the shell
  assigns the PushSubscribe hook keeps (`:push_permission`,
  `:push_auto_denied`, `:push_native_platform`, `:push_registration_failed`,
  `:push_opted_out`). `:absent` means the row is not rendered (unknown or
  unsupported).
  """
  @spec push_state(map()) ::
          :absent
          | :prompt
          | :on
          | :opted_out
          | :blocked
          | :auto_denied
          | :subscribe_failed
          | :no_participant
          | :android_off
          | :native_on
  def push_state(assigns) do
    permission = assigns[:push_permission]
    native = assigns[:push_native_platform]
    failed = assigns[:push_registration_failed]

    cond do
      permission in [nil, "unknown", "unsupported"] -> :absent
      native == "android" and permission in ["prompt", "denied"] -> :android_off
      permission == "granted" and failed == :subscribe_failed -> :subscribe_failed
      permission == "granted" and failed == :no_participant -> :no_participant
      permission == "granted" and native in ["android", "ios"] -> :native_on
      permission == "granted" and assigns[:push_opted_out] == true -> :opted_out
      permission == "granted" -> :on
      permission == "denied" and assigns[:push_auto_denied] == true -> :auto_denied
      permission == "denied" -> :blocked
      true -> :prompt
    end
  end

  @doc "The Notifications row's value: '{level} · push {on | off | blocked | failed}'."
  @spec notifications_value(String.t(), atom()) :: String.t()
  def notifications_value(level, push_state) do
    word = Enum.find_value(@levels, "mentions and DMs", &(&1.value == level && &1.word))

    case push_word(push_state) do
      nil -> word
      push -> "#{word} · push #{push}"
    end
  end

  defp push_word(:absent), do: nil
  defp push_word(state) when state in [:on, :native_on], do: "on"
  defp push_word(state) when state in [:blocked, :auto_denied], do: "blocked"
  defp push_word(state) when state in [:subscribe_failed, :no_participant], do: "failed"
  defp push_word(_off), do: "off"

  # Rows sit on the base-200 ground; a pressed row is base-100. No dividers
  # and no hover (the phone list ruling).
  defp open_delete_account(socket) do
    sole_admin? =
      case socket.assigns[:current_user_record] do
        %Accounts.User{} = user -> Accounts.sole_admin?(user)
        _ -> false
      end

    socket
    |> assign(:sheet, :delete_account)
    |> assign(:delete_confirm, "")
    |> assign(:delete_sole_admin?, sole_admin?)
    |> assign(:delete_failed?, false)
  end

  defp delete_confirmed?(typed), do: typed == PlatformWeb.AccountDeletionController.confirm_word()

  defp row_class do
    "flex w-full min-h-[52px] items-center justify-between gap-3 px-[18px] py-3.5 " <>
      "text-left text-[15px] text-base-content active:bg-base-100 focus-visible-ring"
  end

  # Sheet rows sit on the base-100 sheet; a pressed row is base-200.
  defp sheet_row_class do
    "flex w-full min-h-11 items-center justify-between gap-3 px-[18px] py-3 " <>
      "text-left text-[15px] text-base-content active:bg-base-200 focus-visible-ring"
  end

  # `handle_close` makes the sheet's handle a real Close button with
  # `touch-action: none`, so a touch swipe-down on it closes the sheet (a bare
  # `.sheet-handle` div is `touch-action: auto`: the browser claims the pan
  # and sends pointercancel). It also hides the title visually, so each sheet
  # draws a visible, aria-hidden copy; the accessible title stays in `:title`.
  defp sheet_title_class,
    do: "px-[18px] pt-1 pb-2 text-[17px] font-semibold text-base-content"

  defp value_class, do: "min-w-0 truncate text-[13px] text-subtle"

  defp section_label_class,
    do: "px-[18px] pt-3.5 pb-1 text-xs font-semibold uppercase tracking-[.08em] text-subtle"

  defp radio_class(selected?) do
    [
      "flex size-5 shrink-0 items-center justify-center rounded-full border-2",
      if(selected?, do: "border-primary", else: "border-subtle")
    ]
  end

  # Settings → Support (task 01a1b362 stage 2; canvas 01a1b362-e9b9 node
  # layout): the switch, ONE sentence that is true right now, and the recent
  # visits. The switch is the page's existing toggle (primary when on); the
  # End session button is secondary; nothing else here is primary.
  attr(:settings, :map, required: true)
  attr(:active, :list, required: true)
  attr(:visits, :list, required: true)
  attr(:zone, :string, default: nil)
  attr(:error, :string, default: nil)

  defp support_card(assigns) do
    enabled? = assigns.settings.enabled

    state =
      cond do
        not enabled? -> :off
        assigns.active != [] -> :active
        true -> :idle
      end

    assigns =
      assigns
      |> assign(:enabled?, enabled?)
      |> assign(:state, state)
      |> assign(:operators, assigns.active |> Enum.map(& &1.operator_name) |> Enum.uniq())
      |> assign(
        :sentence,
        if(Enum.any?(assigns.active, &(&1.kind == "agent")),
          do: SupportAccessCopy.active_agent_sentence(),
          else:
            SupportAccessCopy.active_sentence(
              assigns.active
              |> Enum.map(& &1.operator_name)
              |> Enum.uniq()
            )
        )
      )
      |> assign(
        :invitations,
        assigns.active
        |> Enum.filter(&(&1.invited_by_email && &1.invited_at))
        |> Enum.uniq_by(& &1.invitation_id)
      )
      |> assign(
        :until,
        if(assigns.active != [],
          do: assigns.active |> Enum.map(& &1.not_after) |> Enum.max(DateTime)
        )
      )

    ~H"""
    <section id="support" data-role="settings-support" data-state={@state}>
      <p class={section_label_class()} data-role="settings-support-label">
        {SupportAccessCopy.section_label()}
      </p>
      <button
        type="button"
        role="switch"
        aria-checked={to_string(@enabled?)}
        phx-click="set_support_access"
        phx-value-enabled={to_string(!@enabled?)}
        data-role="settings-support-switch"
        class={row_class()}
      >
        <span class="min-w-0 font-semibold" data-role="settings-support-title">
          {SupportAccessCopy.card_title()}
        </span>
        <span class={track_class(@enabled?)} aria-hidden="true">
          <span class={knob_class(@enabled?)}></span>
        </span>
      </button>
      <div class="px-[18px] pb-2 text-[15px] text-base-content">
        <p :if={@state == :idle} data-role="settings-support-sentence">
          {SupportAccessCopy.idle_sentence()}
        </p>
        <div
          :if={@state == :active}
          class="flex flex-wrap items-center justify-between gap-x-3 gap-y-2"
        >
          <p class="min-w-0" data-role="settings-support-sentence">
            {elem(@sentence, 0)}<span
              class="font-mono"
              data-role="settings-support-until"
            >{clock(@until, @zone)}</span>{elem(@sentence, 1)}
            <.invited_line
              :for={s <- @invitations}
              owner={s.invited_by_email}
              at={s.invited_at}
              zone={@zone}
            />
          </p>
          <button
            type="button"
            phx-click="end_support_session"
            data-confirm={SupportAccessCopy.end_confirm()}
            data-role="settings-support-end"
            class="min-h-11 shrink-0 rounded-full border border-edge px-4 text-[13px] font-semibold text-base-content active:bg-base-100 focus-visible-ring"
          >
            {SupportAccessCopy.end_session()}
          </button>
        </div>
        <p :if={@state == :off} data-role="settings-support-sentence">
          {SupportAccessCopy.off_sentence()}
        </p>
        <p :if={@error} data-role="settings-support-error" class="pt-1 text-xs text-subtle">
          {@error}
        </p>
        <p
          :if={@settings.state_file_error}
          data-role="settings-support-pending"
          class="pt-1 text-xs text-subtle"
        >
          {SupportAccessCopy.state_file_pending()}
        </p>
      </div>

      <p class={section_label_class()} data-role="settings-support-history-label">
        {SupportAccessCopy.history_heading()}
      </p>
      <ul class="px-[18px]" data-role="settings-support-history">
        <.visit_row :for={visit <- @visits} visit={visit} zone={@zone} />
      </ul>
      <p
        :if={@visits == []}
        data-role="settings-support-history-empty"
        class="px-[18px] py-1.5 text-[13px] text-subtle"
      >
        {SupportAccessCopy.history_empty()}
      </p>
      <button
        type="button"
        phx-click="open_support_activity"
        data-role="settings-support-all"
        class={row_class()}
      >
        <span class="min-w-0">{SupportAccessCopy.view_all()}</span>
      </button>
    </section>
    """
  end

  # "Push on this device": one switch whose state, line and action follow the
  # device's push state (see `push_state/1` and the stage 4 state table). The
  # shared sentences come from `NotificationState`, so /inbox and Settings
  # render one source. The subscribe-failed line was the one error-coloured
  # line; task 01a1557a-e538 stage 5's painted guard measured error on
  # base-100 under 4.5:1 in five variants (burrow light 3.74), so by the
  # stage's named fallback it is base-content: its words carry the meaning.
  attr(:state, :atom, required: true)
  attr(:user_agent, :string, default: nil)

  defp push_row(assigns) do
    assigns =
      assigns
      |> assign(:on?, assigns.state in [:on, :native_on])
      |> assign(:event, push_action(assigns.state))
      |> assign(:browser, NotificationState.browser_family(assigns.user_agent))

    ~H"""
    <div data-role="settings-push" data-state={Atom.to_string(@state)}>
      <button
        type="button"
        role="switch"
        aria-checked={to_string(@on?)}
        aria-disabled={if(is_nil(@event), do: "true")}
        disabled={@state == :auto_denied}
        phx-click={@event}
        data-role="settings-push-switch"
        class={sheet_row_class()}
      >
        <span class="min-w-0">Push on this device</span>
        <span class={track_class(@on?)} aria-hidden="true">
          <span class={knob_class(@on?)}></span>
        </span>
      </button>
      <div :if={@state not in [:on, :prompt, :opted_out]} class="px-[18px] pb-3">
        <p :if={@state == :blocked} data-role="settings-push-line" class="text-xs text-subtle">
          Blocked in your browser settings.
        </p>
        <details
          :if={@state == :blocked}
          data-role="settings-push-how"
          class="mt-1 text-xs text-subtle"
        >
          <summary class="focus-visible-ring">How to allow</summary>
          <p class="mt-1">{NotificationState.denied_instruction(@browser)}</p>
        </details>
        <p :if={@state == :auto_denied} data-role="settings-push-line" class="text-xs text-subtle">
          {copy(NotificationState.auto_denied_copy())}
        </p>
        <p
          :if={@state == :no_participant}
          data-role="settings-push-line"
          class="text-xs text-subtle"
        >
          {copy(NotificationState.no_participant_copy())}
        </p>
        <p :if={@state == :android_off} data-role="settings-push-line" class="text-xs text-subtle">
          {copy(NotificationState.android_off_copy())}
        </p>
        <p :if={@state == :native_on} data-role="settings-push-line" class="text-xs text-subtle">
          Turn off in your phone's settings.
        </p>
        <div :if={@state == :subscribe_failed} class="flex items-center justify-between gap-3">
          <p data-role="settings-push-line" class="text-xs text-error">
            Couldn't turn on notifications on this device.
          </p>
          <button
            type="button"
            phx-click="enable_notifications"
            data-role="settings-push-retry"
            class="shrink-0 rounded-full px-3 py-1.5 text-xs font-semibold text-base-content active:bg-base-200 focus-visible-ring"
          >
            Try again
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp copy({headline, detail}), do: headline <> " " <> detail

  defp push_action(state) when state in [:prompt, :opted_out, :android_off, :subscribe_failed],
    do: "enable_notifications"

  defp push_action(:on), do: "disable_notifications"
  defp push_action(_state), do: nil

  # Prototype `.switch` :288-291: a 44x26 track, a 20px knob with a 3px inset.
  defp track_class(on?) do
    [
      "relative inline-flex h-[26px] w-11 shrink-0 rounded-full transition-colors motion-reduce:transition-none",
      if(on?, do: "bg-primary", else: "bg-subtle")
    ]
  end

  defp knob_class(on?) do
    [
      "absolute top-[3px] left-[3px] size-5 rounded-full transition-transform motion-reduce:transition-none",
      if(on?, do: "translate-x-[18px] bg-primary-content", else: "bg-base-100")
    ]
  end
end
