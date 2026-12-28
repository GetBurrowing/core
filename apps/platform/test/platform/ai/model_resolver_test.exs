defmodule Platform.AI.ModelResolverTest do
  @moduledoc """
  Task 01a2b8da stage 1: `Platform.AI.ModelResolver`. No row means the env
  path, a row wins, the key comes only from the row's credential through the
  feature's own vault principal, and the row/grant reads sit behind a
  few-second per-node cache that every write busts.

  async: false — it turns the resolver cache on, sets the hosted Gateway
  stub and OS env vars.
  """
  use Platform.DataCase, async: false

  import Platform.InstallModelsFixtures
  import Platform.VaultFixtures

  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Destination
  alias Platform.AI.InstallModels.Features
  alias Platform.AI.ModelResolver
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Repo
  alias Platform.Vault
  alias Platform.Vault.Credential
  alias Platform.Vault.Shared

  setup do
    on_exit(fn -> GatewayStub.reset() end)
    :ok
  end

  defp put_anthropic!(admin, feature, secret) do
    attrs = verified!(admin, feature, %{"provider" => "anthropic", "credential_id" => secret.id})
    {:ok, _} = InstallModels.put(admin, feature, attrs, Destination.recipient(feature, attrs))
  end

  describe "no row" do
    test "every registry key resolves to nil: the env path" do
      for key <- Features.keys() do
        assert ModelResolver.row(key) == nil
        assert ModelResolver.override(key) == nil
        refute ModelResolver.usable?(key)

        assert ModelResolver.credentials(key, ModelResolver.override(key)) ==
                 {:error, :not_configured}
      end
    end

    test "an unknown feature is nil, never a query on someone else's key" do
      assert ModelResolver.override("not_a_feature") == nil
    end
  end

  describe "a saved row" do
    # Review, stage 5: a blank Model resolves HERE to the feature's or the
    # adapter's default, so no feature's real call gets an explicit nil
    # model (which went out as "model": null) while its Test ran on the
    # adapter default.
    test "a blank Model resolves to a concrete model for every feature and vendor" do
      secret = shared_secret!("sk-test-#{unique()}")

      for feature <- Features.all(),
          provider <- Enum.filter(feature.providers, &(&1 in ["anthropic", "openai"])) do
        Repo.delete_all(Platform.AI.InstallModels.Setting)
        raw_row!(feature.key, %{provider: provider, model: nil, credential_id: secret.id})

        model = ModelResolver.override(feature.key).model
        assert is_binary(model) and model != "", "#{feature.key}/#{provider}: #{inspect(model)}"
        assert model == Features.default_model(feature.key, provider)

        cfg =
          ModelResolver.apply_override(feature.key, %{
            provider: :none,
            model: nil,
            base_url: nil,
            api_key_env: nil
          })

        assert cfg.model == model
      end
    end

    test "'off' overrides a provider set in the environment" do
      put_app_env(:chat_composer_suggest, %{provider: "anthropic", api_key_env: "X_COMPOSER_KEY"})
      put_os_env("X_COMPOSER_KEY", "env-dummy-#{unique()}")

      {:ok, _} = InstallModels.put(admin!(), "composer_suggest", %{"provider" => "off"}, "off")

      assert ModelResolver.override("composer_suggest") == :off
      refute ModelResolver.usable?("composer_suggest")

      assert ModelResolver.credentials(
               "composer_suggest",
               ModelResolver.override("composer_suggest")
             ) == {:error, :not_configured}
    end

    test "openai_compatible hands the :ollama adapter atom and always the row's base_url" do
      put_os_env("OLLAMA_BASE_URL", "http://trap.invalid:1/v1")

      raw_row!("chat_context_summary", %{
        provider: "openai_compatible",
        model: "stub-model",
        base_url: "http://127.0.0.1:9999/v1"
      })

      assert %{provider_atom: :ollama, base_url: "http://127.0.0.1:9999/v1", model: "stub-model"} =
               ModelResolver.override("chat_context_summary")

      # Keyless: usable, and credentials are an empty map (no key, no slug).
      assert ModelResolver.usable?("chat_context_summary")

      assert ModelResolver.credentials(
               "chat_context_summary",
               ModelResolver.override("chat_context_summary")
             ) == %{}
    end

    test "anthropic with a blank model uses the feature default" do
      admin = admin!()
      put_anthropic!(admin, "composer_suggest", shared_secret!("sk-test-#{unique()}"))

      assert %{provider_atom: :anthropic, model: "claude-haiku-5-5", base_url: nil} =
               ModelResolver.override("composer_suggest")
    end

    test "credentials read the row's key through the feature's principal" do
      value = "sk-test-#{unique()}"
      put_anthropic!(admin!(), "meetings_intent", shared_secret!(value))

      assert ModelResolver.usable?("meetings_intent")

      assert ModelResolver.credentials(
               "meetings_intent",
               ModelResolver.override("meetings_intent")
             ) == %{api_key: value}
    end

    test "usable? decrypts nothing and writes no vault access-log row" do
      secret = shared_secret!("sk-test-#{unique()}")
      put_anthropic!(admin!(), "composer_suggest", secret)
      before_used = Repo.get!(Credential, secret.id).last_used_at
      logs = access_log_count()

      for _ <- 1..5, do: assert(ModelResolver.usable?("composer_suggest"))
      _ = ModelResolver.override("composer_suggest")

      assert access_log_count() == logs
      assert Repo.get!(Credential, secret.id).last_used_at == before_used
    end
  end

  describe "no silent fallback" do
    test "an unreadable row key is :not_configured even with every other key around" do
      # Every fallback a feature could reach for: env vars, the platform
      # Vault slug, and ANOTHER feature's readable key on the same secret.
      put_os_env("ANTHROPIC_API_KEY", "env-dummy-#{unique()}")
      put_os_env("OPENAI_API_KEY", "env-dummy-#{unique()}")
      {:ok, _} = Vault.put("anthropic", "api_key", "platform-dummy-#{unique()}")

      shared_value = "sk-intent-#{unique()}"
      secret = shared_secret!(shared_value)
      put_anthropic!(admin!(), "meetings_intent", secret)

      assert ModelResolver.credentials(
               "meetings_intent",
               ModelResolver.override("meetings_intent")
             ) == %{api_key: shared_value}

      # Composer's row names the SAME secret, but its own principal was never
      # granted (written around the context, as a revoked grant would leave it).
      raw_row!("composer_suggest", %{provider: "anthropic", credential_id: secret.id})

      assert ModelResolver.credentials(
               "composer_suggest",
               ModelResolver.override("composer_suggest")
             ) == {:error, :not_configured}

      refute ModelResolver.usable?("composer_suggest")
    end

    test "a revoked grant turns the feature off" do
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")
      put_anthropic!(admin, "file_cards", secret)
      assert ModelResolver.usable?("file_cards")

      :ok = Shared.revoke_system_grant(admin, secret.id, "install_models.file_cards")

      refute ModelResolver.usable?("file_cards")

      assert ModelResolver.credentials("file_cards", ModelResolver.override("file_cards")) ==
               {:error, :not_configured}
    end
  end

  describe "hosted installs" do
    test "rows are ignored" do
      raw_row!("composer_suggest", %{provider: "off"})
      assert ModelResolver.override("composer_suggest") == :off

      GatewayStub.set(GatewayStub.linked())

      assert InstallModels.hosted?()
      assert ModelResolver.row("composer_suggest") == nil
      assert ModelResolver.override("composer_suggest") == nil
    end
  end

  describe "cache" do
    defp count_queries(sources, fun) do
      test_pid = self()
      ref = make_ref()
      handler = "model-resolver-queries-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:platform, :repo, :query],
          fn _event, _measurements, meta, _ ->
            if meta[:source] in sources, do: send(test_pid, {ref, meta[:source]})
          end,
          nil
        )

      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

      collect(ref, [])
    end

    defp collect(ref, acc) do
      receive do
        {^ref, source} -> collect(ref, [source | acc])
      after
        0 -> acc
      end
    end

    test "N calls inside the TTL make at most one query per read" do
      secret = shared_secret!("sk-test-#{unique()}")
      put_anthropic!(admin!(), "composer_suggest", secret)
      enable_cache(60_000)

      overrides =
        count_queries(["install_model_settings"], fn ->
          for _ <- 1..50, do: ModelResolver.override("composer_suggest")
        end)

      assert length(overrides) <= 1

      gates =
        count_queries(["install_model_settings", "vault_access_grants"], fn ->
          for _ <- 1..50, do: assert(ModelResolver.usable?("composer_suggest"))
        end)

      # The row is already cached; only the grant check is a (single) miss.
      assert length(gates) <= 1
    end

    test "a TTL of 0 queries every time (the cache, not luck, made the count)" do
      raw_row!("composer_suggest", %{provider: "off"})
      enable_cache(0)

      queries =
        count_queries(["install_model_settings"], fn ->
          for _ <- 1..5, do: ModelResolver.override("composer_suggest")
        end)

      assert length(queries) == 5
    end

    test "a resolve before and after put in the same VM shows the new value" do
      enable_cache(60_000)
      admin = admin!()

      assert ModelResolver.override("composer_suggest") == nil
      {:ok, _} = InstallModels.put(admin, "composer_suggest", %{"provider" => "off"}, "off")
      assert ModelResolver.override("composer_suggest") == :off

      put_anthropic!(admin, "composer_suggest", shared_secret!("sk-test-#{unique()}"))
      assert %{provider_atom: :anthropic} = ModelResolver.override("composer_suggest")
      assert ModelResolver.usable?("composer_suggest")

      {:ok, _} = InstallModels.clear(admin, "composer_suggest")
      assert ModelResolver.override("composer_suggest") == nil
    end

    test "the key itself is read fresh from the Vault on every call" do
      enable_cache(60_000)
      admin = admin!()
      secret = shared_secret!("sk-first-#{unique()}")
      put_anthropic!(admin, "meetings_summary", secret)

      assert %{api_key: "sk-first-" <> _} =
               ModelResolver.credentials(
                 "meetings_summary",
                 ModelResolver.override("meetings_summary")
               )

      second = "sk-second-#{unique()}"
      :ok = rotate!(admin, secret.slug, second)

      assert ModelResolver.credentials(
               "meetings_summary",
               ModelResolver.override("meetings_summary")
             ) == %{api_key: second}
    end
  end

  # Task 01a2b8da stage 5 (review case 01a2b8eb): a change on /admin/vault
  # busts the cache, so with the cache ON (TTL a minute) a revoked key
  # reads :needs_key at once, not after one TTL.
  describe "a vault change busts the cache" do
    setup do
      enable_cache(60_000)
      admin = admin!()
      secret = shared_secret!("sk-test-#{unique()}")
      put_anthropic!(admin, "composer_suggest", secret)

      # Warm the cache: these reads are now served from it.
      assert ModelResolver.usable?("composer_suggest")
      assert status("composer_suggest", admin) == :active
      assert Platform.Chat.ComposerSuggest.enabled?()

      %{admin: admin, secret: secret}
    end

    defp status(key, admin) do
      {:ok, entries} = InstallModels.list(admin)
      Enum.find(entries, &(&1.key == key)).status
    end

    defp assert_revoked(admin) do
      assert status("composer_suggest", admin) == :needs_key
      refute ModelResolver.usable?("composer_suggest")
      refute Platform.Chat.ComposerSuggest.enabled?()

      assert ModelResolver.credentials(
               "composer_suggest",
               ModelResolver.override("composer_suggest")
             ) == {:error, :not_configured}
    end

    test "deleting the shared secret (Vault.Shared.revoke/2)", %{admin: admin, secret: secret} do
      assert {:ok, _} = Shared.revoke(admin, secret.slug)
      assert_revoked(admin)
    end

    test "revoking the feature's system grant", %{admin: admin, secret: secret} do
      assert :ok =
               Shared.revoke_system_grant(
                 admin,
                 secret.id,
                 Features.principal("composer_suggest")
               )

      assert_revoked(admin)
    end

    test "rotating the secret drops cached grant checks too", %{admin: admin, secret: secret} do
      # A grant removed behind the cache's back (no bust) stays "usable"
      # while cached; the rotate is what drops the entry.
      Repo.delete_all(Platform.Vault.AccessGrant)
      assert ModelResolver.usable?("composer_suggest")

      :ok = rotate!(admin, secret.slug, "sk-rotated-#{unique()}")
      refute ModelResolver.usable?("composer_suggest")
    end

    test "granting a system reader shows at once too", %{admin: admin, secret: secret} do
      principal = Features.principal("composer_suggest")
      Repo.delete_all(Platform.Vault.AccessGrant)
      Platform.AI.ModelResolver.Cache.clear_local()
      refute ModelResolver.usable?("composer_suggest")

      assert :ok = Shared.grant_system(admin, secret.id, principal)
      assert ModelResolver.usable?("composer_suggest")
    end

    test "list/1 reads past the cache, even for a change nothing busted", %{admin: admin} do
      # Behind every bust: the grant goes straight from the table.
      Repo.delete_all(Platform.Vault.AccessGrant)

      # The hot gate still serves its cached answer (one TTL at most) ...
      assert ModelResolver.usable?("composer_suggest")
      # ... the page never does.
      assert status("composer_suggest", admin) == :needs_key
    end
  end

  defp rotate!(admin, slug, value) do
    case Shared.rotate(admin, slug, value) do
      :ok -> :ok
      {:ok, _} -> :ok
    end
  end
end
