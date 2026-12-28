defmodule PlatformWeb.SettingsLiveTest do
  @moduledoc """
  `/settings` (task 01a1557a-807f stage 1; re-skinned with the Admin sheet,
  the Mask names switch and the Sign out confirm by task 01a1557a-e538 stage
  3).

  Gated rows are checked against REAL mounts, not against a restatement of
  the rules: for each actor, a row is present exactly when `live/2` of its
  path succeeds for that actor.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest
  import Platform.MaskAssertions
  import Platform.TenancyFixtures

  alias Platform.Access.{Grant, Grants, Scope}
  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.{Repo, Tasks, Tenancy}
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.{ModuleGate, SettingsLive}

  @settings_path "lib/platform_web/live/settings_live.ex"

  defp user!(role, org_id, external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "settings-#{n}@example.com",
        name: "Settings User #{n}",
        oidc_sub: "settings-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: org_id,
      role: role,
      external: external?
    })
    |> Repo.insert!()

    user
  end

  defp member!, do: user!("member", acme_org_id())
  defp root!, do: user!("admin", acme_org_id())
  defp guest!, do: user!("member", tenant_org_id("settings-guest"), true)

  # A member whose org has the experiments module locked for them: the
  # nearest thing to "a member without experiments.read".
  defp without_experiments! do
    user = member!()

    {:ok, _} =
      Grants.deny(%{
        principal: {:user, user.id},
        permission: "experiments",
        resource: {:module, acme_org_id()}
      })

    user
  end

  # A child-org member holding a project-scoped prompts.manage grant: the
  # nearest thing to a "prompts module admin" short of root.
  defp prompts_grantee! do
    child = tenant_org_id("settings-prompts-#{System.unique_integer([:positive])}")
    user = user!("member", child)
    {:ok, project} = Tasks.create_project(%{name: "Settings prompts scope", org_id: child})
    {:ok, _} = Grants.grant(%{principal: user, permission: "prompts.manage", resource: project})
    user
  end

  # A member of every org (admin in Acme): what Tasks' viewer-scoped rail needs.
  defp everywhere! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "settings-all-#{n}@example.com",
        name: "Settings All #{n}",
        oidc_sub: "settings-all-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })

    Enum.each(Tenancy.list_orgs(), fn org ->
      role = if org.slug == "acme", do: "admin", else: "member"

      %OrgMembership{}
      |> OrgMembership.changeset(%{user_id: user.id, org_id: org.id, role: role})
      |> Repo.insert!()
    end)

    user
  end

  defp authed(user), do: build_conn() |> init_test_session(current_user_id: user.id)

  defp scope(user), do: Scope.for_user(Accounts.get_user(user.id))

  defp query(html, selector), do: html |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp roles(html), do: html |> query("[data-role^=settings-]") |> LazyHTML.attribute("data-role")

  defp admin_labels(html) do
    html
    |> query("#settings-admin-sheet [data-role=settings-admin-row]")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  # A page mounts when its GET answers 200 AND the connected mount does not
  # redirect. A plug that answers 404 or redirects (an external user fenced
  # off a route, the sign-in switch off) is "does not mount".
  defp mounts?(user, path) do
    conn = get(authed(user), path)

    conn.status == 200 and
      match?({:ok, _view, _html}, live(conn))
  end

  # `/settings` for any actor. A guest's direct GET is fenced by the external
  # scope plug, so a guest reaches it in-app from /chat, as a guest would.
  defp settings(user) do
    conn = authed(user)

    if get(conn, "/settings").status == 200 do
      live(conn, "/settings")
    else
      {:ok, chat, _} = live(conn, "/chat")
      live_redirect(chat, to: "/settings")
    end
  end

  defp open_admin(view), do: view |> element("[data-role=settings-admin]") |> render_click()

  # The admin pages Settings offers a person, however it offers them: the
  # sheet's rows behind "Admin", or the one page named directly (task
  # 01a2522a stage 4: with exactly one visible page there is no "Admin").
  defp offered_admin_labels(view) do
    cond do
      has_element?(view, "[data-role=settings-admin]") ->
        view |> open_admin() |> admin_labels()

      has_element?(view, "[data-role=settings-admin-page]") ->
        [view |> element("[data-role=settings-admin-page]") |> render() |> text_of()]

      true ->
        []
    end
  end

  defp text_of(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()

  describe "layout" do
    test "#settings is on base-200 with one h1 'Settings', a back button and an xl avatar" do
      {:ok, _view, html} = live(authed(member!()), "/settings")
      [root] = query(html, "#settings") |> Enum.to_list()
      assert LazyHTML.attribute(root, "class") |> hd() =~ "bg-base-200"

      assert [h1] = query(html, "#settings h1") |> Enum.to_list()
      assert LazyHTML.text(h1) |> String.trim() == "Settings"

      assert query(html, "[data-role=settings-back]") |> LazyHTML.attribute("phx-click") ==
               ["open_more_sheet"]

      # Task 01a1fa7c stage 3: the iPhone Duo's native Back mirrors it.
      assert query(html, "[data-role=settings-back]") |> LazyHTML.attribute("data-native-back") ==
               ["back"]

      assert query(html, "[data-role=settings-profile] .size-\\[72px\\]") |> Enum.count() == 1
    end

    test "the back button opens the More sheet on /settings" do
      {:ok, view, _html} = live(authed(member!()), "/settings")
      refute :sys.get_state(view.pid).socket.assigns.more_sheet_open
      view |> element("[data-role=settings-back]") |> render_click()
      assert :sys.get_state(view.pid).socket.assigns.more_sheet_open
    end

    test "the profile head shows the name and the email in text-subtle" do
      member = member!()
      {:ok, view, _html} = live(authed(member), "/settings")

      assert view |> element("[data-role=settings-profile]") |> render() =~ member.name
      assert has_element?(view, "[data-role=settings-profile] p.text-subtle", member.email)
    end

    test "a root admin sees the rows in order, Sign out last" do
      {:ok, _view, html} = live(authed(root!()), "/settings")

      top_level =
        html
        |> roles()
        |> Enum.filter(
          &(&1 in ~w(settings-back settings-profile settings-theme settings-notifications
                     settings-mask-names settings-usage settings-admin settings-sign-out))
        )

      assert top_level ==
               ~w(settings-back settings-profile settings-theme settings-notifications
               settings-mask-names settings-usage settings-admin settings-sign-out)
    end

    # Burrow redesign 22 stage 1: the account menu is gone (the sidebar's
    # user row links here, where Sign out lives) and the theme picker's lg
    # popover lives in the sidebar, still hidden below lg.
    test "no account menu; the theme picker's lg popover is hidden below lg" do
      {:ok, _view, html} = live(authed(member!()), "/settings")

      assert query(html, "#account-menu") |> Enum.to_list() == []
      [el] = query(html, "#sidebar #theme-picker") |> Enum.to_list()
      assert LazyHTML.attribute(el, "class") |> hd() =~ "max-lg:hidden"
    end
  end

  describe "theme" do
    test "clicking Theme opens the existing theme picker sheet" do
      {:ok, view, _html} = live(authed(member!()), "/settings")

      refute has_element?(view, "#theme-picker-sheet[data-open=true]")
      view |> element("[data-role=settings-theme]") |> render_click()

      assert has_element?(view, "#theme-picker-sheet[data-open=true]")
      assert :sys.get_state(view.pid).socket.assigns.theme_picker_open == true
    end

    test "the value reads the stored preference and follows set_theme without a remount" do
      member = member!()

      {:ok, _} =
        Accounts.put_theme_preference(member.id, %{"preset" => "burrow-sand", "mode" => "light"})

      {:ok, view, html} = live(authed(member), "/settings")

      assert query(html, "[data-role=settings-theme-value]") |> LazyHTML.text() ==
               "Burrow sand · Light"

      pid = view.pid
      render_hook(view, "set_theme", %{"preset" => "burrow-forest", "mode" => "dark"})

      assert view |> element("[data-role=settings-theme-value]") |> render() =~
               "Burrow forest · Dark"

      assert view.pid == pid
    end

    # Task 01a19555 stage 3: after "Use install default" the row names the
    # install default the person now follows.
    test "after clear_theme the value names the install default without a remount" do
      member = member!()

      {:ok, _} =
        Accounts.put_theme_preference(member.id, %{"preset" => "sage", "mode" => "light"})

      {:ok, view, html} = live(authed(member), "/settings")

      assert query(html, "[data-role=settings-theme-value]") |> LazyHTML.text() == "Sage · Light"

      render_hook(view, "clear_theme", %{})
      default = Accounts.ThemePreference.default()

      assert view |> element("[data-role=settings-theme-value]") |> render() =~
               SettingsLive.theme_value(default)
    end

    test "theme_value/1 names the preset and capitalises the mode" do
      assert SettingsLive.theme_value(%{"preset" => "burrow", "mode" => "system"}) ==
               "Burrow · System"
    end

    # Task 01a1557a-fe9b stage 3.
    test "theme_value/2 names a visible org theme" do
      theme = %Platform.Theming.OrgTheme{id: Ecto.UUID.generate(), name: "Ocean"}
      id = Platform.Theming.OrgTheme.preset_id(theme)

      assert SettingsLive.theme_value(%{"preset" => id, "mode" => "dark"}, [theme]) ==
               "Ocean · Dark"
    end

    test "the Theme row shows the stored org theme's name" do
      %{member: member, visible: theme} =
        Platform.OrgThemeFixtures.org_theme_world!(visible_name: "Ocean s3")

      {:ok, _} =
        Accounts.put_theme_preference(member, %{
          "preset" => Platform.Theming.OrgTheme.preset_id(theme),
          "mode" => "dark"
        })

      {:ok, view, _html} = live(authed(member), "/settings")

      assert view |> element("[data-role=settings-theme-value]") |> render() =~
               "Ocean s3 · Dark"
    end
  end

  # Task 01a1a933 stage 4: the meeting-invitation email opt-out.
  describe "email me meeting invitations" do
    setup do
      keys = [:meetings_enabled, :mail_enabled, :calendar_booking_mail_senders]
      prior = for key <- keys, into: %{}, do: {key, Application.fetch_env(:platform, key)}

      on_exit(fn ->
        for {key, value} <- prior do
          case value do
            {:ok, v} -> Application.put_env(:platform, key, v)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)

      :ok
    end

    test "on by default; a click stores false, flips, and survives a remount" do
      member = member!()
      {:ok, view, _html} = live(authed(member), "/settings")

      assert has_element?(
               view,
               "[data-role=settings-email-notifications][aria-checked=true]",
               "Email me meeting invitations"
             )

      view |> element("[data-role=settings-email-notifications]") |> render_click()

      assert Accounts.get_user(member.id).preferences["email_notifications"] == false
      refute Accounts.email_notifications?(member.id)
      assert has_element?(view, "[data-role=settings-email-notifications][aria-checked=false]")

      {:ok, fresh, _} = live(authed(member), "/settings")
      assert has_element?(fresh, "[data-role=settings-email-notifications][aria-checked=false]")

      fresh |> element("[data-role=settings-email-notifications]") |> render_click()
      assert Accounts.email_notifications?(member.id)
    end

    test "after turning it off, an invite of that user queues no email" do
      Application.put_env(:platform, :meetings_enabled, true)
      Application.put_env(:platform, :mail_enabled, true)
      Application.delete_env(:platform, :calendar_booking_mail_senders)

      org_id = acme_org_id()
      member = member!()
      host = member!()
      {:ok, view, _html} = live(authed(member), "/settings")
      view |> element("[data-role=settings-email-notifications]") |> render_click()

      account =
        Repo.insert!(%Platform.Mail.Account{
          org_id: org_id,
          name: "settings-meetings-#{System.unique_integer([:positive])}",
          smtp_host: "smtp.example.com",
          smtp_port: 2525,
          smtp_tls: "none",
          internal_only: false
        })

      Repo.insert!(%Platform.Mail.Sender{
        account_id: account.id,
        key: "meetings",
        address: "meetings@example.com"
      })

      project =
        Repo.insert!(%Platform.Tasks.Project{
          name: "Settings invite",
          slug: "settings-invite-#{System.unique_integer([:positive])}",
          org_id: org_id
        })

      {:ok, meeting} =
        Platform.Meetings.create_meeting(%{
          project_id: project.id,
          name: "Settings check",
          created_by_user_id: host.id
        })

      {:ok, invite} = Platform.Meetings.invite_user(meeting, member.id, inviter_user_id: host.id)

      assert Repo.all(
               from(d in Platform.Mail.Delivery,
                 where: d.responsibility == "meetings.invite_email"
               )
             ) == []

      invite = Repo.get!(Platform.Meetings.Invite, invite.id)
      assert invite.mail_delivery_id == nil
      assert invite.mail_error == nil
    end
  end

  # Task 01a1b6fd stage 2: Settings -> Chat, "Move new messages to the top".
  describe "chat: move new messages to the top" do
    test "one switch under a Chat label, between Appearance and Account, on by default" do
      {:ok, view, html} = live(authed(member!()), "/settings")

      labels =
        query(html, "#settings p")
        |> Enum.map(&(LazyHTML.text(&1) |> String.trim()))
        |> Enum.filter(&(&1 in ["Appearance", "Chat", "Account"]))

      assert labels == ["Appearance", "Chat", "Account"]

      assert [switch] = query(html, "[data-role=settings-float-new-messages]") |> Enum.to_list()
      assert LazyHTML.attribute(switch, "role") == ["switch"]
      assert LazyHTML.attribute(switch, "aria-checked") == ["true"]

      assert has_element?(
               view,
               "[data-role=settings-float-new-messages] span.block:not(.text-xs)",
               "Move new messages to the top"
             )

      assert html =~ "Off keeps your own order."
      assert html =~ ~r/settings-chat-label.*settings-float-new-messages.*>Account</s
    end

    test "a click stores false, reads back off, and survives a remount" do
      member = member!()
      {:ok, view, _html} = live(authed(member), "/settings")

      view |> element("[data-role=settings-float-new-messages]") |> render_click()

      assert Accounts.get_user(member.id).preferences["chat_float_new_messages"] == false
      refute Accounts.float_new_messages?(member.id)
      assert has_element?(view, "[data-role=settings-float-new-messages][aria-checked=false]")

      {:ok, fresh, _} = live(authed(member), "/settings")
      assert has_element?(fresh, "[data-role=settings-float-new-messages][aria-checked=false]")

      fresh |> element("[data-role=settings-float-new-messages]") |> render_click()
      assert Accounts.float_new_messages?(member.id)
      assert has_element?(fresh, "[data-role=settings-float-new-messages][aria-checked=true]")
    end

    test "a failed write keeps the stored state and says so" do
      member = member!()
      {:ok, view, _html} = live(authed(member), "/settings")

      # The write targets a user row that does not exist, so
      # `Accounts.put_float_new_messages/2` answers {:error, :not_found}.
      :sys.replace_state(view.pid, fn state ->
        socket = state.socket
        ghost = %{socket.assigns.current_user_record | id: Ecto.UUID.generate()}
        %{state | socket: Phoenix.Component.assign(socket, :current_user_record, ghost)}
      end)

      view |> element("[data-role=settings-float-new-messages]") |> render_click()

      assert has_element?(view, "[data-role=settings-float-new-messages][aria-checked=true]")

      assert has_element?(
               view,
               "[data-role=settings-float-new-messages-error]",
               "Couldn't save. Your setting hasn't changed."
             )

      assert Accounts.float_new_messages?(member.id)
    end
  end

  describe "chat: suggest what I'll say next (task 01a2b499)" do
    setup do
      prev = Application.get_env(:platform, :chat_composer_suggest)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:platform, :chat_composer_suggest, prev),
          else: Application.delete_env(:platform, :chat_composer_suggest)
      end)

      :ok
    end

    test "absent while no suggestion provider is configured" do
      Application.delete_env(:platform, :chat_composer_suggest)
      {:ok, view, _html} = live(authed(member!()), "/settings")

      # Positive control: the Chat section itself renders.
      assert has_element?(view, "[data-role=settings-float-new-messages]")
      refute has_element?(view, "[data-role=settings-composer-suggestions]")
    end

    test "anthropic with no key is the same as not configured: absent" do
      Application.put_env(:platform, :chat_composer_suggest, %{
        provider: :anthropic,
        api_key_env: "COMPOSER_SUGGEST_SETTINGS_UNSET"
      })

      {:ok, view, _html} = live(authed(member!()), "/settings")
      assert has_element?(view, "[data-role=settings-float-new-messages]")
      refute has_element?(view, "[data-role=settings-composer-suggestions]")
    end

    test "configured: on by default; a click stores false, reads back off, and survives a remount" do
      System.put_env("COMPOSER_SUGGEST_SETTINGS_KEY", "test-key-not-real")
      on_exit(fn -> System.delete_env("COMPOSER_SUGGEST_SETTINGS_KEY") end)

      Application.put_env(:platform, :chat_composer_suggest, %{
        provider: :anthropic,
        api_key_env: "COMPOSER_SUGGEST_SETTINGS_KEY"
      })

      member = member!()
      {:ok, view, _html} = live(authed(member), "/settings")

      assert has_element?(view, "[data-role=settings-composer-suggestions][aria-checked=true]")

      view |> element("[data-role=settings-composer-suggestions]") |> render_click()

      assert Accounts.get_user(member.id).preferences["chat_composer_suggestions"] == false
      refute Accounts.composer_suggestions?(member.id)
      assert has_element?(view, "[data-role=settings-composer-suggestions][aria-checked=false]")

      {:ok, fresh, _} = live(authed(member), "/settings")
      assert has_element?(fresh, "[data-role=settings-composer-suggestions][aria-checked=false]")

      fresh |> element("[data-role=settings-composer-suggestions]") |> render_click()
      assert Accounts.composer_suggestions?(member.id)
    end
  end

  describe "mask names" do
    test "aria-checked follows the stored state, and a click writes it and flips" do
      member = member!()
      {:ok, view, _html} = live(authed(member), "/settings")

      assert has_element?(view, "[data-role=settings-mask-names][aria-checked=false]")
      refute has_element?(view, "[data-role=settings-mask-until]")

      view |> element("[data-role=settings-mask-names]") |> render_click()

      assert Accounts.mask_names?(Accounts.get_user(member.id))
      assert has_element?(view, "[data-role=settings-mask-names][aria-checked=true]")
      assert has_element?(view, "[data-role=settings-mask-until]", "On until")

      {:ok, fresh, _} = live(authed(member), "/settings")
      assert has_element?(fresh, "[data-role=settings-mask-names][aria-checked=true]")

      fresh |> element("[data-role=settings-mask-names]") |> render_click()
      refute Accounts.mask_names?(Accounts.get_user(member.id))
      assert has_element?(fresh, "[data-role=settings-mask-names][aria-checked=false]")
    end

    test "the helper names when masking ends, in the viewer's zone" do
      user = member!()
      now = ~U[2026-10-21 14:41:00Z]
      {:ok, _} = Accounts.put_mask_names(user.id, true, now)
      user = Accounts.get_user(user.id)

      # 02:41Z next day is 9:41 pm in Chicago (CDT, UTC-5).
      assert SettingsLive.mask_until_label(user, "America/Chicago", now) == "On until 9:41 pm"
      assert SettingsLive.mask_until_label(user, nil, now) == "On until 2:41 am UTC"
      # Past the expiry, or off, there is no line.
      assert SettingsLive.mask_until_label(user, "America/Chicago", DateTime.add(now, 13, :hour)) ==
               nil

      {:ok, _} = Accounts.put_mask_names(user.id, false, now)
      assert SettingsLive.mask_until_label(Accounts.get_user(user.id), nil, now) == nil
    end

    test "turning it on in Settings masks fresh chat, tasks and files; B is unaffected" do
      {:ok, _} = Platform.Chat.create_space(%{name: "General", slug: "general", kind: "channel"})

      {:ok, empty_channel} =
        Platform.Chat.create_space(%{
          name: "Initech",
          slug: "initech-settings-mask-#{System.unique_integer([:positive])}",
          kind: "channel",
          org_id: Tenancy.get_org_by_slug!("initech").id
        })

      for {slug, name} <- [{"initech", "Initech Storefront"}, {"globex", "Globex Onboarding"}] do
        {:ok, _} =
          Tasks.create_project(%{
            name: name,
            slug: name |> String.downcase() |> String.replace(" ", "-"),
            org_id: Tenancy.get_org_by_slug!(slug).id
          })
      end

      a = everywhere!()
      b = everywhere!()
      names = ["Initech", "Globex", "Initech Storefront", "Globex Onboarding"]

      {:ok, settings, _} = live(authed(a), "/settings")
      settings |> element("[data-role=settings-mask-names]") |> render_click()

      for path <- ["/chat", "/chat/#{empty_channel.slug}", "/tasks", "/files?tab=browse"] do
        {:ok, _, masked} = follow(authed(a), path)
        {:ok, _, unmasked} = follow(authed(b), path)
        masked = strip_scope_stylesheet(masked)

        for name <- names,
            not String.starts_with?(path, "/chat") or name in ["Initech", "Globex"] do
          assert_name_anywhere(unmasked, name)

          try do
            refute_name_anywhere(masked, name, ~w(value))
          rescue
            error in ExUnit.AssertionError ->
              reraise %{error | message: "At #{path}:\n" <> Exception.message(error)},
                      __STACKTRACE__
          end
        end
      end
    end
  end

  defp follow(conn, path) do
    case live(conn, path) do
      {:error, {:live_redirect, %{to: to}}} -> live(conn, to)
      ok -> ok
    end
  end

  # The shell's `<style id="org-scope-colors">` keys CSS selectors on real org
  # slugs and renders nothing (see mask_names_shared_test.exs).
  defp strip_scope_stylesheet(html),
    do: Regex.replace(~r/<style id="org-scope-colors"[^>]*>.*?<\/style>/s, html, "")

  describe "admin" do
    test "each admin row and Usage are present exactly when their page mounts" do
      refute Platform.SignInAdmin.Config.enabled?()

      actors = %{
        member: member!(),
        guest: guest!(),
        prompts_grantee: prompts_grantee!(),
        root_admin: root!()
      }

      checked =
        [{"Usage", "/control/usage"}] ++
          for row <- SettingsLive.admin_rows(),
              not Map.get(row, :sign_in, false),
              do: {row.label, row.path}

      results =
        for {name, user} <- actors do
          {:ok, view, html} = settings(user)
          usage? = "settings-usage" in roles(html)

          labels = offered_admin_labels(view)

          for {label, path} <- checked do
            shown? = if label == "Usage", do: usage?, else: label in labels
            {name, label, shown?, mounts?(user, path)}
          end
        end
        |> List.flatten()

      disagreements = for {n, l, shown?, mounts?} <- results, shown? != mounts?, do: {n, l}

      # ONE known disagreement, pinned (01a15be9): ModuleGate admits a
      # project-scoped prompts.manage grantee to AdminPromptsLive, whose own
      # `PromptTemplates.list_templates/1` re-check then sends them to
      # /access-denied. The row follows ModuleGate by design. When the split is
      # closed this becomes [] and this assertion must be updated.
      assert disagreements == [{:prompts_grantee, "Prompts"}], inspect(results)

      assert Enum.any?(results, fn {_, _, _, m} -> m end)
      refute Enum.all?(results, fn {_, _, _, m} -> m end)
    end

    test "rows are alphabetical; Users is absent while the sign-in switch is off" do
      refute Platform.SignInAdmin.Config.enabled?()
      {:ok, view, _html} = live(authed(root!()), "/settings")
      labels = view |> open_admin() |> admin_labels()

      assert labels == Enum.sort(labels)
      assert "Access" in labels
      refute "Users" in labels

      # The value is the first three labels, lower-case.
      assert view |> element("[data-role=settings-admin]") |> render() =~
               labels |> Enum.take(3) |> Enum.map_join(", ", &String.downcase/1)
    end

    test "Users is listed for a root admin while the sign-in switch is on" do
      keys = [:sign_in_admin_enabled, :sign_in_admin_url, :sign_in_admin_api_key]
      saved = for k <- keys, do: {k, Application.fetch_env(:platform, k)}

      on_exit(fn ->
        for {k, v} <- saved do
          case v do
            {:ok, value} -> Application.put_env(:platform, k, value)
            :error -> Application.delete_env(:platform, k)
          end
        end
      end)

      Application.put_env(:platform, :sign_in_admin_enabled, true)
      Application.put_env(:platform, :sign_in_admin_url, "http://pocket-id.test")
      Application.put_env(:platform, :sign_in_admin_api_key, "settings-test-key")
      assert Platform.SignInAdmin.Config.enabled?()

      root = root!()
      {:ok, view, _html} = live(authed(root), "/settings")
      assert "Users" in (view |> open_admin() |> admin_labels())

      # A member is offered only the page a member may read.
      member = member!()
      {:ok, mview, _} = live(authed(member), "/settings")
      assert offered_admin_labels(mview) == ["Experiments"]
    end

    test "Themes is a desktop-only admin row for a root admin and absent for a member" do
      {:ok, view, _html} = live(authed(root!()), "/settings")
      html = open_admin(view)
      labels = admin_labels(html)

      assert "Themes" in labels
      assert labels == Enum.sort(labels)

      assert [row] =
               html
               |> query(
                 ~s(#settings-admin-sheet [data-role=settings-admin-row][href="/admin/themes"])
               )
               |> Enum.to_list()

      assert row |> LazyHTML.attribute("class") |> hd() =~ "max-lg:hidden"

      # Only the Themes row is desktop only.
      assert html
             |> query("#settings-admin-sheet [data-role=settings-admin-row].max-lg\\:hidden")
             |> Enum.count() == 1

      member = member!()
      refute Enum.any?(SettingsLive.visible_admin_rows(scope(member)), &(&1.label == "Themes"))
      {:ok, _mview, mhtml} = live(authed(member), "/settings")
      refute mhtml =~ ~s(href="/admin/themes")
    end

    test "the Admin row is absent when no admin page mounts" do
      # A member may read Experiments (task 01a2522a stage 2), so the actor
      # with no row at all is a member locked out of that module.
      member = without_experiments!()
      assert SettingsLive.visible_admin_rows(scope(member)) == []
      {:ok, _view, html} = live(authed(member), "/settings")
      refute "settings-admin" in roles(html)
      refute "settings-admin-page" in roles(html)
      refute mounts?(member, "/admin/orgs")
    end

    # Task 01a2522a stage 2: Experiments left the navigation lists for
    # Settings. The page is member-readable, so the row follows the page's
    # own gate, never an admin check. Stage 4: what the entry is called
    # follows the NUMBER of pages the person may open there. A member has
    # exactly one, so Settings names it and opens it directly.
    test "a member who may read experiments finds the row in Settings" do
      member = member!()
      refute Tenancy.root_admin?(Accounts.get_user(member.id))
      assert ModuleGate.mounts?(scope(member), PlatformWeb.ExperimentsLive)
      assert [%{label: "Experiments"}] = SettingsLive.visible_admin_rows(scope(member))

      {:ok, view, html} = live(authed(member), "/settings")
      assert "settings-admin-page" in roles(html)
      assert offered_admin_labels(view) == ["Experiments"]

      # The row leads somewhere: following it mounts the page.
      assert {:ok, _experiments, _} =
               view
               |> element(~s([data-role=settings-admin-page][data-path="/control/experiments"]))
               |> render_click()
               |> follow_redirect(authed(member), "/control/experiments")
    end

    test ~s(a member sees "Experiments" and no "Admin") do
      {:ok, view, html} = live(authed(member!()), "/settings")

      assert view |> element("[data-role=settings-admin-page]") |> render() |> text_of() ==
               "Experiments"

      assert html
             |> query(~s(a[data-role=settings-admin-page][href="/control/experiments"]))
             |> Enum.count() == 1

      # No "Admin" entry, and nothing on the page's rows reads "Admin".
      refute "settings-admin" in roles(html)
      refute has_element?(view, "#settings button", "Admin")
    end

    test ~s(an admin sees "Admin") do
      root = root!()
      assert length(SettingsLive.visible_admin_rows(scope(root))) >= 2

      {:ok, view, html} = live(authed(root), "/settings")
      assert "settings-admin" in roles(html)
      refute "settings-admin-page" in roles(html)
      assert view |> element("[data-role=settings-admin]") |> render() =~ "Admin"
      # The sheet, as before, with Experiments among its rows.
      assert "Experiments" in (view |> open_admin() |> admin_labels())
    end

    test "a member without that permission sees neither" do
      member = without_experiments!()
      assert SettingsLive.visible_admin_rows(scope(member)) == []

      {:ok, view, html} = live(authed(member), "/settings")
      refute "settings-admin" in roles(html)
      refute "settings-admin-page" in roles(html)
      refute html =~ ~s(href="/control/experiments")
      refute has_element?(view, "#settings button", "Admin")
    end

    test "the entry is decided by the number of visible rows, not by who the person is" do
      one = [%{label: "Experiments", path: "/control/experiments"}]
      two = one ++ [%{label: "Orgs", path: "/admin/orgs"}]

      render = fn rows ->
        assigns = %{rows: rows}

        Phoenix.LiveViewTest.rendered_to_string(~H"""
        <PlatformWeb.SettingsLive.AdminEntry.row
          rows={@rows}
          summary="s"
          class="c"
          value_class="v"
        />
        """)
      end

      assert render.([]) |> String.trim() == ""
      assert render.(one) =~ ~s(data-role="settings-admin-page")
      refute render.(one) =~ "Admin"
      assert render.(two) =~ ~s(data-role="settings-admin")
      refute render.(two) =~ ~s(data-role="settings-admin-page")
      assert render.(two) =~ "Admin"
    end

    test "a person without experiments.read sees no Experiments row" do
      for {who, user} <- [{"locked member", without_experiments!()}, {"guest", guest!()}] do
        s = scope(user)
        refute ModuleGate.mounts?(s, PlatformWeb.ExperimentsLive), who
        labels = Enum.map(SettingsLive.visible_admin_rows(s), & &1.label)
        refute "Experiments" in labels, who

        {:ok, _view, html} = settings(user)
        refute html =~ ~s(href="/control/experiments"), who
        refute "Experiments" in admin_labels(html), who
        # And the page itself refuses them, as it did before the move.
        refute mounts?(user, "/control/experiments"), who
      end

      # Positive control: the same checks find the row for a root admin.
      {:ok, view, _} = live(authed(root!()), "/settings")
      assert "Experiments" in (view |> open_admin() |> admin_labels())
    end

    test "the address /control/experiments still opens for a member" do
      member = member!()
      assert mounts?(member, "/control/experiments")

      {:ok, view, _html} = live(authed(member), "/control/experiments")
      assert render(view) =~ "Experiments"
      # No navigation row leads there; the address and the Settings row do.
      refute has_element?(view, ~s(#sidebar [data-destination="experiments"]))
    end

    test "a guest Scope passes the page gate and is shown no gated row" do
      guest_scope = scope(guest!())
      assert Scope.guest?(guest_scope)
      assert ModuleGate.mounts?(guest_scope, PlatformWeb.SettingsLive)
      assert SettingsLive.visible_admin_rows(guest_scope) == []
    end

    test "a guest navigating in-app from /chat mounts /settings with no gated row" do
      guest = guest!()
      {:ok, chat, _} = live(authed(guest), "/chat")
      {:ok, _view, html} = live_redirect(chat, to: "/settings")

      roles = roles(html)
      assert "settings-sign-out" in roles
      refute "settings-usage" in roles
      refute "settings-admin" in roles
    end
  end

  describe "sign out" do
    test "the row opens a confirm sheet and does not sign out; Cancel closes it" do
      member = member!()
      conn = authed(member)
      {:ok, view, _html} = live(conn, "/settings")

      refute has_element?(view, "#settings-sign-out-sheet[data-open=true]")
      view |> element("[data-role=settings-sign-out]") |> render_click()
      assert has_element?(view, "#settings-sign-out-sheet[data-open=true]")

      assert view |> element("#settings-sign-out-sheet-title") |> render() =~
               "Sign out of #{Platform.Branding.app_name()} on this device?"

      # Still signed in: the page mounts again for the same session.
      assert {:ok, _, _} = live(conn, "/settings")

      view |> element("[data-role=settings-sign-out-cancel]") |> render_click()
      refute has_element?(view, "#settings-sign-out-sheet[data-open=true]")
    end

    test "the row is a button, not a link to /auth/logout" do
      {:ok, _view, html} = live(authed(member!()), "/settings")
      [row] = query(html, "[data-role=settings-sign-out]") |> Enum.to_list()
      assert row |> LazyHTML.tag() == ["button"]
      assert LazyHTML.attribute(row, "href") == []
    end

    test "the confirm is a plain GET link to a real logout route, with no phx-click" do
      {:ok, _view, html} = live(authed(member!()), "/settings")
      [confirm] = query(html, "[data-role=settings-sign-out-confirm]") |> Enum.to_list()

      assert LazyHTML.tag(confirm) == ["a"]
      assert LazyHTML.attribute(confirm, "phx-click") == []
      [href] = LazyHTML.attribute(confirm, "href")

      assert %{plug: PlatformWeb.AuthController, plug_opts: :logout} =
               Phoenix.Router.route_info(PlatformWeb.Router, "GET", href, "localhost")

      assert href == "/auth/logout"
    end

    test "GET /auth/logout drops the session" do
      member = member!()

      Req.Test.stub(Platform.OIDC.Discovery, fn conn ->
        Req.Test.json(conn, %{"issuer" => "https://issuer.example.com"})
      end)

      conn = get(authed(member), "/auth/logout")
      assert conn.status in [302, 303]
      # `configure_session(drop: true)`: the cookie store deletes the session
      # when the response is sent. The in-memory map still holds the id until
      # then, so the drop instruction is what is asserted.
      assert conn.private[:plug_session_info] == :drop
    end

    test "the title never hard-codes Burrow: it follows the install's app name" do
      {:ok, _} = Platform.Branding.update_identity(root!(), %{app_name: "Kiwi Works"})
      {:ok, view, _} = live(authed(member!()), "/settings")
      view |> element("[data-role=settings-sign-out]") |> render_click()
      title = view |> element("#settings-sign-out-sheet-title") |> render()
      assert title =~ "Sign out of Kiwi Works on this device?"
      refute title =~ "Burrow"
    end
  end

  # ── Delete account (task 01a1934d stage 2) ─────────────────────────────────

  describe "delete account" do
    defp confirm_button(view),
      do:
        view |> render() |> query("[data-role=settings-delete-account-confirm]") |> Enum.to_list()

    defp confirm_disabled?(view) do
      [button] = confirm_button(view)
      LazyHTML.attribute(button, "disabled") != []
    end

    defp type_confirm(view, text),
      do: view |> form("#settings-delete-account-form", %{"confirm" => text}) |> render_change()

    test "the row opens the sheet, which says what is removed and that it can't be undone" do
      _admin = root!()
      {:ok, view, _html} = live(authed(member!()), "/settings")

      refute has_element?(view, "#settings-delete-account-sheet[data-open=true]")
      view |> element("[data-role=settings-delete-account]") |> render_click()
      assert has_element?(view, "#settings-delete-account-sheet[data-open=true]")

      removed = view |> element("[data-role=settings-delete-account-removed]") |> render()
      assert removed =~ "signed out everywhere"

      assert has_element?(
               view,
               "[data-role=settings-delete-account-irreversible]",
               "This can't be undone."
             )

      refute has_element?(view, "[data-role=settings-delete-account-sole-admin]")
    end

    test "the sheet says what is removed, what stays, and that copies can stay elsewhere" do
      _admin = root!()
      {:ok, view, _html} = live(authed(member!()), "/settings?sheet=delete_account")

      for sentence <- [
            "Your name, email address and photo are removed from your account.",
            ~s(Messages you sent stay, shown as from "Deleted user". This includes direct messages.),
            "Copies of your name, email or photo can stay in other places, such as reactions, meeting invites and emails."
          ] do
        assert has_element?(view, "[data-role=settings-delete-account-removed] li", sentence)
      end
    end

    test "confirm stays disabled until DELETE is typed" do
      _admin = root!()
      {:ok, view, _html} = live(authed(member!()), "/settings")
      view |> element("[data-role=settings-delete-account]") |> render_click()

      assert confirm_disabled?(view)

      for text <- ["", "delete", "DELET", "DELETE NOW", " DELETE"] do
        type_confirm(view, text)
        assert confirm_disabled?(view), inspect(text)
      end

      type_confirm(view, "DELETE")
      refute confirm_disabled?(view)
    end

    test "the form is a CSRF-carrying POST to /account/delete" do
      _admin = root!()
      {:ok, view, _html} = live(authed(member!()), "/settings")
      html = view |> element("[data-role=settings-delete-account]") |> render_click()

      [form] = html |> query("#settings-delete-account-form") |> Enum.to_list()
      assert LazyHTML.attribute(form, "action") == ["/account/delete"]
      assert LazyHTML.attribute(form, "method") == ["post"]

      assert html
             |> query("#settings-delete-account-form input[name=_csrf_token]")
             |> Enum.count() == 1

      assert %{plug: PlatformWeb.AccountDeletionController, plug_opts: :delete} =
               Phoenix.Router.route_info(
                 PlatformWeb.Router,
                 "POST",
                 "/account/delete",
                 "localhost"
               )
    end

    test "the sole admin sees the refusal inline and cannot confirm" do
      sole = root!()
      assert Accounts.sole_admin?(sole)
      {:ok, view, _html} = live(authed(sole), "/settings")
      view |> element("[data-role=settings-delete-account]") |> render_click()

      assert has_element?(
               view,
               "[data-role=settings-delete-account-sole-admin]",
               "You're the only admin"
             )

      assert confirm_disabled?(view)

      [input] =
        view |> render() |> query("[data-role=settings-delete-account-input]") |> Enum.to_list()

      assert LazyHTML.attribute(input, "disabled") != []
    end

    test "?sheet=delete_account&error=sole_admin (the controller's refusal) reopens it with the message" do
      sole = root!()
      {:ok, view, _html} = live(authed(sole), "/settings?sheet=delete_account&error=sole_admin")

      assert has_element?(view, "#settings-delete-account-sheet[data-open=true]")
      assert has_element?(view, "[data-role=settings-delete-account-sole-admin]")
    end
  end

  # ── Notifications (task 01a1557a-e538 stage 4) ─────────────────────────────

  defp channel_with!(user) do
    {:ok, space} =
      Platform.Chat.create_space(%{
        name: "Settings Push",
        slug: "settings-push-#{System.unique_integer([:positive])}",
        kind: "channel",
        org_id: acme_org_id()
      })

    {:ok, participant} =
      Platform.Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp notifications(user) do
    {:ok, view, _html} = live(authed(user), "/settings")
    view |> element("[data-role=settings-notifications]") |> render_click()
    view
  end

  defp switch(view) do
    [el] =
      view
      |> render()
      |> query("[data-role=settings-push-switch]")
      |> Enum.to_list()

    %{
      checked: LazyHTML.attribute(el, "aria-checked"),
      disabled: LazyHTML.attribute(el, "aria-disabled"),
      click: LazyHTML.attribute(el, "phx-click")
    }
  end

  defp push_line(view) do
    view
    |> render()
    |> query("[data-role=settings-push-line]")
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp error_count(view), do: view |> render() |> query("#settings .text-error") |> Enum.count()

  @subs %{"p256dh" => "p256dh-settings", "auth" => "auth-settings"}

  describe "notifications: push on this device" do
    test "unknown and unsupported render no push row; prompt renders it" do
      view = notifications(member!())
      refute has_element?(view, "[data-role=settings-push]")

      render_hook(view, "push_unsupported", %{})
      refute has_element?(view, "[data-role=settings-push]")

      render_hook(view, "push_permission_state", %{"state" => "prompt"})
      assert has_element?(view, "[data-role=settings-push]")
    end

    test "prompt: off, enabled, no line, tap asks for permission" do
      view = notifications(member!())
      render_hook(view, "push_permission_state", %{"state" => "prompt"})

      assert switch(view) == %{checked: ["false"], disabled: [], click: ["enable_notifications"]}
      assert push_line(view) == ""

      view |> element("[data-role=settings-push-switch]") |> render_click()
      assert_push_event(view, "request_push_permission", %{})
    end

    test "granted and registered: on, tap turns it off" do
      user = member!()
      channel_with!(user)
      view = notifications(user)
      render_hook(view, "push_permission_state", %{"state" => "granted"})

      render_hook(view, "push_subscribed", %{
        "endpoint" => "https://push.example.com/s/on",
        "keys" => @subs
      })

      assert switch(view) == %{checked: ["true"], disabled: [], click: ["disable_notifications"]}
      assert push_line(view) == ""

      assert view |> element("[data-role=settings-notifications-value]") |> render() =~
               "mentions and DMs · push on"

      view |> element("[data-role=settings-push-switch]") |> render_click()
      assert_push_event(view, "disable_push", %{})
    end

    test "granted and opted out: off, enabled, tap asks again" do
      view = notifications(member!())
      render_hook(view, "push_permission_state", %{"state" => "granted", "opted_out" => true})

      assert switch(view) == %{checked: ["false"], disabled: [], click: ["enable_notifications"]}

      assert view |> element("[data-role=settings-notifications-value]") |> render() =~
               "push off"

      view |> element("[data-role=settings-push-switch]") |> render_click()
      assert_push_event(view, "request_push_permission", %{})
    end

    test "denied: off, aria-disabled, the blocked line and a How to allow disclosure" do
      view = notifications(member!())
      render_hook(view, "push_permission_state", %{"state" => "denied"})

      assert switch(view) == %{checked: ["false"], disabled: ["true"], click: []}
      assert push_line(view) == "Blocked in your browser settings."

      html = render(view)
      [how] = html |> query("[data-role=settings-push-how]") |> Enum.to_list()
      assert LazyHTML.tag(how) == ["details"]

      assert LazyHTML.text(how) =~
               PlatformWeb.Components.NotificationState.denied_instruction(:other)

      # NOT a link: no anchor anywhere in the push row.
      assert html |> query("[data-role=settings-push] a") |> Enum.count() == 0
      assert error_count(view) == 0
    end

    test "denied without asking: off, disabled, NotificationState's auto-denied copy" do
      view = notifications(member!())
      render_hook(view, "push_permission_state", %{"state" => "denied", "auto_denied" => true})

      assert %{checked: ["false"], disabled: ["true"], click: []} = switch(view)
      {headline, detail} = PlatformWeb.Components.NotificationState.auto_denied_copy()
      assert push_line(view) == headline <> " " <> detail
    end

    test "granted + subscribe_failed: off, the failed line in error text and Try again" do
      view = notifications(member!())
      render_hook(view, "push_permission_state", %{"state" => "granted"})
      render_hook(view, "push_subscribe_failed", %{"name" => "AbortError", "message" => "x"})

      assert switch(view) == %{checked: ["false"], disabled: [], click: ["enable_notifications"]}
      assert push_line(view) == "Couldn't turn on notifications on this device."

      # A failed action the person just took is error text (task 01a160c4
      # retuned --color-error so it clears 4.5:1 in all ten variants;
      # error_token_contrast_guard_test.exs holds that).
      [line] =
        view |> render() |> query("[data-role=settings-push-line]") |> Enum.to_list()

      assert LazyHTML.attribute(line, "class") |> hd() =~ "text-error"
      assert error_count(view) == 1

      view |> element("[data-role=settings-push-retry]") |> render_click()
      assert_push_event(view, "request_push_permission", %{})

      assert view |> element("[data-role=settings-notifications-value]") |> render() =~
               "push failed"
    end

    test "granted + no_participant: off, the subtle start-a-conversation copy, no button" do
      user = member!()
      view = notifications(user)
      render_hook(view, "push_permission_state", %{"state" => "granted"})

      render_hook(view, "push_subscribed", %{
        "endpoint" => "https://push.example.com/s/none",
        "keys" => @subs
      })

      assert %{checked: ["false"], disabled: ["true"], click: []} = switch(view)
      {headline, detail} = PlatformWeb.Components.NotificationState.no_participant_copy()
      assert push_line(view) == headline <> " " <> detail
      refute has_element?(view, "[data-role=settings-push-retry]")
      assert error_count(view) == 0
    end

    test "android, prompt or denied: off, NotificationState's Android copy, tap re-asks" do
      for state <- ["prompt", "denied"] do
        view = notifications(member!())

        render_hook(view, "push_permission_state", %{
          "state" => state,
          "native_platform" => "android"
        })

        assert switch(view) == %{
                 checked: ["false"],
                 disabled: [],
                 click: ["enable_notifications"]
               }

        {headline, detail} = PlatformWeb.Components.NotificationState.android_off_copy()
        assert push_line(view) == headline <> " " <> detail
      end
    end

    # Inside the iOS app "denied" is iOS's own switch for Burrow, which no
    # browser setting reaches (task 01a23377 stage 3). The signal is the
    # native_platform the push hook reports from Capacitor.getPlatform().
    test "blocked push inside the iOS app shows iOS Settings copy, browsers keep browser copy" do
      view = notifications(member!())

      render_hook(view, "push_permission_state", %{
        "state" => "denied",
        "native_platform" => "ios"
      })

      row = view |> render() |> query("[data-role=settings-push]") |> LazyHTML.text()
      assert push_line(view) =~ "Turn on notifications for Burrow in iOS Settings"
      refute row =~ ~r/browser/i

      assert has_element?(
               view,
               "[data-role=settings-push] [data-role=notification-open-settings]",
               "Open iOS Settings"
             )

      refute has_element?(view, "[data-role=settings-push-how]")

      browser = notifications(member!())
      render_hook(browser, "push_permission_state", %{"state" => "denied"})
      assert push_line(browser) == "Blocked in your browser settings."
      assert has_element?(browser, "[data-role=settings-push-how]")
      refute has_element?(browser, "[data-role=notification-open-settings]")
    end

    test "native and granted: on, display-only, 'Turn off in your phone's settings.'" do
      view = notifications(member!())

      render_hook(view, "push_permission_state", %{
        "state" => "granted",
        "native_platform" => "android"
      })

      assert switch(view) == %{checked: ["true"], disabled: ["true"], click: []}
      assert push_line(view) == "Turn off in your phone's settings."
    end

    test "push_unsubscribed forgets only the caller's endpoint and turns the switch off" do
      a = member!()
      b = member!()
      endpoint = "https://push.example.com/s/shared-browser"

      for user <- [a, b] do
        p = channel_with!(user)

        {:ok, _} =
          Platform.Push.subscribe(p.id, %{
            endpoint: endpoint,
            keys: %{p256dh: "k", auth: "a"}
          })
      end

      count = fn user ->
        Repo.aggregate(
          from(s in Platform.Push.Subscription,
            join: p in Platform.Chat.Participant,
            on: p.id == s.participant_id,
            where: s.endpoint == ^endpoint and p.participant_id == ^user.id
          ),
          :count
        )
      end

      assert count.(a) == 1 and count.(b) == 1

      view = notifications(a)
      render_hook(view, "push_permission_state", %{"state" => "granted"})
      render_hook(view, "push_unsubscribed", %{"endpoint" => endpoint})

      assert count.(a) == 0
      assert count.(b) == 1
      assert %{checked: ["false"], click: ["enable_notifications"]} = switch(view)
    end
  end

  describe "notifications: level" do
    test "aria-checked follows the stored level, a click writes it, one helper renders" do
      user = member!()
      view = notifications(user)

      assert has_element?(
               view,
               "[data-role=settings-level][data-level=mentions][aria-checked=true]"
             )

      assert view |> render() |> query("[data-role=settings-level-helper]") |> Enum.count() == 1

      view
      |> element("[data-role=settings-level][data-level=direct]")
      |> render_click()

      assert Accounts.notification_level(user.id) == "direct"

      assert has_element?(
               view,
               "[data-role=settings-level][data-level=direct][aria-checked=true]"
             )

      assert has_element?(
               view,
               "[data-role=settings-level][data-level=mentions][aria-checked=false]"
             )

      [helper] = view |> render() |> query("[data-role=settings-level-helper]") |> Enum.to_list()

      assert LazyHTML.text(helper) =~
               "You'll still get a push when someone mentions you directly."

      # A reload keeps it.
      reloaded = notifications(user)

      assert has_element?(
               reloaded,
               "[data-role=settings-level][data-level=direct][aria-checked=true]"
             )
    end

    test "the three labels, in order, and no 'None' anywhere" do
      view = notifications(member!())
      html = render(view)

      labels =
        html
        |> query("[data-role=settings-level] > span.min-w-0 > span:first-child")
        |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert labels == ["All messages", "Mentions and direct messages", "Only direct mentions"]
      refute html |> query("#settings-notifications-sheet") |> LazyHTML.text() =~ "None"
    end

    test "the radios are buttons in a radiogroup" do
      html = render(notifications(member!()))
      assert html |> query("#settings [role=radiogroup]") |> Enum.count() == 1

      for r <- html |> query("#settings [role=radio]") |> Enum.to_list(),
          do: assert(LazyHTML.tag(r) == ["button"])
    end
  end

  describe "meeting ring (task 01a2805f stage 3)" do
    @ring_label "Ring my phone for meetings I'm invited to"
    @ring_on "Rings when a meeting you're invited to starts, or when you're added to one that's live."
    @ring_off "You'll get a notification with a Join link instead."
    @ring_dm "Calls from a direct message ring as usual, whatever this is set to."
    @ring_noperm "Notifications are off for Burrow, so you won't get meeting alerts on this device."

    defp squish(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

    defp ring_text(view, role) do
      view |> render() |> query("[data-role=#{role}]") |> LazyHTML.text() |> squish()
    end

    defp ring_switch(view) do
      [el] =
        view |> render() |> query("[data-role=settings-meeting-ring-switch]") |> Enum.to_list()

      el
    end

    defp ring_checked(view), do: LazyHTML.attribute(ring_switch(view), "aria-checked")

    test "meeting ring row: a person with no stored choice sees the switch ON with the ON helper and the DM line" do
      user = member!()
      refute Map.has_key?(Accounts.get_user(user.id).preferences, "meeting_ring")
      view = notifications(user)

      # Inside the Notifications sheet, after "Notify me about"; no new heading.
      html = render(view)
      assert html =~ ~r/settings-level-label.*settings-meeting-ring-switch/s

      assert [_] =
               html
               |> query("#settings-notifications-sheet [data-role=settings-meeting-ring]")
               |> Enum.to_list()

      assert ring_checked(view) == ["true"]
      assert LazyHTML.attribute(ring_switch(view), "role") == ["switch"]
      assert ring_text(view, "settings-meeting-ring-label") == @ring_label
      assert ring_text(view, "settings-meeting-ring-helper") == @ring_on
      assert ring_text(view, "settings-meeting-ring-dm") == @ring_dm
      assert has_element?(view, "[data-role=settings-meeting-ring][data-state=on]")
    end

    test "meeting ring row: toggling off stores false, shows the OFF helper, and the DM line is unchanged" do
      user = member!()
      view = notifications(user)
      view |> element("[data-role=settings-meeting-ring-switch]") |> render_click()

      assert Accounts.get_user(user.id).preferences["meeting_ring"] == false
      refute Accounts.meeting_ring?(user.id)
      assert ring_checked(view) == ["false"]
      assert ring_text(view, "settings-meeting-ring-helper") == @ring_off
      assert ring_text(view, "settings-meeting-ring-dm") == @ring_dm
      assert ring_text(view, "settings-meeting-ring-error") == ""

      # The stored value survives a remount, and toggling back restores it.
      fresh = notifications(user)
      assert ring_checked(fresh) == ["false"]
      assert ring_text(fresh, "settings-meeting-ring-helper") == @ring_off
      fresh |> element("[data-role=settings-meeting-ring-switch]") |> render_click()
      assert Accounts.meeting_ring?(user.id)
      assert ring_checked(fresh) == ["true"]
      assert ring_text(fresh, "settings-meeting-ring-helper") == @ring_on
      assert ring_text(fresh, "settings-meeting-ring-dm") == @ring_dm
    end

    test "meeting ring row: the accessible name is the label only, and aria-describedby names the helper and the DM line" do
      view = notifications(member!())

      for _state <- [:on, :off] do
        switch = ring_switch(view)
        # Everything else in the button is aria-hidden and empty: its text is its name.
        assert switch |> LazyHTML.text() |> squish() == @ring_label

        assert LazyHTML.attribute(switch, "aria-describedby") == [
                 "settings-meeting-ring-helper settings-meeting-ring-dm"
               ]

        html = render(view)
        helper = if ring_checked(view) == ["true"], do: @ring_on, else: @ring_off

        assert html |> query("#settings-meeting-ring-helper") |> LazyHTML.text() |> squish() ==
                 helper

        assert html |> query("#settings-meeting-ring-dm") |> LazyHTML.text() |> squish() ==
                 @ring_dm

        # Neither described line sits inside the button.
        assert html |> query("[role=switch] #settings-meeting-ring-helper") |> Enum.count() == 0
        assert html |> query("[role=switch] #settings-meeting-ring-dm") |> Enum.count() == 0

        view |> element("[data-role=settings-meeting-ring-switch]") |> render_click()
      end
    end

    test "meeting ring row: a failed save moves the switch back and writes the matching R-fail line into the status region" do
      for stored <- [true, false] do
        user = member!()
        {:ok, _} = Accounts.put_meeting_ring(user.id, stored)
        view = notifications(user)

        # The write targets a user row that does not exist, so
        # `Accounts.put_meeting_ring/2` answers {:error, :not_found}.
        :sys.replace_state(view.pid, fn state ->
          socket = state.socket
          ghost = %{socket.assigns.current_user_record | id: Ecto.UUID.generate()}
          %{state | socket: Phoenix.Component.assign(socket, :current_user_record, ghost)}
        end)

        view |> element("[data-role=settings-meeting-ring-switch]") |> render_click()

        assert ring_checked(view) == [to_string(stored)]
        assert Accounts.meeting_ring?(user.id) == stored

        line =
          if stored,
            do: "Couldn't save. Meetings will still ring your phone.",
            else: "Couldn't save. Meetings still won't ring your phone."

        assert has_element?(
                 view,
                 "#settings-meeting-ring-status[role=status][data-role=settings-meeting-ring-error]",
                 line
               )

        assert ring_text(view, "settings-meeting-ring-error") == line
        # Only the icon is error-coloured; the text is base-content.
        assert has_element?(view, "#settings-meeting-ring-status .text-error[aria-hidden=true]")
        refute has_element?(view, "#settings-meeting-ring-status.text-error")
      end
    end

    test "meeting ring row: the status region is present and empty on mount" do
      html = render(notifications(member!()))
      assert [status] = html |> query("#settings-meeting-ring-status") |> Enum.to_list()
      assert LazyHTML.attribute(status, "role") == ["status"]
      assert status |> LazyHTML.text() |> squish() == ""
      assert html |> query("#settings-meeting-ring-status *") |> Enum.count() == 0
    end

    test "meeting ring row: R-noperm shows only for ios_off with the setting off" do
      noperm = "[data-role=settings-meeting-ring-noperm]"

      ios = notifications(member!())

      render_hook(ios, "push_permission_state", %{"state" => "denied", "native_platform" => "ios"})

      # ios_off and ON: no line.
      refute has_element?(ios, noperm)

      ios |> element("[data-role=settings-meeting-ring-switch]") |> render_click()
      # ios_off and OFF: the line and its Open Settings control, outside the switch.
      assert ring_text(ios, "settings-meeting-ring-noperm") =~ @ring_noperm
      assert has_element?(ios, "#settings-meeting-ring-open-settings", "Open Settings")
      refute has_element?(ios, "[role=switch] #settings-meeting-ring-open-settings")
      refute has_element?(ios, "[data-role=settings-meeting-ring-switch] " <> noperm)

      ios |> element("[data-role=settings-meeting-ring-switch]") |> render_click()
      refute has_element?(ios, noperm)

      # Setting OFF but the device is not ios_off: no line.
      for hook <- [
            %{"state" => "denied"},
            %{"state" => "granted", "native_platform" => "ios"},
            %{"state" => "denied", "native_platform" => "android"}
          ] do
        user = member!()
        {:ok, _} = Accounts.put_meeting_ring(user.id, false)
        view = notifications(user)
        render_hook(view, "push_permission_state", hook)
        assert ring_checked(view) == ["false"]
        refute has_element?(view, noperm), inspect(hook)
      end
    end
  end

  describe "?sheet= (the command palette's Settings items)" do
    @sheets ~w(settings-notifications-sheet settings-admin-sheet settings-sign-out-sheet)

    defp open_sheets(html),
      do: Enum.filter(@sheets, &(query(html, "##{&1}[data-open=true]") |> Enum.count() == 1))

    test "?sheet=notifications renders the notifications sheet open" do
      {:ok, _view, html} = live(authed(member!()), "/settings?sheet=notifications")
      assert open_sheets(html) == ["settings-notifications-sheet"]
    end

    test "?sheet=admin renders the admin sheet open" do
      {:ok, _view, html} = live(authed(root!()), "/settings?sheet=admin")
      assert open_sheets(html) == ["settings-admin-sheet"]
    end

    test "?sheet=appearance opens the theme picker and no sheet" do
      {:ok, _view, html} = live(authed(member!()), "/settings?sheet=appearance")
      assert open_sheets(html) == []

      assert query(html, "#theme-picker-popover") |> LazyHTML.attribute("class") |> hd() =~
               "lg:block"
    end

    test "?sheet=bogus renders no sheet and no picker" do
      {:ok, _view, html} = live(authed(member!()), "/settings?sheet=bogus")
      assert open_sheets(html) == []

      refute query(html, "#theme-picker-popover") |> LazyHTML.attribute("class") |> hd() =~
               "lg:block"
    end
  end

  describe "sheet handles (touch swipe-down)" do
    # A bare `.sheet-handle` div is `touch-action: auto`, so a touch drag on it
    # is claimed by the browser (pointercancel) and swipe_dismiss never fires.
    # `handle_close` renders `.sheet-handle-button` (`touch-action: none`).
    test "every Settings sheet renders the handle as .sheet-handle-button" do
      {:ok, _view, html} = live(authed(root!()), "/settings")

      for id <- ~w(settings-notifications-sheet settings-admin-sheet settings-sign-out-sheet) do
        assert html |> query("##{id}[data-swipe-dismiss=true]") |> Enum.count() == 1, id
        assert html |> query("##{id} .sheet-handle-button") |> Enum.count() == 1, id
        assert html |> query("##{id} div.sheet-handle") |> Enum.count() == 0, id
      end
    end

    test "the sign-out title stays visible text, and the accessible title is kept" do
      {:ok, view, _} = live(authed(member!()), "/settings")
      html = view |> element("[data-role=settings-sign-out]") |> render_click()
      title = "Sign out of #{Platform.Branding.app_name()} on this device?"

      [visible] = html |> query("[data-role=settings-sign-out-title]") |> Enum.to_list()
      assert visible |> LazyHTML.text() |> String.trim() == title
      assert LazyHTML.attribute(visible, "aria-hidden") == ["true"]
      refute LazyHTML.attribute(visible, "class") |> hd() =~ "sr-only"

      [accessible] = html |> query("#settings-sign-out-sheet-title") |> Enum.to_list()
      assert accessible |> LazyHTML.text() |> String.trim() == title
    end
  end

  describe "guards" do
    test "no live link in #settings or its sheets carries a phx-click" do
      {:ok, view, _html} = live(authed(root!()), "/settings")
      html = open_admin(view)
      links = query(html, "#settings [data-phx-link]") |> Enum.to_list()

      # Positive control: the Admin sheet is open and holds live links.
      assert length(links) > 0
      assert query(html, "#settings-admin-sheet[data-open=true]") |> Enum.count() == 1

      for link <- links, do: assert(LazyHTML.attribute(link, "phx-click") == [], inspect(link))
    end

    test "every switch is a <button role=switch>" do
      {:ok, _view, html} = live(authed(member!()), "/settings")
      switches = query(html, "#settings [role=switch]") |> Enum.to_list()
      assert switches != []
      for s <- switches, do: assert(LazyHTML.tag(s) == ["button"])
    end

    test "the source this page authors has no hover:, no base-content alpha, nothing under 12px" do
      source = File.read!(@settings_path)
      assert source =~ ~s(id="settings")

      refute source =~ "hover:"
      refute source =~ "text-base-content/"

      for [_, px] <- Regex.scan(~r/text-\[(\d+)px\]/, source),
          do: assert(String.to_integer(px) >= 12, "text-[#{px}px]")
    end

    test "no hover: in #settings" do
      {:ok, view, _html} = live(authed(root!()), "/settings")
      html = open_admin(view)

      classes =
        html
        |> query("#settings [class]")
        |> LazyHTML.attribute("class")

      # Anti-vacuity: the scan sees the rows.
      assert Enum.any?(classes, &(&1 =~ "active:bg-base-100"))

      for c <- classes do
        refute c =~ "hover:", c
        refute c =~ "text-base-content/", c
      end
    end
  end

  test "the shell names the module Settings" do
    {:ok, view, _html} = live(authed(member!()), "/settings")
    assert :sys.get_state(view.pid).socket.assigns.active_module == "Settings"
    assert page_title(view) =~ "Settings"
  end

  # Task 01a2ab82: both app stores ask for this link inside the app, so it
  # hangs on nothing: not on a role, and not on feedback being enabled.
  describe "Privacy policy" do
    setup do
      for key <- [:feedback_policy, :privacy_policy_url] do
        saved = Application.fetch_env(:platform, key)

        on_exit(fn ->
          case saved do
            {:ok, value} -> Application.put_env(:platform, key, value)
            :error -> Application.delete_env(:platform, key)
          end
        end)
      end

      Application.delete_env(:platform, :privacy_policy_url)
    end

    defp privacy_links(user) do
      {:ok, view, _html} = live(authed(user), "/settings")
      view |> render() |> query("a[data-role=settings-privacy-policy]") |> Enum.to_list()
    end

    test "the row is there for a member and an admin, with feedback on and off" do
      for policy <- ["disabled", "quarantined"], user <- [member!(), root!()] do
        Application.put_env(:platform, :feedback_policy, policy)

        assert [link] = privacy_links(user), policy
        assert LazyHTML.text(link) =~ "Privacy policy"
        assert LazyHTML.attribute(link, "href") == ["https://getburrow.ing/privacy/"]
        # A new window: the phone apps hand it to the browser, and on the web
        # Settings stays open behind it.
        assert LazyHTML.attribute(link, "target") == ["_blank"]
        assert LazyHTML.attribute(link, "rel") == ["noopener"]
        assert LazyHTML.attribute(link, "phx-click") == []
      end
    end

    test "the row is there for a guest, who reaches Settings from chat" do
      {:ok, chat, _} = live(authed(guest!()), "/chat")
      {:ok, _view, html} = live_redirect(chat, to: "/settings")
      assert "settings-privacy-policy" in roles(html)
    end

    # A member whose every lockable area is locked, a superset of any set of
    # locks an install puts on an account.
    test "the row is there for an ordinary member with every lockable area locked" do
      user = member!()

      for module <- Grant.lockable_modules() do
        {:ok, _} =
          Grants.deny(%{
            principal: {:user, user.id},
            permission: module,
            resource: {:module, acme_org_id()}
          })
      end

      # The locks are in force.
      for view <- [PlatformWeb.TasksLive, PlatformWeb.FilesLive, PlatformWeb.CalendarLive] do
        assert ModuleGate.mounts?(scope(member!()), view), inspect(view)
        refute ModuleGate.mounts?(scope(user), view), inspect(view)
      end

      for policy <- ["disabled", "quarantined"] do
        Application.put_env(:platform, :feedback_policy, policy)
        assert [link] = privacy_links(user), policy
        assert LazyHTML.attribute(link, "href") == ["https://getburrow.ing/privacy/"]
      end
    end

    test "a configured http or https address is used" do
      for url <- ["https://example.com/privacy", "http://intranet.example.com/policy?lang=en"] do
        Application.put_env(:platform, :privacy_policy_url, " #{url} ")
        assert [link] = privacy_links(member!())
        assert LazyHTML.attribute(link, "href") == [url]
      end
    end

    test "an address that is not http or https is ignored" do
      for bad <- [
            "",
            "javascript:alert(1)",
            "data:text/html,x",
            "ftp://example.com/p",
            "/privacy",
            "example.com/privacy",
            "https://",
            "https://exa mple.com/"
          ] do
        Application.put_env(:platform, :privacy_policy_url, bad)
        assert Platform.PrivacyPolicy.url() == "https://getburrow.ing/privacy/", inspect(bad)
      end

      Application.put_env(:platform, :privacy_policy_url, "javascript:alert(1)")
      assert [link] = privacy_links(member!())
      assert LazyHTML.attribute(link, "href") == ["https://getburrow.ing/privacy/"]
    end
  end

  describe "Send feedback (task 01a1a6a5 stage 5)" do
    @broker Platform.Feedback.GithubPublisher.Broker

    setup do
      saved =
        Enum.map([:feedback_policy, :feedback_rate_limits], fn key ->
          {key, Application.fetch_env(:platform, key)}
        end)

      on_exit(fn ->
        Enum.each(saved, fn
          {key, {:ok, value}} -> Application.put_env(:platform, key, value)
          {key, :error} -> Application.delete_env(:platform, key)
        end)
      end)

      Application.put_env(:platform, :feedback_rate_limits, per_actor: 5, per_installation: 30)
      test_pid = self()
      counter = :counters.new(1, [])

      Req.Test.stub(@broker, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:broker, conn.method, raw})
        :counters.add(counter, 1, 1)

        Req.Test.json(Plug.Conn.put_status(conn, 201), %{
          "repository" => "GetBurrowing/core",
          "issue_number" => 900 + :counters.get(counter, 1)
        })
      end)

      :ok
    end

    defp enable_feedback!, do: Application.put_env(:platform, :feedback_policy, "quarantined")

    defp broker_posts(acc \\ []) do
      receive do
        {:broker, "POST", raw} -> broker_posts([raw | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp feedback_rows, do: Repo.all(Platform.Feedback.SubmissionRecord)

    defp open_feedback(view),
      do: view |> element("[data-role=settings-feedback]") |> render_click()

    defp submit_feedback(view, params) do
      view
      |> form("#settings-feedback-form", feedback: params)
      |> render_submit()
    end

    defp problem(text, area \\ "meetings"),
      do: %{"kind" => "problem", "text" => text, "area" => area}

    test "disabled: no row, ?sheet=feedback opens nothing, a forged submit does nothing" do
      Application.put_env(:platform, :feedback_policy, "disabled")
      user = member!()

      {:ok, view, html} = live(authed(user), "/settings")
      refute html =~ "Send feedback"
      refute has_element?(view, "[data-role=settings-feedback]")
      refute has_element?(view, "[data-role=settings-help-label]")
      refute has_element?(view, "#settings-feedback-sheet")

      {:ok, view2, _} = live(authed(user), "/settings?sheet=feedback")
      refute has_element?(view2, "#settings-feedback-sheet")

      render_click(view, "open_feedback_sheet", %{})
      refute has_element?(view, "#settings-feedback-sheet")

      html = render_submit(view, "submit_feedback", %{"feedback" => problem("Forged report")})
      refute html =~ "Thanks"
      assert broker_posts() == []
      assert feedback_rows() == []
    end

    test "enabled: the Help row opens the sheet, and ?sheet=feedback opens it too" do
      enable_feedback!()
      user = member!()

      {:ok, view, _html} = live(authed(user), "/settings")

      assert has_element?(
               view,
               "[data-role=settings-feedback]",
               "Tell the Burrow team what's not working or what would help."
             )

      assert has_element?(view, "[data-role=settings-help-label]", "Help")
      refute has_element?(view, "#settings-feedback-sheet[data-open=true]")

      open_feedback(view)
      assert has_element?(view, "#settings-feedback-sheet[data-open=true]")
      assert has_element?(view, "[data-role=feedback-kind] input[value=problem][checked]")
      assert has_element?(view, "[data-role=feedback-kind] input[value=idea]")
      assert has_element?(view, "textarea[data-role=feedback-text][maxlength='2000'][required]")
      assert has_element?(view, "select[data-role=feedback-area] option[value=meetings]")
      assert has_element?(view, "button[data-role=feedback-submit][disabled]")

      {:ok, view2, _} = live(authed(user), "/settings?sheet=feedback")
      assert has_element?(view2, "#settings-feedback-sheet[data-open=true]")
    end

    # Task 01a2a93b: feedback becomes a public issue, so the form says so
    # before the person sends it.
    test "the form says above its send button that the text is posted publicly" do
      enable_feedback!()
      {:ok, view, _} = live(authed(member!()), "/settings?sheet=feedback")

      assert has_element?(
               view,
               "#settings-feedback-form p#feedback-public-notice",
               "This is posted publicly on GitHub. Please leave out private details."
             )

      # Directly above the button, and read out with it.
      assert has_element?(
               view,
               "#feedback-public-notice + button[data-role=feedback-submit][aria-describedby=feedback-public-notice]",
               "Send"
             )
    end

    test "a blank submit is refused with no call" do
      enable_feedback!()
      {:ok, view, _} = live(authed(member!()), "/settings")
      open_feedback(view)

      html = submit_feedback(view, problem("   "))
      refute html =~ "Thanks"
      refute has_element?(view, "[data-role=feedback-confirmation]")
      assert broker_posts() == []
    end

    test "a valid submit makes one call and shows the confirmation link; a repeat is a duplicate" do
      enable_feedback!()
      user = member!()
      {:ok, view, _} = live(authed(user), "/settings")
      open_feedback(view)

      view
      |> form("#settings-feedback-form",
        feedback: problem("There is no way to cancel a meeting.")
      )
      |> render_change()

      refute has_element?(view, "button[data-role=feedback-submit][disabled]")

      submit_feedback(view, problem("There is no way to cancel a meeting."))

      assert has_element?(view, "[data-role=feedback-confirmation]", "Thanks, it's been sent.")

      assert has_element?(
               view,
               ~s([data-role=feedback-issue-link][href="https://github.com/GetBurrowing/core/issues/901"][target=_blank][rel=noopener]),
               "View it on GitHub"
             )

      assert [raw] = broker_posts()
      refute raw =~ user.email
      refute raw =~ user.name
      refute raw =~ user.id

      assert [%{actor_user_id: actor, actor_agent_id: nil}] = feedback_rows()
      assert actor == user.id

      # Reopen: a fresh form; the identical text is a duplicate, with no call.
      open_feedback(view)
      refute has_element?(view, "[data-role=feedback-confirmation]")
      submit_feedback(view, problem("There is no way to cancel a meeting."))

      assert has_element?(
               view,
               "[data-role=feedback-confirmation]",
               "Thanks. Someone already reported this, so we've linked you to it."
             )

      assert has_element?(
               view,
               ~s([data-role=feedback-issue-link][href="https://github.com/GetBurrowing/core/issues/901"])
             )

      assert broker_posts() == []
      assert length(feedback_rows()) == 1
    end

    test "rate limited shows the rate copy and keeps the typed text" do
      enable_feedback!()
      Application.put_env(:platform, :feedback_rate_limits, per_actor: 1, per_installation: 30)
      {:ok, view, _} = live(authed(member!()), "/settings")

      open_feedback(view)
      submit_feedback(view, problem("First report."))
      assert [_] = broker_posts()

      open_feedback(view)
      submit_feedback(view, problem("Second report, keep me."))

      assert has_element?(
               view,
               "[data-role=feedback-error]",
               "You've sent a lot of feedback recently. Try again in about 60 minutes."
             )

      assert has_element?(view, "textarea[data-role=feedback-text]", "Second report, keep me.")
      refute has_element?(view, "[data-role=feedback-confirmation]")
      assert broker_posts() == []
    end

    test "any other error shows the fixed sentence, never the code or server text" do
      enable_feedback!()

      Req.Test.stub(@broker, fn conn ->
        Plug.Conn.send_resp(conn, 503, "BROKER-SENTINEL publisher_unavailable")
      end)

      {:ok, view, _} = live(authed(member!()), "/settings")
      open_feedback(view)
      html = submit_feedback(view, problem("The broker is down."))

      assert has_element?(
               view,
               "[data-role=feedback-error]",
               "Couldn't send your feedback right now. Try again later."
             )

      refute html =~ "publisher_unavailable"
      refute html =~ "BROKER-SENTINEL"
      assert has_element?(view, "textarea[data-role=feedback-text]", "The broker is down.")
    end

    test "the handler re-checks the policy: disabled after mount, a submit does nothing" do
      enable_feedback!()
      {:ok, view, _} = live(authed(member!()), "/settings")
      open_feedback(view)

      Application.put_env(:platform, :feedback_policy, "disabled")
      submit_feedback(view, problem("Sent after the policy was switched off."))

      refute has_element?(view, "[data-role=feedback-confirmation]")
      refute has_element?(view, "[data-role=feedback-error]")
      assert broker_posts() == []
      assert feedback_rows() == []
    end

    test "the LiveView's only feedback call is PersonForm.submit/2" do
      source = File.read!(@settings_path)
      assert source =~ "PersonForm.submit("
      refute source =~ "GithubPublisher"
      refute source =~ "Submission.submit("
    end
  end

  test "bundled users can find passkey enrollment in Settings, external-provider users keep their provider flow" do
    keys = [:sign_in_admin_enabled, :sign_in_admin_url, :sign_in_admin_api_key]
    saved = for key <- keys, do: {key, Application.fetch_env(:platform, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    Application.put_env(:platform, :sign_in_admin_enabled, true)
    Application.put_env(:platform, :sign_in_admin_url, "http://pocket-id.test")
    Application.put_env(:platform, :sign_in_admin_api_key, "test-key-not-secret")
    user = member!()
    {:ok, view, _} = live(authed(user), "/settings")

    assert has_element?(
             view,
             "a[data-role=settings-passkeys][href='https://issuer.example.com/settings/account'][rel=noopener]"
           )

    Application.put_env(:platform, :sign_in_admin_enabled, false)
    {:ok, other, _} = live(authed(user), "/settings")
    refute has_element?(other, "[data-role=settings-passkeys]")
  end

  # Task 01a1e58b stage 3: an email-code sign-in lands on
  # /settings?passkey=add, which prompts for a passkey on this device.
  describe "the add-a-passkey prompt" do
    setup do
      keys = [:sign_in_admin_enabled, :sign_in_admin_url, :sign_in_admin_api_key]
      saved = for key <- keys, do: {key, Application.fetch_env(:platform, key)}

      on_exit(fn ->
        for {key, value} <- saved do
          case value do
            {:ok, v} -> Application.put_env(:platform, key, v)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)

      Application.put_env(:platform, :sign_in_admin_enabled, true)
      Application.put_env(:platform, :sign_in_admin_url, "http://pocket-id.test")
      Application.put_env(:platform, :sign_in_admin_api_key, "test-key-not-secret")
      %{user: member!()}
    end

    test "renders with passkey=add and a configured issuer", %{user: user} do
      {:ok, view, html} = live(authed(user), "/settings?passkey=add")

      assert has_element?(view, "#passkey-add-prompt[data-role=passkey-add-prompt]")

      assert has_element?(
               view,
               "#passkey-add-prompt a.btn.btn-primary[href='https://issuer.example.com/settings/account'][target=_blank][rel=noopener]"
             )

      prompt = html |> query("#passkey-add-prompt") |> LazyHTML.text()
      assert prompt =~ "Add a passkey for this device"
      assert prompt =~ "You signed in with an email code. Add a passkey so next time is one tap."
    end

    test "plain /settings has no callout", %{user: user} do
      {:ok, view, _html} = live(authed(user), "/settings")
      refute has_element?(view, "#passkey-add-prompt")
      assert has_element?(view, "[data-role=settings-passkeys]")
    end

    test "no callout without a configured issuer, even with passkey=add", %{user: user} do
      Application.put_env(:platform, :sign_in_admin_enabled, false)
      {:ok, view, _html} = live(authed(user), "/settings?passkey=add")
      refute has_element?(view, "#passkey-add-prompt")
    end

    test "the callout uses semantic tokens only" do
      source = File.read!(@settings_path)
      [_, callout] = Regex.run(~r/id="passkey-add-prompt"(.*?)<\/div>/s, source)

      refute callout =~
               ~r/\b(?:bg|text|border)-(?:white|black|gray|slate|zinc|neutral|red|blue|green|amber|yellow|indigo)-?/
    end
  end

  describe "blocked people (task 01a1934d stage 3)" do
    test "the row lists blocks and mutes; Unblock and Unmute restore them, mine only" do
      viewer = member!()
      blocked = member!()
      bystander = member!()
      n = System.unique_integer([:positive])

      agent =
        Repo.insert!(%Platform.Agents.Agent{
          slug: "settings-mute-#{n}",
          name: "Muted #{n}",
          status: "active"
        })

      {:ok, _} = Platform.Chat.Moderation.block(viewer.id, blocked.id)
      {:ok, _} = Platform.Chat.Moderation.mute_agent(viewer.id, agent.id)
      # Someone else's block is never listed or touchable here.
      {:ok, _} = Platform.Chat.Moderation.block(bystander.id, blocked.id)

      {:ok, view, _html} = live(authed(viewer), "/settings")
      view |> element("[data-role=settings-blocked-people]") |> render_click()
      assert has_element?(view, "#settings-blocked-people-sheet[data-open=true]")

      assert has_element?(
               view,
               "[data-role=settings-blocked-person][data-kind=user]",
               blocked.name
             )

      assert has_element?(
               view,
               "[data-role=settings-blocked-person][data-kind=agent]",
               agent.name
             )

      view
      |> element(~s([data-role=settings-unblock][phx-value-id="#{blocked.id}"]))
      |> render_click()

      assert Platform.Chat.Moderation.blocked_user_ids(viewer.id) == []
      assert Platform.Chat.Moderation.blocked_user_ids(bystander.id) == [blocked.id]
      refute has_element?(view, "[data-role=settings-blocked-person][data-kind=user]")

      view
      |> element(~s([data-role=settings-unblock][phx-value-id="#{agent.id}"]))
      |> render_click()

      assert Platform.Chat.Moderation.muted_agent_ids(viewer.id) == []

      assert has_element?(
               view,
               "[data-role=settings-blocked-people-empty]",
               "You haven't blocked anyone."
             )
    end

    test "?sheet=blocked_people opens it" do
      {:ok, view, _html} = live(authed(member!()), "/settings?sheet=blocked_people")
      assert has_element?(view, "#settings-blocked-people-sheet[data-open=true]")
      assert has_element?(view, "[data-role=settings-blocked-people-empty]")
    end
  end
end
