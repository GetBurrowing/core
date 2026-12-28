defmodule Platform.AI.InstallModelsTest do
  @moduledoc """
  Task 01a2b8da stage 1: the /admin/models context. Install admins only,
  not on hosted installs, a confirmed destination before any write, a
  passing test before an unknown server is saved, one vault principal per
  feature, an audit event per change, and no key value anywhere but the
  vault and the provider request.

  async: false — it sets the hosted Gateway stub, app env, OS env and the
  Ollama Req client.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Platform.InstallModelsFixtures
  import Platform.VaultFixtures

  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Destination
  alias Platform.AI.InstallModels.Features
  alias Platform.AI.ModelResolver
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Vault
  alias Platform.Vault.Shared

  @stub __MODULE__.OllamaStub

  setup do
    on_exit(fn -> GatewayStub.reset() end)
    :ok
  end

  defp anthropic(secret), do: %{"provider" => "anthropic", "credential_id" => secret.id}

  defp compat(secret, base_url \\ "http://127.0.0.1:9999/v1") do
    %{
      "provider" => "openai_compatible",
      "model" => "stub-model",
      "base_url" => base_url,
      "credential_id" => secret && secret.id
    }
  end

  defp confirm(feature, attrs), do: Destination.recipient(feature, attrs)

  # Verify (vendor/endpoint stubs answer ok), then put with the token.
  defp put!(admin, feature, attrs) do
    attrs = verified!(admin, feature, attrs)
    {:ok, entry} = InstallModels.put(admin, feature, attrs, confirm(feature, attrs))
    entry
  end

  # A chat completion that answers, recording the Authorization header.
  defp ok_stub(test_pid) do
    stub_ollama(@stub, fn conn ->
      send(test_pid, {:stub_auth, Plug.Conn.get_req_header(conn, "authorization")})

      Req.Test.json(conn, %{
        "model" => "stub-model",
        "choices" => [%{"message" => %{"content" => "ok"}, "finish_reason" => "stop"}]
      })
    end)
  end

  # A hostile endpoint: 500 with the request's Authorization header echoed.
  defp echo_stub do
    stub_ollama(@stub, fn conn ->
      echoed = conn |> Plug.Conn.get_req_header("authorization") |> Enum.join()

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => "bad key #{echoed}"}))
    end)
  end

  describe "admin only" do
    test "a non-install-admin is refused by every function and nothing is written" do
      admin = admin!()
      member = non_admin!()
      secret = shared_secret!("sk-test-#{unique()}")
      attrs = anthropic(secret)

      assert {:error, :unauthorized} =
               InstallModels.put(
                 member,
                 "composer_suggest",
                 attrs,
                 confirm("composer_suggest", attrs)
               )

      assert {:error, :unauthorized} =
               InstallModels.put(nil, "composer_suggest", %{"provider" => "off"}, "off")

      assert {:error, :unauthorized} = InstallModels.verify(member, "composer_suggest", attrs)
      assert {:error, :unauthorized} = InstallModels.clear(member, "composer_suggest")
      assert {:error, :unauthorized} = InstallModels.cancel_edit(member, "composer_suggest")
      assert {:error, :unauthorized} = InstallModels.list(member)

      assert row_count() == 0
      assert model_audit_events() == []
      assert system_grants("install_models.composer_suggest") == []

      # A saved row is not cleared by a non-admin either.
      put!(admin, "composer_suggest", attrs)
      assert {:error, :unauthorized} = InstallModels.clear(member, "composer_suggest")
      assert row_count() == 1
      assert length(model_audit_events()) == 1
    end
  end

  describe "hosted installs" do
    test "writes refuse, list reports every feature unavailable, rows are ignored" do
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")
      put!(admin, "composer_suggest", anthropic(secret))
      events = length(model_audit_events())

      GatewayStub.set(GatewayStub.linked())

      attrs = %{"provider" => "off"}

      assert {:error, :hosted_unavailable} =
               InstallModels.put(admin, "composer_suggest", attrs, "off")

      assert {:error, :hosted_unavailable} = InstallModels.clear(admin, "composer_suggest")

      assert {:error, :hosted_unavailable} =
               InstallModels.verify(admin, "composer_suggest", anthropic(secret))

      assert {:error, :hosted_unavailable} = InstallModels.cancel_edit(admin, "composer_suggest")

      {:ok, entries} = InstallModels.list(admin)
      assert length(entries) == length(Features.all())
      assert Enum.all?(entries, &(&1.status == :hosted_unavailable))

      assert ModelResolver.override("composer_suggest") == nil
      assert length(model_audit_events()) == events
    end
  end

  describe "data destination" do
    test "put without the matching confirmed destination is refused" do
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")
      attrs = anthropic(secret)

      assert {:error, :destination_not_confirmed} =
               InstallModels.put(admin, "composer_suggest", attrs, nil)

      assert {:error, :destination_not_confirmed} =
               InstallModels.put(admin, "composer_suggest", attrs, "OpenAI (api.openai.com)")

      assert {:error, :destination_not_confirmed} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 %{"provider" => "off"},
                 "Anthropic (api.anthropic.com)"
               )

      assert row_count() == 0
      assert model_audit_events() == []
      assert system_grants("install_models.composer_suggest") == []
    end

    test "file cards say switching on reaches new uploads only" do
      secret = shared_secret!("sk-test-#{unique()}")

      assert Destination.disclosure("file_cards", anthropic(secret)) ==
               "The contents of uploaded files will be sent to Anthropic (api.anthropic.com). " <>
                 "New uploads only: files already uploaded are sent only if a server operator runs the file-card backfill."

      assert Destination.disclosure("file_cards", compat(secret)) =~
               "New uploads only: files already uploaded are sent only if a server operator runs the file-card backfill. Burrow can't tell who runs this server."

      refute Destination.disclosure("composer_suggest", anthropic(secret)) =~ "New uploads only"
    end

    test "recipient, disclosure and the test sentence name the destination and claim nothing" do
      secret = shared_secret!("sk-test-#{unique()}")

      assert confirm("composer_suggest", anthropic(secret)) == "Anthropic (api.anthropic.com)"
      assert confirm("design_evaluator", %{"provider" => "openai"}) == "OpenAI (api.openai.com)"
      assert confirm("composer_suggest", %{"provider" => "off"}) == "off"

      assert confirm("composer_suggest", compat(nil, "http://127.0.0.1:8080/v1")) ==
               "the server at 127.0.0.1:8080"

      assert confirm("composer_suggest", compat(nil, "https://models.example.com/v1")) ==
               "the server at models.example.com"

      disclosure = Destination.disclosure("composer_suggest", compat(secret))

      assert disclosure =~
               "The recent messages in a channel will be sent to the server at 127.0.0.1:9999."

      assert disclosure =~ "Burrow can't tell who runs this server."

      test_line = Destination.test_disclosure("composer_suggest", compat(secret))
      assert test_line =~ "the chosen key"
      assert test_line =~ "the server at 127.0.0.1:9999"
      assert test_line =~ "before you confirm"

      off = Destination.off_effect("composer_suggest")

      for text <- [
            disclosure,
            test_line,
            off,
            Destination.disclosure("composer_suggest", anthropic(secret))
          ],
          word <- ~w(private safe secure verified) do
        # "only private if you ... run it" is the one allowed use: a condition, not a claim.
        claim = String.replace(text, "It is only private if you or your organisation run it.", "")
        refute claim =~ ~r/\b#{word}\b/i, "#{inspect(text)} uses #{word}"
      end
    end
  end

  describe "put" do
    test "anthropic and openai save only with a passed verify for the same choice" do
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")

      for {feature, attrs} <- [
            {"composer_suggest", anthropic(secret)},
            {"design_evaluator", %{"provider" => "openai", "credential_id" => secret.id}}
          ] do
        # No token at all.
        assert {:error, :verify_required} =
                 InstallModels.put(admin, feature, attrs, confirm(feature, attrs))

        # A token for a different model of the same provider.
        other = verified!(admin, feature, Map.put(attrs, "model", "other-model"))
        stale = Map.put(attrs, "verify_token", other["verify_token"])

        assert {:error, :verify_required} =
                 InstallModels.put(admin, feature, stale, confirm(feature, stale))
      end

      # A token for openai_compatible does not save an anthropic choice with
      # the same key and model (the provider is in the fingerprint).
      ok_stub(self())
      compat_token = verified!(admin, "composer_suggest", Map.put(compat(secret), "model", "m1"))

      swapped =
        anthropic(secret)
        |> Map.put("model", "m1")
        |> Map.put("verify_token", compat_token["verify_token"])

      assert {:error, :verify_required} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 swapped,
                 confirm("composer_suggest", swapped)
               )

      assert row_count() == 0
      assert model_audit_events() == []
      assert system_grants("install_models.composer_suggest") == []
    end

    test "saves the row, grants the feature's principal, audits old and new without a key" do
      admin = admin!()
      key = canary()
      secret = shared_secret!(key)

      entry = put!(admin, "composer_suggest", anthropic(secret))

      assert %{
               provider: "anthropic",
               model: "claude-haiku-5-5",
               source: :settings,
               status: :active
             } =
               entry

      assert entry.credential_slug == secret.slug
      assert system_grants("install_models.composer_suggest") == [secret.id]
      # No other feature's principal was granted.
      for k <- Features.keys() -- ["composer_suggest"],
          do: assert(system_grants("install_models." <> k) == [])

      assert [event] = model_audit_events()
      assert event.event_type == "platform.models.setting_changed"
      assert event.actor_type == "user"
      assert event.actor_id == admin.id
      assert event.action == "update"
      assert event.resource_type == "install_model_setting"
      assert event.resource_id == "composer_suggest"

      assert event.metadata == %{
               "feature" => "composer_suggest",
               "old" => %{
                 "provider" => nil,
                 "model" => nil,
                 "base_url" => nil,
                 "credential_slug" => nil,
                 "source" => "none"
               },
               "new" => %{
                 "provider" => "anthropic",
                 "model" => nil,
                 "base_url" => nil,
                 "credential_slug" => secret.slug,
                 "source" => "settings"
               }
             }

      refute inspect(event) =~ key
    end

    test "switching credential revokes the principal's grant on the previous one" do
      admin = admin!()
      first = shared_secret!("sk-first-#{unique()}")
      second = shared_secret!("sk-second-#{unique()}")

      put!(admin, "meetings_summary", anthropic(first))
      put!(admin, "meetings_summary", %{"provider" => "openai", "credential_id" => second.id})

      assert system_grants("install_models.meetings_summary") == [second.id]

      assert [_, event] = model_audit_events()
      assert event.metadata["old"]["credential_slug"] == first.slug
      assert event.metadata["old"]["source"] == "settings"
      assert event.metadata["new"]["provider"] == "openai"
    end

    test "provider rules: allowed list, required key, model shape, no endpoint for vendors" do
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")

      assert {:error, :provider_not_allowed} =
               InstallModels.put(
                 admin,
                 "design_evaluator",
                 anthropic(secret),
                 "Anthropic (api.anthropic.com)"
               )

      assert {:error, {:invalid, %{credential_id: _}}} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 %{"provider" => "anthropic"},
                 "Anthropic (api.anthropic.com)"
               )

      bad_model = Map.put(anthropic(secret), "model", "two words")

      assert {:error, {:invalid, %{model: _}}} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 bad_model,
                 confirm("composer_suggest", bad_model)
               )

      with_url = Map.put(anthropic(secret), "base_url", "http://elsewhere.test/v1")

      assert {:error, {:invalid, %{base_url: _}}} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 with_url,
                 confirm("composer_suggest", with_url)
               )

      assert {:error, :unknown_feature} =
               InstallModels.put(admin, "nope", %{"provider" => "off"}, "off")

      assert row_count() == 0
    end

    test "an openai_compatible base URL cannot carry a query string or fragment" do
      admin = admin!()

      for url <- [
            "http://127.0.0.1:9999/v1?key=abc",
            "http://127.0.0.1:9999/v1#k",
            "ftp://x/v1",
            "http://user:pw@h/v1"
          ] do
        attrs = compat(nil, url)

        assert {:error, {:invalid, %{base_url: _}}} =
                 InstallModels.verify(admin, "composer_suggest", attrs)

        assert {:error, {:invalid, %{base_url: _}}} =
                 InstallModels.put(
                   admin,
                   "composer_suggest",
                   attrs,
                   confirm("composer_suggest", attrs)
                 )
      end
    end
  end

  describe "verify and the unknown-server save policy" do
    test "verify on a credential with no prior grant works, and leaves no grant behind" do
      admin = admin!()
      key = "sk-stub-#{unique()}"
      secret = shared_secret!(key)
      ok_stub(self())
      assert system_grants("install_models.composer_suggest") == []

      assert {:ok, %{token: token, latency_ms: ms, at: %DateTime{}}} =
               InstallModels.verify(admin, "composer_suggest", compat(secret))

      assert is_binary(token) and is_integer(ms)
      assert_received {:stub_auth, ["Bearer " <> ^key]}

      # Nothing saved uses the grant: it was revoked right after the call.
      assert system_grants("install_models.composer_suggest") == []
      assert row_count() == 0
    end

    test "a failed test returns a closed reason, echoes nothing and revokes its grant" do
      admin = admin!()
      key = canary()
      secret = shared_secret!(key)
      echo_stub()

      previous_level = Logger.level()

      log =
        capture_log([level: :debug], fn ->
          Logger.configure(level: :debug)

          try do
            result = InstallModels.verify(admin, "composer_suggest", compat(secret))
            send(self(), {:result, result})
          after
            Logger.configure(level: previous_level)
          end
        end)

      assert_received {:result, {:error, {:status, 500}} = result}
      refute inspect(result) =~ key
      refute InstallModels.reason_text({:status, 500}) =~ key
      refute log =~ key
      refute log =~ String.slice(key, 0, 12)
      assert system_grants("install_models.composer_suggest") == []
    end

    test "openai_compatible saves only with a token for the same base_url, model and key" do
      admin = admin!()
      secret = shared_secret!("sk-stub-#{unique()}")
      ok_stub(self())
      attrs = compat(secret)

      assert {:error, :verify_required} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 attrs,
                 confirm("composer_suggest", attrs)
               )

      {:ok, %{token: token}} = InstallModels.verify(admin, "composer_suggest", attrs)

      other_model = attrs |> Map.put("model", "other-model") |> Map.put("verify_token", token)

      assert {:error, :verify_required} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 other_model,
                 confirm("composer_suggest", other_model)
               )

      # Another feature cannot reuse the token either.
      with_token = Map.put(attrs, "verify_token", token)

      assert {:error, :verify_required} =
               InstallModels.put(
                 admin,
                 "chat_context_summary",
                 with_token,
                 confirm("chat_context_summary", with_token)
               )

      assert row_count() == 0

      assert {:ok, %{provider: "openai_compatible", status: :active, verified_at: %DateTime{}}} =
               InstallModels.put(
                 admin,
                 "composer_suggest",
                 with_token,
                 confirm("composer_suggest", with_token)
               )

      assert system_grants("install_models.composer_suggest") == [secret.id]
    end

    test "cancel_edit revokes a grant nothing saved uses and keeps the saved one" do
      admin = admin!()
      saved = shared_secret!("sk-saved-#{unique()}")
      stray = shared_secret!("sk-stray-#{unique()}")
      put!(admin, "file_cards", anthropic(saved))
      :ok = Shared.grant_system(admin, stray.id, "install_models.file_cards")

      assert :ok = InstallModels.cancel_edit(admin, "file_cards")
      assert system_grants("install_models.file_cards") == [saved.id]
    end
  end

  describe "clear" do
    test "deletes the row, revokes the grant and audits the server default as new" do
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")
      put!(admin, "chat_context_summary", anthropic(secret))

      assert {:ok, %{source: :none, status: :off}} =
               InstallModels.clear(admin, "chat_context_summary")

      assert row_count() == 0
      assert system_grants("install_models.chat_context_summary") == []
      assert [_, event] = model_audit_events()
      assert event.event_type == "platform.models.setting_cleared"
      assert event.action == "delete"
      assert event.resource_id == "chat_context_summary"
      assert event.metadata["old"]["source"] == "settings"
      assert event.metadata["new"]["source"] == "none"
    end
  end

  describe "list sources" do
    test ":settings, :environment, :shared_vault_key, :none and :needs_key are told apart" do
      admin = admin!()

      # :environment: composer from env with its key set.
      put_app_env(:chat_composer_suggest, %{provider: "anthropic", api_key_env: "X_COMPOSER_KEY"})
      put_os_env("X_COMPOSER_KEY", "env-dummy-#{unique()}")

      # :shared_vault_key: context summary from env with NO env key, running
      # on the platform Vault's shared "anthropic" key.
      put_app_env(:chat_context_summary, %{provider: "anthropic"})
      {:ok, _} = Vault.put("anthropic", "api_key", "platform-dummy-#{unique()}")

      # :needs_key: file cards from env asking for openai, no env key and
      # no platform "openai" slug.
      put_app_env(:file_cards, %{provider: :openai, api_key_env: "X_UNSET_#{unique()}"})

      # :settings: meeting summaries saved on the page.
      secret = shared_secret!("sk-test-#{unique()}")
      put!(admin, "meetings_summary", anthropic(secret))

      {:ok, entries} = InstallModels.list(admin)
      by_key = Map.new(entries, &{&1.key, &1})

      assert %{
               source: :environment,
               status: :active,
               provider: "anthropic",
               model: "claude-haiku-5-5"
             } =
               by_key["composer_suggest"]

      assert %{source: :shared_vault_key, status: :active, provider: "anthropic"} =
               by_key["chat_context_summary"]

      assert %{source: :environment, status: :needs_key, provider: "openai"} =
               by_key["file_cards"]

      assert %{source: :settings, status: :active, credential_slug: slug} =
               by_key["meetings_summary"]

      assert slug == secret.slug

      assert %{source: :none, status: :off, provider: nil} = by_key["design_evaluator"]

      # Composer has no vault fallback: with its env key gone it needs a key
      # even though the platform "anthropic" slug exists.
      System.delete_env("X_COMPOSER_KEY")
      {:ok, entries} = InstallModels.list(admin)

      assert %{source: :environment, status: :needs_key} =
               Enum.find(entries, &(&1.key == "composer_suggest"))

      # The list never carries a key or vault metadata.
      refute inspect(entries) =~ "sk-test-"
      refute inspect(entries) =~ "fingerprint"
    end

    test "meeting intent with no assignee reports :no_assignee" do
      admin = admin!()
      put!(admin, "meetings_intent", anthropic(shared_secret!("sk-test-#{unique()}")))

      {:ok, entries} = InstallModels.list(admin)
      entry = Enum.find(entries, &(&1.key == "meetings_intent"))

      assert Platform.Roles.assignee_for("meetings.intent_classify") == nil
      assert entry.status == :no_assignee

      agent = agent!()
      {:ok, _} = Platform.Roles.set_override("meetings.intent_classify", agent.id)

      {:ok, entries} = InstallModels.list(admin)
      assert Enum.find(entries, &(&1.key == "meetings_intent")).status == :active
    end
  end

  describe "keys are never logged or audited" do
    test "a canary key is absent from audit metadata and :debug logs across put, verify, clear" do
      admin = admin!()
      key = canary()
      secret = shared_secret!(key)
      ok_stub(self())

      previous_level = Logger.level()

      log =
        capture_log([level: :debug], fn ->
          Logger.configure(level: :debug)

          try do
            attrs = compat(secret)
            {:ok, %{token: token}} = InstallModels.verify(admin, "composer_suggest", attrs)
            attrs = Map.put(attrs, "verify_token", token)

            {:ok, _} =
              InstallModels.put(
                admin,
                "composer_suggest",
                attrs,
                confirm("composer_suggest", attrs)
              )

            _ =
              ModelResolver.credentials(
                "composer_suggest",
                ModelResolver.override("composer_suggest")
              )

            _ = ModelResolver.usable?("composer_suggest")
            {:ok, _} = InstallModels.list(admin)
            :ok = InstallModels.cancel_edit(admin, "composer_suggest")
            {:ok, _} = InstallModels.clear(admin, "composer_suggest")
          after
            Logger.configure(level: previous_level)
          end
        end)

      refute log =~ key
      refute log =~ String.slice(key, 0, 12)

      for event <- model_audit_events() do
        refute Jason.encode!(event.metadata) =~ key
        refute Jason.encode!(event.metadata) =~ String.slice(key, 0, 12)
      end
    end
  end

  describe "registry" do
    test "six features, each with its own principal, and dependency inference read-only" do
      assert length(Features.all()) == 6
      principals = Platform.Vault.system_principals()
      for key <- Features.keys(), do: assert(Map.has_key?(principals, "install_models." <> key))

      assert [
               %{
                 key: "stack_dependency_inference",
                 recipient: "Anthropic (api.anthropic.com)",
                 notice: notice
               }
             ] =
               Features.read_only_notices()

      assert notice =~ "It has no provider choice."
      assert Enum.any?(Features.excluded(), &(&1.key == "stack_dependency_inference"))
    end
  end

  # Moore, stage 3: a saved choice a live experiment payload contradicts is
  # stopped (`:arm_provider_conflict`), so the page must never call it Active.
  describe "list/1 :arm_conflict" do
    defp promote_default!(surface, payload, seq) do
      %Platform.Experiments.SurfaceDefault{}
      |> Platform.Experiments.SurfaceDefault.changeset(%{
        surface_key: surface,
        surface_target: surface,
        seq: seq,
        kind: if(payload, do: "promote", else: "revert"),
        payload: payload
      })
      |> Repo.insert!()
    end

    defp entry_for(admin, key) do
      {:ok, entries} = InstallModels.list(admin)
      Enum.find(entries, &(&1.key == key))
    end

    defp compat_choice!(feature) do
      secret = shared_secret!("sk-test-#{unique()}")

      raw_row!(feature, %{
        provider: "openai_compatible",
        model: "row-model",
        base_url: "http://127.0.0.1:9999/v1",
        credential_id: secret.id
      })

      :ok = Shared.grant_system(admin!(), secret.id, Features.principal(feature))
      ModelResolver.Cache.bust()
    end

    for {feature, surface} <- [
          {"chat_context_summary", "chat.context_summary"},
          {"meetings_summary", "meetings.brief_synthesis"}
        ] do
      test "#{feature}: a promoted default naming another provider reads :arm_conflict" do
        admin = admin!()
        compat_choice!(unquote(feature))
        assert entry_for(admin, unquote(feature)).status == :active
        assert entry_for(admin, unquote(feature)).conflict_effect == nil

        promote_default!(unquote(surface), %{"provider" => "anthropic"}, 1)
        entry = entry_for(admin, unquote(feature))
        assert entry.status == :arm_conflict

        assert entry.conflict_effect =~ "makes no calls" or
                 entry.conflict_effect =~ "make no calls"

        # Reverting the default (payload nil) clears it.
        promote_default!(unquote(surface), nil, 2)
        assert entry_for(admin, unquote(feature)).status == :active
      end

      test "#{feature}: a same-provider or provider-less default stays :active" do
        admin = admin!()
        compat_choice!(unquote(feature))
        promote_default!(unquote(surface), %{"provider" => "ollama"}, 1)
        assert entry_for(admin, unquote(feature)).status == :active

        promote_default!(unquote(surface), %{"max_tokens" => 200}, 2)
        assert entry_for(admin, unquote(feature)).status == :active
      end
    end

    test "a running experiment's variant naming another provider reads :arm_conflict" do
      admin = admin!()
      compat_choice!("chat_context_summary")

      experiment =
        Repo.insert!(%Platform.Experiments.Experiment{
          slug: "ctx-#{unique()}",
          name: "ctx arm",
          primary_metric: "m",
          status: "running",
          surface_key: "chat.context_summary",
          surface_target: "chat.context_summary"
        })

      Repo.insert!(%Platform.Experiments.Variant{
        experiment_id: experiment.id,
        slug: "arm-b",
        weight: 1,
        payload: %{"provider" => "openai"}
      })

      assert entry_for(admin, "chat_context_summary").status == :arm_conflict

      Repo.update!(Ecto.Changeset.change(experiment, status: "concluded"))
      assert entry_for(admin, "chat_context_summary").status == :active
    end

    test "with no saved choice a conflicting default is not a conflict (the arm just runs)" do
      admin = admin!()
      promote_default!("chat.context_summary", %{"provider" => "anthropic"}, 1)
      refute entry_for(admin, "chat_context_summary").status == :arm_conflict
    end
  end
end
