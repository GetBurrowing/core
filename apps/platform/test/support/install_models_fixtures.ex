defmodule Platform.InstallModelsFixtures do
  @moduledoc """
  Fixtures for `Platform.AI.InstallModels` / `Platform.AI.ModelResolver`
  tests (task 01a2b8da). Every key value is an obviously fake test string.
  """

  import Ecto.Query
  import Platform.VaultFixtures

  alias Platform.AI.InstallModels.Setting
  alias Platform.Audit.Event
  alias Platform.Repo
  alias Platform.Vault.AccessGrant
  alias Platform.Vault.AccessLog
  alias Platform.Vault.Shared

  @doc "A `/admin/vault` shared secret holding `value`."
  def shared_secret!(value, slug \\ nil) do
    {:ok, secret} =
      Shared.create(admin!(), %{slug: slug || unique_slug("models"), value: value}, [])

    secret
  end

  @doc "A canary key value: `sk-canary-` plus 16 random hex characters."
  def canary, do: "sk-canary-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  @doc """
  Insert a settings row directly, with NO grant (bypasses the context).
  A non-off row gets the `verified_fingerprint` a verified save would have
  stored, unless `attrs` names one (pass `verified_fingerprint: nil` for a
  row that was never verified).
  """
  def raw_row!(feature, attrs) do
    attrs = Map.merge(%{feature: feature}, attrs)

    attrs =
      if Map.has_key?(attrs, :verified_fingerprint) or attrs[:provider] == "off",
        do: attrs,
        else: Map.put(attrs, :verified_fingerprint, fingerprint_of(attrs))

    %Setting{}
    |> Setting.changeset(attrs)
    |> Repo.insert!()
  end

  @doc "The fingerprint a verified save stores for these row fields."
  def fingerprint_of(attrs) do
    Platform.AI.InstallModels.fingerprint(%{
      provider: attrs[:provider],
      base_url: attrs[:base_url],
      model: attrs[:model],
      credential_id: attrs[:credential_id]
    })
  end

  @doc "The credential ids `principal` holds a system grant on."
  def system_grants(principal) do
    grantee_id = Map.fetch!(Platform.Vault.system_principals(), principal)

    from(g in AccessGrant,
      where: g.grantee_type == "system" and g.grantee_id == ^grantee_id,
      select: g.credential_id
    )
    |> Repo.all()
  end

  @doc "Every audit event of this context."
  def model_audit_events do
    from(e in Event, where: like(e.event_type, "platform.models.%"), order_by: e.id)
    |> Repo.all()
  end

  def access_log_count do
    Repo.aggregate(AccessLog, :count)
  end

  def row_count do
    Repo.aggregate(Setting, :count)
  end

  @doc "Enable the resolver cache with `ttl` ms for the rest of the test."
  def enable_cache(ttl \\ 5_000) do
    previous = Application.get_env(:platform, Platform.AI.ModelResolver)
    Application.put_env(:platform, Platform.AI.ModelResolver, cache_ttl_ms: ttl)
    Platform.AI.ModelResolver.Cache.clear_local()

    ExUnit.Callbacks.on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, Platform.AI.ModelResolver, previous),
        else: Application.delete_env(:platform, Platform.AI.ModelResolver)

      Platform.AI.ModelResolver.Cache.clear_local()
    end)
  end

  @doc "Set `config :platform, key` for the rest of the test."
  def put_app_env(key, value) do
    previous = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:platform, key, v)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  @doc "Set an OS env var for the rest of the test."
  def put_os_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    ExUnit.Callbacks.on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  @doc """
  Route the Anthropic and OpenAI adapters to `Req.Test` stubs that answer a
  valid reply, so `verify/3` passes for a vendor choice.
  """
  def stub_vendors_ok do
    put_app_env(
      :anthropic_req_client,
      Req.new(plug: {Req.Test, Platform.InstallModelsFixtures.AnthropicStub}, retry: false)
    )

    put_app_env(
      :openai_req_client,
      Req.new(plug: {Req.Test, Platform.InstallModelsFixtures.OpenAIStub}, retry: false)
    )

    Req.Test.stub(Platform.InstallModelsFixtures.AnthropicStub, fn conn ->
      Req.Test.json(conn, %{
        "model" => "claude-test",
        "content" => [%{"type" => "text", "text" => "ok"}],
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      })
    end)

    Req.Test.stub(Platform.InstallModelsFixtures.OpenAIStub, fn conn ->
      Req.Test.json(conn, %{
        "model" => "gpt-test",
        "choices" => [%{"message" => %{"content" => "ok"}, "finish_reason" => "stop"}]
      })
    end)
  end

  @doc """
  `attrs` plus a `"verify_token"` from a passing `verify/3` (vendor stubs
  answer ok). Raises if the test call fails.
  """
  def verified!(admin, feature, attrs) do
    if attrs["provider"] in ["anthropic", "openai"], do: stub_vendors_ok()

    {:ok, %{token: token}} = Platform.AI.InstallModels.verify(admin, feature, attrs)
    Map.put(attrs, "verify_token", token)
  end

  @doc """
  Route `Platform.Agents.Providers.Ollama` to a `Req.Test` stub named
  `name`; `fun` is the plug function.
  """
  def stub_ollama(name, fun) do
    put_app_env(:ollama_req_client, Req.new(plug: {Req.Test, name}, retry: false))
    Req.Test.stub(name, fun)
  end
end
