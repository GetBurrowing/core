defmodule PlatformWeb.AdminModelsLiveTest do
  @moduledoc """
  `/admin/models` (task 01a2b8da stage 3): install admins only (the mount
  re-checks `authorize_install/1` behind the `:admin` live_session and
  ModuleGate), a passed Test before any non-Off Save, a confirm step naming
  the destination before anything is written, Off, the hosted view, and no
  key value in any render.

  async: false: the hosted Gateway stub, app env and the adapters' Req
  clients are global.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Platform.InstallModelsFixtures
  import Platform.VaultFixtures

  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Destination
  alias Platform.AI.InstallModels.Features
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @path "/admin/models"
  @stub __MODULE__.OllamaStub
  @form "#model-edit-form"
  @url "http://127.0.0.1:9911/v1"

  setup do
    on_exit(fn -> GatewayStub.reset() end)

    saved =
      Map.new(
        [:chat_composer_suggest, :chat_context_summary],
        &{&1, Application.fetch_env(:platform, &1)}
      )

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:platform, k, v)
        {k, :error} -> Application.delete_env(:platform, k)
      end)
    end)

    Application.delete_env(:platform, :chat_composer_suggest)
    canary = canary()
    secret = shared_secret!(canary, unique_slug("stub-endpoint"))
    %{admin: admin!(), canary: canary, secret: secret}
  end

  defp authed(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  defp open(conn, user) do
    {:ok, view, _html} = conn |> authed(user) |> live(@path)
    view
  end

  defp child_org_admin! do
    n = unique()
    child = Platform.TenancyFixtures.tenant_org_id("models-child-#{n}")

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "models-mod-#{n}@example.com",
        name: "Module Admin #{n}",
        oidc_sub: "models-mod-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: child, role: "admin"})
    |> Repo.insert!()

    user
  end

  defp ok_stub(test_pid) do
    stub_ollama(@stub, fn conn ->
      send(test_pid, {:stub_called, conn.host})

      Req.Test.json(conn, %{
        "model" => "stub-model",
        "choices" => [%{"message" => %{"content" => "ok"}, "finish_reason" => "stop"}]
      })
    end)
  end

  defp edit(view, key),
    do:
      view
      |> element(~s([data-role="model-row-#{key}"] [data-role="model-row-edit"]))
      |> render_click()

  # The provider first (it decides which fields exist), then the rest.
  defp change(view, params) do
    view |> form(@form, model: Map.take(params, ["provider"])) |> render_change()
    view |> form(@form, model: params) |> render_change()
  end

  defp press_test(view) do
    view |> element(~s([data-role="model-test"])) |> render_click()
    render_async(view)
  end

  defp save_disabled?(view), do: has_element?(view, ~s([data-role="model-save"][disabled]))

  defp compat(secret, url \\ @url) do
    %{
      "provider" => "openai_compatible",
      "model" => "stub-model",
      "base_url" => url,
      "credential_id" => secret.id
    }
  end

  defp refute_canary(view, canary) do
    html = render(view)
    refute html =~ canary
    refute html =~ String.slice(canary, 0, 8) <> String.slice(canary, 10, 4)
    refute html =~ String.slice(canary, 10, 16)
  end

  # ── Access ───────────────────────────────────────────────────────────

  describe "access" do
    test "an install admin sees six feature rows, the heading and the read-only notice", %{
      conn: conn,
      admin: admin
    } do
      view = open(conn, admin)

      for key <- Features.keys() do
        assert has_element?(view, ~s([data-role="model-row-#{key}"]))
      end

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("[data-role^=model-row-]:is(li)")
             |> Enum.count() == 6

      assert has_element?(view, ~s([data-role="models-heading"]), "Models")

      assert has_element?(
               view,
               ~s([data-role="models-subtitle"]),
               "Choose the provider and model used by each feature."
             )

      assert has_element?(view, ~s([data-role="breadcrumb"]), "Settings")

      assert has_element?(
               view,
               ~s([data-role="read-only-notice-stack_dependency_inference"]),
               "has no provider choice"
             )
    end

    test "a plain member is redirected", %{conn: conn} do
      assert {:error, {_kind, %{to: to}}} = conn |> authed(non_admin!()) |> live(@path)
      refute to == @path
    end

    test "a child-org admin (holds the org's admin rights, not install admin) is redirected", %{
      conn: conn
    } do
      user = child_org_admin!()
      assert {:error, :unauthorized} = Platform.Access.authorize_install(user)
      assert {:error, {_kind, %{to: to}}} = conn |> authed(user) |> live(@path)
      refute to == @path
    end

    # The :admin live_session and ModuleGate `{:admin, nil}` gate on
    # `install.admin` held ANYWHERE; the page needs it EVERYWHERE
    # (`authorize_install/1`). Today no role or grant can carry
    # `install.admin` short of root admin, so no real user passes the gate
    # and fails the re-check; this drives `mount/3` directly with such an
    # actor to pin the re-check itself (mutation (b)).
    test "mount/3 re-checks install admin itself and redirects with a flash" do
      user = child_org_admin!()

      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}, current_user_record: user}
      }

      assert {:ok, socket} = PlatformWeb.AdminModelsLive.mount(%{}, %{}, socket)
      assert {:redirect, %{to: "/admin"}} = socket.redirected
      assert socket.assigns.flash["error"] =~ "install admin"
      refute Map.has_key?(socket.assigns, :entries)
    end

    test "a forged confirm_save from a socket whose user is no longer an install admin writes nothing",
         %{conn: conn, admin: admin} do
      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, %{"provider" => "off"})
      view |> form(@form) |> render_submit()
      assert has_element?(view, ~s([data-role="confirm-send"]))

      # Demoted after mount: the context reads the actor fresh.
      from(m in OrgMembership, where: m.user_id == ^admin.id)
      |> Repo.update_all(set: [role: "member"])

      before = model_audit_events()

      render_click(view, "confirm_save", %{"destination" => "off"})

      assert row_count() == 0
      assert model_audit_events() == before
      assert has_element?(view, ~s([data-role="model-save-error"]), "Only an install admin")
    end

    test "Settings lists Models for an install admin only; the admin hub links here", %{
      conn: conn,
      admin: admin
    } do
      {:ok, _view, html} = conn |> authed(admin) |> live("/settings")
      assert html =~ "/admin/models"

      {:ok, hub, _html} = conn |> authed(admin) |> live("/admin")
      assert has_element?(hub, ~s(a[data-role="admin-models-link"][href="/admin/models"]))

      user = child_org_admin!()

      scope = Platform.Access.Scope.for_user(Platform.Accounts.get_user(user.id))
      refute Enum.any?(PlatformWeb.SettingsLive.visible_admin_rows(scope), &(&1.path == @path))

      admin_scope = Platform.Access.Scope.for_user(Platform.Accounts.get_user(admin.id))

      assert Enum.any?(
               PlatformWeb.SettingsLive.visible_admin_rows(admin_scope),
               &(&1.path == @path)
             )
    end
  end

  # ── Rows ─────────────────────────────────────────────────────────────

  describe "rows" do
    test "an env default reads '<Provider> · <model>', its source, and Active", %{
      conn: conn,
      admin: admin
    } do
      put_os_env("MODELS_LIVE_COMPOSER_KEY", "env-dummy-not-real")

      Application.put_env(:platform, :chat_composer_suggest, %{
        provider: :anthropic,
        api_key_env: "MODELS_LIVE_COMPOSER_KEY"
      })

      view = open(conn, admin)
      row = ~s([data-role="model-row-composer_suggest"])

      assert has_element?(
               view,
               row <> ~s( [data-role="model-row-choice"]),
               "Anthropic · claude-haiku-5-5"
             )

      assert has_element?(
               view,
               row <> ~s( [data-role="model-row-source"]),
               "From server environment"
             )

      assert has_element?(view, row <> ~s( [data-role="model-row-status"]), "Active")
    end

    test "with nothing configured: 'No provider selected' and Off", %{conn: conn, admin: admin} do
      view = open(conn, admin)
      row = ~s([data-role="model-row-composer_suggest"])

      assert has_element?(
               view,
               row <> ~s( [data-role="model-row-choice"]),
               "No provider selected"
             )

      assert has_element?(view, row <> ~s( [data-role="model-row-status"]), "Off")
    end

    test "an env default on the server's shared Vault key says so", %{conn: conn, admin: admin} do
      Application.put_env(:platform, :chat_context_summary, %{
        provider: :anthropic,
        api_key_env: nil
      })

      {:ok, _} = Platform.Vault.put("anthropic", "api_key", "platform-dummy-#{unique()}")

      view = open(conn, admin)

      assert has_element?(
               view,
               ~s([data-role="model-row-chat_context_summary"] [data-role="model-row-source"]),
               "Uses the server's shared Anthropic key"
             )
    end

    test "a deleted key reads Needs key", %{conn: conn, admin: admin, secret: secret} do
      ok_stub(self())
      attrs = verified!(admin, "composer_suggest", compat(secret))

      {:ok, _} =
        InstallModels.put(
          admin,
          "composer_suggest",
          attrs,
          Destination.recipient("composer_suggest", attrs)
        )

      {:ok, _} = Platform.Vault.Shared.revoke(admin, secret.slug)
      Platform.AI.ModelResolver.Cache.bust()

      view = open(conn, admin)

      assert has_element?(
               view,
               ~s([data-role="model-row-composer_suggest"] [data-role="model-row-status"]),
               "Needs key"
             )
    end

    test "a saved choice a promoted default contradicts reads the conflict, never Active", %{
      conn: conn,
      admin: admin,
      secret: secret
    } do
      ok_stub(self())
      attrs = verified!(admin, "chat_context_summary", compat(secret))

      {:ok, _} =
        InstallModels.put(
          admin,
          "chat_context_summary",
          attrs,
          Destination.recipient("chat_context_summary", attrs)
        )

      %Platform.Experiments.SurfaceDefault{}
      |> Platform.Experiments.SurfaceDefault.changeset(%{
        surface_key: "chat.context_summary",
        surface_target: "chat.context_summary",
        seq: 1,
        kind: "promote",
        payload: %{"provider" => "anthropic"}
      })
      |> Repo.insert!()

      view = open(conn, admin)
      row = ~s([data-role="model-row-chat_context_summary"])

      assert has_element?(
               view,
               row <> ~s( [data-role="model-row-status"]),
               "Experiment names another provider"
             )

      refute has_element?(view, row <> ~s( [data-role="model-row-status"]), "Active")
      assert has_element?(view, row <> ~s( [data-role="model-row-conflict"]), "make no calls")
    end
  end

  # ── Edit, test, confirm, save ───────────────────────────────────────

  describe "OpenAI-compatible" do
    test "Save stays disabled until a Test passes, and an endpoint edit disables it again", %{
      conn: conn,
      admin: admin,
      secret: secret,
      canary: canary
    } do
      ok_stub(self())
      view = open(conn, admin)
      edit(view, "composer_suggest")
      refute_canary(view, canary)

      change(view, compat(secret))
      assert has_element?(view, ~s([data-role="model-base-url"]))
      assert save_disabled?(view)
      refute_canary(view, canary)

      assert has_element?(
               view,
               ~s([data-role="model-test-disclosure"]),
               "before you confirm"
             )

      press_test(view)
      assert_received {:stub_called, "127.0.0.1"}

      assert has_element?(
               view,
               ~s([data-role="model-test-result"][data-state="passed"]),
               "The endpoint answered a test request at"
             )

      refute save_disabled?(view)
      refute_canary(view, canary)

      change(view, compat(secret, "http://127.0.0.1:9912/v1"))
      assert save_disabled?(view)
      refute has_element?(view, ~s([data-role="model-test-result"]))
      refute_canary(view, canary)
    end

    test "a query string in the endpoint is refused beside the field", %{
      conn: conn,
      admin: admin,
      secret: secret
    } do
      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, compat(secret, @url <> "?key=x"))
      assert render(view) =~ "can&#39;t carry a query string or fragment"
    end

    test "the confirm step names the recipient, and only the confirm writes", %{
      conn: conn,
      admin: admin,
      secret: secret,
      canary: canary
    } do
      ok_stub(self())
      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, compat(secret))
      press_test(view)

      view |> form(@form) |> render_submit()
      assert row_count() == 0

      assert has_element?(
               view,
               ~s([data-role="destination-recipient"]),
               "the server at 127.0.0.1:9911"
             )

      assert has_element?(
               view,
               ~s([data-role="confirm-question"]),
               "Send the recent messages in a channel to"
             )

      assert has_element?(
               view,
               ~s([data-role="destination-panel"]),
               "can't tell who runs this server"
             )

      assert has_element?(
               view,
               ~s([data-role="confirm-send"]),
               "Send to the server at 127.0.0.1:9911"
             )

      refute_canary(view, canary)

      view |> element(~s([data-role="confirm-send"])) |> render_click()
      assert row_count() == 1

      row = ~s([data-role="model-row-composer_suggest"])

      assert has_element?(
               view,
               row <> ~s( [data-role="model-row-choice"]),
               "OpenAI-compatible endpoint · stub-model"
             )

      assert has_element?(view, row <> ~s( [data-role="model-row-source"]), "Set on this page")
      assert has_element?(view, row <> ~s( [data-role="model-row-status"]), "Active")
      refute_canary(view, canary)

      [event | _] = Enum.reverse(model_audit_events())
      assert event.actor_id == admin.id
      refute inspect(event.metadata) =~ canary
    end

    test "a wrong confirmed destination is refused", %{conn: conn, admin: admin, secret: secret} do
      ok_stub(self())
      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, compat(secret))
      press_test(view)
      view |> form(@form) |> render_submit()

      render_click(view, "confirm_save", %{"destination" => "Anthropic (api.anthropic.com)"})
      assert row_count() == 0
    end
  end

  describe "Anthropic" do
    test "Save stays disabled until a Test passes; a model edit disables it again", %{
      conn: conn,
      admin: admin,
      secret: secret,
      canary: canary
    } do
      stub_vendors_ok()
      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, %{"provider" => "anthropic", "model" => "", "credential_id" => secret.id})

      refute has_element?(view, ~s([data-role="model-base-url"]))
      assert has_element?(view, ~s([data-role="model-test"]), "Test")
      assert has_element?(view, ~s([data-role="model-default-hint"]), "claude-haiku-5-5")
      assert save_disabled?(view)

      press_test(view)

      assert has_element?(
               view,
               ~s([data-role="model-test-result"][data-state="passed"]),
               "Anthropic answered a test request"
             )

      refute save_disabled?(view)
      refute_canary(view, canary)

      change(view, %{
        "provider" => "anthropic",
        "model" => "claude-other",
        "credential_id" => secret.id
      })

      assert save_disabled?(view)

      # Even a forced submit opens no confirm while the Test is stale.
      view |> form(@form) |> render_submit()
      refute has_element?(view, ~s([data-role="confirm-send"]))
    end

    test "a failed Test shows a fixed sentence and keeps Save disabled", %{
      conn: conn,
      admin: admin,
      secret: secret,
      canary: canary
    } do
      put_app_env(
        :anthropic_req_client,
        Req.new(plug: {Req.Test, __MODULE__.EchoAnthropic}, retry: false)
      )

      Req.Test.stub(__MODULE__.EchoAnthropic, fn conn ->
        echoed = conn |> Plug.Conn.get_req_header("x-api-key") |> Enum.join()

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => "bad key #{echoed}"}))
      end)

      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, %{"provider" => "anthropic", "model" => "", "credential_id" => secret.id})
      press_test(view)

      assert has_element?(view, ~s([data-role="model-test-result"][data-state="failed"]))
      assert save_disabled?(view)
      refute_canary(view, canary)
    end
  end

  describe "Off" do
    test "Off hides model, endpoint and key, shows the off effect, and confirms 'Turn off'", %{
      conn: conn,
      admin: admin,
      canary: canary
    } do
      view = open(conn, admin)
      edit(view, "composer_suggest")
      change(view, %{"provider" => "off"})

      refute has_element?(view, ~s([data-role="model-model"]))
      refute has_element?(view, ~s([data-role="model-base-url"]))
      refute has_element?(view, ~s([data-role="model-credential"]))
      refute has_element?(view, ~s([data-role="model-test"]))

      assert has_element?(
               view,
               ~s([data-role="destination-text"]),
               Destination.off_effect("composer_suggest")
             )

      refute save_disabled?(view)
      view |> form(@form) |> render_submit()

      assert has_element?(
               view,
               ~s([data-role="confirm-question"]),
               "Turn off Composer suggestions?"
             )

      view |> element(~s([data-role="confirm-send"])) |> render_click()

      assert [%{provider: "off"}] = Repo.all(Platform.AI.InstallModels.Setting)
      refute_canary(view, canary)
    end
  end

  describe "Use server default" do
    test "offered only for a saved choice; its confirm names the env destination and clears", %{
      conn: conn,
      admin: admin
    } do
      view = open(conn, admin)
      edit(view, "composer_suggest")
      refute has_element?(view, ~s([data-role="model-use-default"]))
      view |> element(~s([data-role="model-edit-close"])) |> render_click()

      {:ok, _} = InstallModels.put(admin, "composer_suggest", %{"provider" => "off"}, "off")
      view = open(conn, admin)
      edit(view, "composer_suggest")
      view |> element(~s([data-role="model-use-default"])) |> render_click()

      assert has_element?(
               view,
               ~s([data-role="server-default-destination"]),
               Destination.off_effect("composer_suggest")
             )

      view |> element(~s([data-role="confirm-clear"])) |> render_click()
      assert row_count() == 0
    end

    # Moore, stage 3 audit: with nothing saved, a promoted default naming
    # another provider is FOLLOWED, so the row and the "Use server default"
    # confirm must name that recipient too, not only the server default.
    test "a promoted default naming Anthropic over a local server default is named on the row and in the clear confirm",
         %{conn: conn, admin: admin} do
      Application.put_env(:platform, :chat_context_summary, %{
        provider: :ollama,
        base_url: "http://127.0.0.1:11434/v1",
        model: "env-model"
      })

      %Platform.Experiments.SurfaceDefault{}
      |> Platform.Experiments.SurfaceDefault.changeset(%{
        surface_key: "chat.context_summary",
        surface_target: "chat.context_summary",
        seq: 1,
        kind: "promote",
        payload: %{"provider" => "anthropic", "model" => "claude-arm"}
      })
      |> Repo.insert!()

      notice = "An experiment also sends some of this to Anthropic (api.anthropic.com)."
      row = ~s([data-role="model-row-chat_context_summary"])

      # Nothing saved: the row names the arm's recipient.
      view = open(conn, admin)
      assert has_element?(view, row <> ~s( [data-role="model-row-experiment"]), notice)
      assert has_element?(view, row <> ~s( [data-role="model-row-status"]), "Active")

      # A saved Off row: the row is Off (no call, no notice), and the
      # "Use server default" confirm names the arm's recipient beside the
      # local server it switches back to.
      {:ok, _} = InstallModels.put(admin, "chat_context_summary", %{"provider" => "off"}, "off")
      view = open(conn, admin)
      refute has_element?(view, row <> ~s( [data-role="model-row-experiment"]))

      edit(view, "chat_context_summary")
      view |> element(~s([data-role="model-use-default"])) |> render_click()

      assert has_element?(
               view,
               ~s([data-role="server-default-destination"]),
               "the server at 127.0.0.1:11434"
             )

      assert has_element?(view, ~s([data-role="server-default-experiment"]), notice)

      # A same-provider default names nobody new.
      Repo.delete_all(Platform.Experiments.SurfaceDefault)
      view = open(conn, admin)
      edit(view, "chat_context_summary")
      view |> element(~s([data-role="model-use-default"])) |> render_click()
      refute has_element?(view, ~s([data-role="server-default-experiment"]))
    end
  end

  describe "copy rulings (Moore, 27 Dec)" do
    test "file cards: the confirm uses Destination.disclosure as-is, 'New uploads only' included",
         %{
           conn: conn,
           admin: admin,
           secret: secret
         } do
      stub_vendors_ok()
      view = open(conn, admin)
      edit(view, "file_cards")
      change(view, %{"provider" => "anthropic", "model" => "", "credential_id" => secret.id})
      press_test(view)
      view |> form(@form) |> render_submit()

      expected = Destination.disclosure("file_cards", %{"provider" => "anthropic"})
      assert expected =~ "New uploads only"

      assert has_element?(
               view,
               ~s([data-role="model-confirm"] [data-role="destination-panel"]),
               expected
             )
    end

    test "Use server default names the ENV default, not the saved choice", %{
      conn: conn,
      admin: admin,
      secret: secret
    } do
      put_os_env("MODELS_LIVE_COMPOSER_KEY", "env-dummy-not-real")

      Application.put_env(:platform, :chat_composer_suggest, %{
        provider: :anthropic,
        api_key_env: "MODELS_LIVE_COMPOSER_KEY"
      })

      ok_stub(self())
      attrs = verified!(admin, "composer_suggest", compat(secret))

      {:ok, _} =
        InstallModels.put(
          admin,
          "composer_suggest",
          attrs,
          Destination.recipient("composer_suggest", attrs)
        )

      view = open(conn, admin)
      edit(view, "composer_suggest")
      view |> element(~s([data-role="model-use-default"])) |> render_click()

      assert has_element?(
               view,
               ~s([data-role="server-default-destination"]),
               "Anthropic (api.anthropic.com)"
             )

      refute has_element?(view, ~s([data-role="server-default-destination"]), "127.0.0.1")
    end

    test "every runtime reason atom has its own plain sentence" do
      generic = InstallModels.reason_text(:something_unmapped)

      for reason <- [
            :choice_changed,
            :empty_reply,
            :not_configured,
            :arm_provider_conflict,
            :key_unreadable
          ] do
        text = InstallModels.reason_text(reason)
        refute text == generic, inspect(reason)
        refute text =~ inspect(reason)
      end
    end
  end

  # Task 01a2b8da stage 5: review items and Moore's held page line.
  describe "stage 5 review" do
    test "one general line says agents and modules may use their own provider", %{
      conn: conn,
      admin: admin
    } do
      view = open(conn, admin)

      assert has_element?(
               view,
               ~s(p.text-subtle[data-role="models-scope-note"]),
               "Agents and installed modules can use their own AI provider; those aren't listed here."
             )
    end

    test "clearing the Endpoint says it is required beside the field", %{
      conn: conn,
      admin: admin,
      secret: secret
    } do
      view = open(conn, admin)
      edit(view, "composer_suggest")

      # Empty from the start: not flagged yet.
      change(view, Map.put(compat(secret), "base_url", ""))
      refute has_element?(view, ~s([role="alert"]), "Endpoint is required")

      change(view, compat(secret))
      change(view, Map.put(compat(secret), "base_url", ""))

      assert has_element?(
               view,
               ~s(#model-edit-form [role="alert"]),
               "Endpoint is required. Enter its base URL."
             )

      assert save_disabled?(view)

      # It stays while the Endpoint is empty, even when another field changes ...
      change(view, compat(secret) |> Map.put("base_url", "") |> Map.put("model", "other-model"))
      assert has_element?(view, ~s(#model-edit-form [role="alert"]), "Endpoint is required")

      # ... and goes once it is filled in.
      change(view, compat(secret))
      refute has_element?(view, ~s(#model-edit-form [role="alert"]), "Endpoint is required")
    end

    test "the aria-modal edit dialog traps focus", %{conn: conn, admin: admin} do
      view = open(conn, admin)
      edit(view, "composer_suggest")

      # LiveView's focus_wrap: its hook keeps Tab inside the dialog, and the
      # dialog focuses its first control when it opens.
      assert has_element?(
               view,
               ~s(#model-edit-panel[role="dialog"][aria-modal="true"][phx-hook="Phoenix.FocusWrap"][phx-mounted])
             )
    end
  end

  describe "hosted" do
    test "every row reads Unavailable, Edit is disabled and nothing can be saved", %{
      conn: conn,
      admin: admin
    } do
      GatewayStub.set(GatewayStub.linked())
      view = open(conn, admin)

      for key <- Features.keys() do
        row = ~s([data-role="model-row-#{key}"])

        assert has_element?(
                 view,
                 row <> ~s( [data-role="model-row-status"]),
                 "Unavailable on hosted installs"
               )

        assert has_element?(view, row <> ~s( [data-role="model-row-edit"][disabled]))
      end

      assert has_element?(view, ~s([data-role="models-hosted-note"]), "privacy policy covers it")

      render_click(view, "edit", %{"feature" => "composer_suggest"})
      refute has_element?(view, ~s([data-role="model-edit"]))

      assert {:error, :hosted_unavailable} =
               InstallModels.put(admin, "composer_suggest", %{"provider" => "off"}, "off")

      assert row_count() == 0
    end
  end
end
