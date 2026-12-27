defmodule Platform.AI.InstallModels do
  @moduledoc """
  The context behind /admin/models (task 01a2b8da stage 1): which provider
  and model each install-level AI feature uses, chosen by an install admin
  instead of the server's environment.

  ## Rules every function keeps

    * **Install admins only.** Every function starts with
      `Platform.Access.authorize_install/1`; anyone else gets
      `{:error, :unauthorized}` and nothing is written (no row, no grant, no
      audit event).
    * **Not on hosted installs.** `put/4`, `clear/2`, `verify/3` and
      `cancel_edit/2` refuse with `{:error, :hosted_unavailable}` when
      `hosted?/0`; `Platform.AI.ModelResolver` ignores rows there and
      `list/1` reports every feature as `:hosted_unavailable`.
    * **The admin confirms the destination.** `put/4` takes the recipient
      string the admin confirmed and refuses unless it equals
      `Destination.recipient/2` for exactly the attrs being saved.
    * **Every provider is tested first.** Any row other than Off saves
      only with a token from `verify/3` for the same
      `provider|base_url|model|credential_id`, issued at most 15 minutes
      ago. That covers an unknown OpenAI-compatible server AND a vendor
      model that refuses the feature's own request options (newer Claude
      models reject the `temperature` most features send), which would
      otherwise break the feature silently.
    * **One vault principal per feature.** Saving grants
      `"install_models.<feature>"` `use` on the chosen `/admin/vault` secret
      and revokes it from the previous one, in the same transaction as the
      row and the audit event.
    * **Keys never leave the vault here.** Nothing returns, logs or audits a
      key value or vault metadata; a failed test returns a closed reason
      atom (`reason_text/1`), never a response body.

  Changes apply on the next provider call: every feature reads its config
  per call, and the resolver's few-second cache is busted on every write.
  The meetings readiness summary (`Platform.Meetings.Readiness`) is cleared
  too; on other nodes its status display can lag by up to 60 s, provider
  calls do not.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias Platform.Access
  alias Platform.Agents.EndpointCheck
  alias Platform.AI.InstallModels.Destination
  alias Platform.AI.InstallModels.Features
  alias Platform.AI.InstallModels.Setting
  alias Platform.AI.ModelResolver
  alias Platform.AI.ModelResolver.Cache
  alias Platform.Audit
  alias Platform.Audit.Event
  alias Platform.Chat.ContextSummary.Config, as: SharedConfig
  alias Platform.Repo
  alias Platform.Vault.AccessGrant
  alias Platform.Vault.Credential
  alias Platform.Vault.Shared

  @verify_salt "install_models.verify"
  @verify_max_age_s 15 * 60
  @test_timeout_ms 15_000
  @env_defaults %{provider: :none, model: nil, base_url: nil, api_key_env: nil}

  @type error ::
          :unauthorized
          | :hosted_unavailable
          | :unknown_feature
          | :provider_not_allowed
          | :destination_not_confirmed
          | :verify_required
          | {:invalid, %{atom() => String.t()}}

  # ── Hosted signal ──────────────────────────────────────────────────

  @doc """
  True on a hosted install. The ONE place the signal is read, so it can be
  swapped here alone: today it is `Platform.Hosting.AgentUsage.Gateway`'s
  `linked?/0` (both Burrow Cloud link env names rendered), the same signal
  behind `AgentUsage.hosting_state/0`. Cheap: it makes no request.
  """
  @spec hosted?() :: boolean()
  def hosted?, do: Platform.Hosting.AgentUsage.Gateway.impl().linked?() == true

  # ── Read ───────────────────────────────────────────────────────────

  @doc """
  One entry per feature in `Features.all/0`:
  `%{key, label, data_sent, providers, provider, model, base_url, source,
  status, credential_id, credential_slug, credential_name, verified_at,
  server_default}`.

    * `server_default` - `%{provider, model, base_url, source, status}` of
      the env path alone, what "Use server default" would switch to. Read
      from the env-only readers, so a saved row never reports itself here.

    * `provider` - `"off" | "anthropic" | "openai" | "openai_compatible"`,
      or nil when nothing is configured anywhere.
    * `source` - `:settings` (a saved row), `:environment` (the server's
      env/YAML default), `:shared_vault_key` (the env default running on
      the platform Vault's shared provider key because its own env key is
      unset), or `:none`.
    * `status` - `:active | :off | :needs_key | :no_assignee |
      :arm_conflict | :hosted_unavailable`. `:arm_conflict`: a saved
      choice that a running experiment's variant or a promoted default
      contradicts by naming a different provider, so the feature (or, for
      meeting summaries, its synthesis pass) makes no call
      (`:arm_provider_conflict`) until that payload is gone. Never
      reported as `:active`.
    * `conflict_effect` - the feature's sentence for `:arm_conflict`, else
      nil.
    * `experiment_notices` - with NO saved choice, a running experiment's
      variant or a promoted default that names a provider other than the
      server default's is followed, so part of the data goes there too
      (Moore, stage 3 audit). One sentence per such recipient, e.g. "An
      experiment also sends some of this to Anthropic (api.anthropic.com).";
      `[]` otherwise, and always `[]` for a saved choice (that case is
      `:arm_conflict` and makes no call). `server_default` carries the same
      list for the "Use server default" confirm.

  Never a key value and never vault metadata. Read past the resolver cache
  (`ModelResolver.Cache.bypass/1`), so a revoked key or grant shows at once.
  """
  @spec list(term()) :: {:ok, [map()]} | {:error, :unauthorized}
  def list(actor) do
    with :ok <- Access.authorize_install(actor) do
      hosted = hosted?()
      # The page's status read skips the resolver cache (task 01a2b8da
      # stage 5): it is not a hot path, and a cached row or grant check
      # could call a key revoked a moment ago "Active".
      {:ok, Cache.bypass(fn -> Enum.map(Features.all(), &entry(&1, hosted)) end)}
    end
  end

  defp entry(feature, hosted) do
    row = if hosted, do: nil, else: ModelResolver.row(feature.key)

    view =
      case row do
        nil -> env_view(feature)
        row -> row_view(feature, row)
      end

    view = if hosted, do: %{view | status: :hosted_unavailable}, else: view

    server_default =
      feature
      |> server_default(row, view)
      |> then(&Map.put(&1, :experiment_notices, experiment_notices(feature, &1, hosted)))

    Map.merge(
      %{
        key: feature.key,
        label: feature.label,
        data_sent: feature.data_sent,
        providers: feature.providers,
        server_default: server_default,
        conflict_effect: if(view.status == :arm_conflict, do: Map.get(feature, :conflict_effect)),
        experiment_notices: if(row, do: [], else: server_default.experiment_notices)
      },
      view
    )
  end

  # With no saved choice an arm or promoted default naming ANOTHER provider
  # is followed (context_summary.ex env_effective_config/2, synthesis.ex
  # call_provider/5): that provider's default endpoint, so an
  # OpenAI-compatible arm goes to OLLAMA_BASE_URL. Only when the server
  # default itself runs: with it off the feature makes no call at all.
  defp experiment_notices(_feature, _default, true = _hosted), do: []

  defp experiment_notices(%{experiment_surface: surface} = feature, default, _hosted)
       when is_binary(surface) do
    case default do
      %{provider: provider} when provider in ["anthropic", "openai", "openai_compatible"] ->
        effective = ModelResolver.provider_atom(provider)

        surface
        |> Platform.Experiments.Surfaces.named_providers(surface)
        |> Enum.map(&SharedConfig.parse_provider/1)
        |> Enum.reject(&(&1 in [effective, :none]))
        |> Enum.uniq()
        |> Enum.map(
          &("An experiment also sends some of this to " <> arm_recipient(feature, &1) <> ".")
        )

      _ ->
        []
    end
  end

  defp experiment_notices(_feature, _default, _hosted), do: []

  defp arm_recipient(feature, :anthropic),
    do: Destination.recipient(feature.key, %{"provider" => "anthropic"})

  defp arm_recipient(feature, :openai),
    do: Destination.recipient(feature.key, %{"provider" => "openai"})

  defp arm_recipient(feature, :ollama) do
    Destination.recipient(feature.key, %{
      "provider" => "openai_compatible",
      "base_url" => System.get_env("OLLAMA_BASE_URL")
    }) || "the server named by OLLAMA_BASE_URL"
  end

  # What the feature runs on with NO saved row (the "Use server default"
  # confirm names it), read from the env-only readers so a saved row never
  # shows up as its own server default (stage 2).
  defp server_default(_feature, nil, view),
    do: Map.take(view, [:provider, :model, :base_url, :source, :status])

  defp server_default(feature, _row, _view),
    do: feature |> env_view() |> Map.take([:provider, :model, :base_url, :source, :status])

  defp row_view(feature, row) do
    status =
      cond do
        row.provider == "off" -> :off
        not ModelResolver.usable?(feature.key) -> :needs_key
        true -> :active
      end

    status = arm_status(feature, row.provider, status)

    %{
      provider: row.provider,
      model: model_or_default(feature.key, row.provider, row.model),
      base_url: row.base_url,
      source: :settings,
      status: assignee_status(feature, status),
      credential_id: row.credential_id,
      credential_slug: row.credential_slug,
      credential_name: row.credential_name,
      verified_at: row.verified_at
    }
  end

  # A saved choice wins over an experiment payload, and a payload naming a
  # DIFFERENT provider stops the call (`:arm_provider_conflict`, stage 2),
  # so such a feature is never reported `:active` (Moore, stage 3). Only a
  # saved row can conflict: with no row the arm's provider is simply used.
  defp arm_status(%{experiment_surface: surface}, provider, :active) when is_binary(surface) do
    row_atom = ModelResolver.provider_atom(provider)

    conflict? =
      surface
      |> Platform.Experiments.Surfaces.named_providers(surface)
      |> Enum.any?(&(SharedConfig.parse_provider(&1) != row_atom))

    if conflict?, do: :arm_conflict, else: :active
  end

  defp arm_status(_feature, _provider, status), do: status

  # The server default, exactly as the feature reads it with no row.
  defp env_view(feature) do
    cfg = env_config(feature)
    provider = env_provider(feature, cfg.provider)

    {source, status} =
      cond do
        provider == nil ->
          {:none, :off}

        provider == "openai_compatible" ->
          {:environment, :active}

        env_key?(cfg.api_key_env) ->
          {:environment, :active}

        feature.vault_fallback? and platform_key?(fallback_slug(feature, provider)) ->
          {:shared_vault_key, :active}

        true ->
          {:environment, :needs_key}
      end

    %{
      provider: provider,
      model: if(provider, do: model_or_default(feature.key, provider, cfg.model)),
      base_url: if(provider == "openai_compatible", do: present(cfg.base_url)),
      source: source,
      status: assignee_status(feature, status),
      credential_id: nil,
      credential_slug: nil,
      credential_name: nil,
      verified_at: nil
    }
  end

  @doc false
  # The env/YAML config of `feature` as `%{provider, model, base_url,
  # api_key_env}` with an atom provider. Public for tests and stage 2.
  @spec env_config(map()) :: map()
  def env_config(%{env: {:app_env, key}}),
    do: SharedConfig.read(key, @env_defaults) |> Map.take(Map.keys(@env_defaults))

  def env_config(%{env: {:meetings_config, :summary}}) do
    # The env-only reader: `summary/0` now lays the saved row over it, and
    # this is the "server default" (task 01a2b8da stage 2).
    Platform.Meetings.Config.summary_from_env()
    |> Map.take(Map.keys(@env_defaults))
    |> Map.update(:provider, :none, &SharedConfig.parse_provider/1)
    |> then(&Map.merge(@env_defaults, &1))
  end

  def env_config(%{env: {:app_env_map, key}}) do
    injected =
      case Application.fetch_env(:platform, key) do
        {:ok, map} when is_map(map) -> Map.take(map, Map.keys(@env_defaults))
        _ -> %{}
      end

    @env_defaults
    |> Map.merge(injected)
    |> Map.update!(:provider, &SharedConfig.parse_provider/1)
  end

  # Design evaluator accepts only :openai (evaluator.ex status/0).
  defp env_provider(%{key: "design_evaluator"}, :openai), do: "openai"
  defp env_provider(%{key: "design_evaluator"}, _other), do: nil
  defp env_provider(_feature, :anthropic), do: "anthropic"
  defp env_provider(_feature, :openai), do: "openai"
  defp env_provider(_feature, :ollama), do: "openai_compatible"
  defp env_provider(_feature, _other), do: nil

  # The evaluator's env path falls back to "openai" whatever its provider.
  defp fallback_slug(%{key: "design_evaluator"}, _provider), do: "openai"
  defp fallback_slug(_feature, provider), do: provider

  defp env_key?(name) when is_binary(name) and name != "" do
    case System.get_env(name) do
      nil -> false
      value -> String.trim(value) != ""
    end
  end

  defp env_key?(_name), do: false

  # Existence of the platform Vault slug the env path falls back to. No
  # decrypt: only the id is selected.
  defp platform_key?(slug) do
    from(c in Credential, where: c.slug == ^slug and c.scope_type == "platform", select: c.id)
    |> Repo.exists?()
  end

  defp assignee_status(%{key: "meetings_intent"}, status) when status in [:active, :needs_key] do
    if Platform.Roles.assignee_for("meetings.intent_classify"), do: status, else: :no_assignee
  end

  defp assignee_status(_feature, status), do: status

  defp model_or_default(_key, "off", _model), do: nil

  defp model_or_default(key, provider, model),
    do: present(model) || Features.default_model(key, provider)

  # ── Verify ─────────────────────────────────────────────────────────

  @doc """
  The Test button. Validates `attrs` as `put/4` would, grants the feature's
  principal on the chosen credential (so the first test of a new key is not
  refused), makes ONE call through the feature's real adapter with the
  feature's own request settings (`Features.request_opts/2`; a reply with
  no text fails as `:empty_reply`), then revokes that grant again unless
  the saved row already uses the credential, whether the call passed or
  failed.

  `{:ok, %{token, latency_ms, at}}`, where `token` lets `put/4` save these
  exact `provider|base_url|model|credential_id` for 15 minutes, or
  `{:error, reason}`: a validation or authorization error, `:key_unreadable`,
  or an `EndpointCheck` reason atom. Never a key, never a response body.
  """
  @spec verify(term(), String.t(), map()) ::
          {:ok, %{token: String.t(), latency_ms: non_neg_integer(), at: DateTime.t()}}
          | {:error, term()}
  def verify(actor, feature, attrs) do
    with :ok <- Access.authorize_install(actor),
         :ok <- not_hosted(),
         {:ok, f} <- fetch_feature(feature),
         {:ok, norm} <- normalize(f, attrs) do
      case norm.provider do
        "off" -> {:error, :provider_not_allowed}
        _ -> run_verify(actor, f, norm)
      end
    end
  end

  defp run_verify(actor, f, norm) do
    principal = Features.principal(f.key)

    result =
      with :ok <- grant_for_test(actor, norm.credential_id, principal) do
        try do
          test_call(f, norm)
        after
          # Pass or fail: a grant nothing saved uses does not outlive the test.
          unless saved_credential_id(f.key) == norm.credential_id do
            revoke_quietly(actor, norm.credential_id, principal)
          end

          Cache.bust()
        end
      end

    case result do
      {:ok, latency_ms} ->
        at = DateTime.utc_now()

        token =
          Phoenix.Token.sign(PlatformWeb.Endpoint, @verify_salt, %{
            "f" => f.key,
            "fp" => fingerprint(norm)
          })

        {:ok, %{token: token, latency_ms: latency_ms, at: at}}

      {:error, _reason} = error ->
        error
    end
  end

  defp grant_for_test(_actor, nil, _principal), do: :ok

  defp grant_for_test(actor, credential_id, principal) do
    case Shared.grant_system(actor, credential_id, principal) do
      :ok -> :ok
      {:error, :unauthorized} -> {:error, :unauthorized}
      {:error, _} -> {:error, {:invalid, %{credential_id: "Choose a key from Vault."}}}
    end
  end

  defp revoke_quietly(_actor, nil, _principal), do: :ok

  defp revoke_quietly(actor, credential_id, principal) do
    _ = Shared.revoke_system_grant(actor, credential_id, principal)
    :ok
  end

  defp test_call(f, norm) do
    with {:ok, credentials} <- test_credentials(f.key, norm) do
      adapter = adapter_for(f, ModelResolver.provider_atom(norm.provider))
      messages = [%{role: "user", content: "Reply with the word ok."}]

      provider_atom = ModelResolver.provider_atom(norm.provider)

      # The feature's OWN request settings (`Features.request_opts/2`, the
      # one definition its real call uses too), with the provider under
      # test: the Test exercises what the feature really sends (Moore,
      # stage 2). Temperature is dropped by the Anthropic adapter for
      # models outside its sampling allowlist, as on the real call.
      feature_opts =
        Features.request_opts(
          f.key,
          Map.put(Features.env_config(f.key), :provider, provider_atom)
        )

      opts =
        ([
           model: present(norm.model) || Features.default_model(f.key, norm.provider),
           base_url: if(norm.provider == "openai_compatible", do: norm.base_url)
         ] ++ feature_opts ++ [receive_timeout: @test_timeout_ms])
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      started = System.monotonic_time(:millisecond)

      result =
        try do
          adapter.chat(credentials, messages, opts)
        rescue
          _ -> {:error, :raised}
        catch
          _, _ -> {:error, :raised}
        end

      case result do
        {:ok, reply} ->
          if reply_text?(reply),
            do: {:ok, System.monotonic_time(:millisecond) - started},
            else: {:error, :empty_reply}

        {:error, reason} ->
          {:error, classify(reason)}

        _ ->
          {:error, :not_openai}
      end
    end
  end

  # A test answered with no text is a failed test (Moore, stage 2): the
  # feature would get nothing either.
  defp reply_text?(%{content: content}) when is_binary(content), do: String.trim(content) != ""

  defp reply_text?(%{content: [_ | _] = blocks}) do
    Enum.any?(blocks, fn
      %{"text" => t} when is_binary(t) -> String.trim(t) != ""
      %{text: t} when is_binary(t) -> String.trim(t) != ""
      _ -> false
    end)
  end

  defp reply_text?(_reply), do: false

  defp test_credentials(_key, %{credential_id: nil}), do: {:ok, %{}}

  defp test_credentials(key, %{credential_slug: slug}) do
    case ModelResolver.read_key(key, slug) do
      %{api_key: _} = credentials -> {:ok, credentials}
      {:error, _} -> {:error, :key_unreadable}
    end
  end

  # The feature's own adapter seam (its tests' replacement module) wins,
  # exactly as it does on the feature's real path.
  defp adapter_for(%{adapter_seam: seam}, provider_atom)
       when is_atom(seam) and not is_nil(seam) do
    case Application.get_env(:platform, seam) do
      module when is_atom(module) and not is_nil(module) -> module
      _ -> builtin_adapter(provider_atom)
    end
  end

  defp adapter_for(_feature, provider_atom), do: builtin_adapter(provider_atom)

  defp builtin_adapter(:anthropic), do: Platform.Agents.Providers.Anthropic
  defp builtin_adapter(:openai), do: Platform.Agents.Providers.OpenAI
  defp builtin_adapter(:ollama), do: Platform.Agents.Providers.Ollama

  # Adapter errors -> EndpointCheck's closed reasons. Bodies are dropped.
  defp classify({:auth_error, _status, _body}), do: :unauthorized
  defp classify({:rate_limited, _retry, _body}), do: {:status, 429}
  defp classify({tag, 404, _body}) when tag in [:api_error, :http_error], do: :not_found

  defp classify({tag, status, _body})
       when tag in [:api_error, :http_error] and status in [401, 403],
       do: :unauthorized

  defp classify({tag, status, _body})
       when tag in [:api_error, :http_error] and is_integer(status) and status > 0,
       do: {:status, status}

  defp classify({:request_failed, inner}), do: classify(inner)
  defp classify(:missing_credentials), do: :unauthorized
  defp classify(%{reason: :econnrefused}), do: :refused
  defp classify(%{reason: :timeout}), do: :timeout
  defp classify(%{reason: :nxdomain}), do: :unresolved
  defp classify(:econnrefused), do: :refused
  defp classify(:timeout), do: :timeout
  defp classify(:nxdomain), do: :unresolved
  defp classify(_other), do: :unreachable

  @doc """
  The fixed sentence for a failed test or save: `EndpointCheck.reason_text/1`
  for endpoint reasons, fixed copy for this context's own. Nothing the
  endpoint or the person sent is ever in it.
  """
  @spec reason_text(term()) :: String.t()
  def reason_text(:key_unreadable),
    do: "Burrow couldn't read that key from Vault for this feature. Choose the key again."

  def reason_text(:verify_required),
    do: "Test these settings before saving."

  def reason_text(:destination_not_confirmed),
    do: "Confirm where the data will be sent before saving."

  def reason_text(:hosted_unavailable),
    do:
      "Hosted installs can't send messages to a provider you choose until Burrow's privacy policy covers it."

  def reason_text(:unauthorized), do: "Only an install admin can change model settings."
  def reason_text(:provider_not_allowed), do: "That provider isn't available for this feature."
  def reason_text(:unknown_feature), do: "That feature isn't on this page."

  def reason_text(:choice_changed),
    do: "The setting changed while the request was starting. Nothing was sent; try again."

  def reason_text(:not_configured),
    do: "This feature has no usable key. Choose a key from Vault and test again."

  def reason_text(:arm_provider_conflict),
    do:
      "An experiment or promoted default names a different provider, so this feature made no call."

  def reason_text(:empty_reply),
    do: "The endpoint answered the test request with no text. Check the model ID."

  def reason_text(reason)
      when reason in [
             :refused,
             :timeout,
             :unresolved,
             :unreachable,
             :unauthorized,
             :not_found,
             :not_openai
           ],
      do: EndpointCheck.reason_text(reason)

  def reason_text({:status, status} = reason) when is_integer(status),
    do: EndpointCheck.reason_text(reason)

  def reason_text(_reason), do: "Something went wrong. Nothing was saved."

  # ── Write ──────────────────────────────────────────────────────────

  @doc """
  Save `feature`'s provider. `attrs` (string keys): `"provider"`,
  `"model"`, `"base_url"`, `"credential_id"`, and for every provider but
  `"off"` the `"verify_token"` from `verify/3`.
  `confirmed_destination` must equal `Destination.recipient(feature,
  attrs)` (`"off"` for Off).

  One transaction: upsert the row, grant the feature's principal on the new
  credential (a refused grant rolls everything back), revoke it on the
  previous one, insert the audit event. The audit broadcast follows the
  commit. `{:ok, entry}` (the `list/1` entry) or `{:error, reason}`.
  """
  @spec put(term(), String.t(), map(), term()) :: {:ok, map()} | {:error, term()}
  def put(actor, feature, attrs, confirmed_destination) do
    with :ok <- Access.authorize_install(actor),
         :ok <- not_hosted(),
         {:ok, f} <- fetch_feature(feature),
         {:ok, norm} <- normalize(f, attrs),
         :ok <- confirm_destination(f.key, norm, confirmed_destination),
         {:ok, verified} <- check_verified(f.key, norm, attrs) do
      write(actor, f, norm, verified)
    end
  end

  defp write(actor, f, norm, verified) do
    {previous, old} =
      case current_row(f.key) do
        nil -> {nil, snapshot_env(f)}
        {setting, slug} -> {setting, snapshot_row(setting, slug)}
      end

    principal = Features.principal(f.key)

    multi =
      Multi.new()
      |> Multi.run(:row, fn repo, _ ->
        (previous || %Setting{feature: f.key})
        |> Setting.changeset(%{
          feature: f.key,
          provider: norm.provider,
          model: norm.model,
          base_url: norm.base_url,
          credential_id: norm.credential_id,
          verified_at: verified && verified.at,
          verified_fingerprint: verified && verified.fingerprint,
          updated_by_id: actor_id(actor)
        })
        |> repo.insert_or_update()
      end)
      |> Multi.run(:grant, fn _repo, _ ->
        case norm.credential_id do
          nil ->
            {:ok, :none}

          id ->
            case Shared.grant_system(actor, id, principal) do
              :ok -> {:ok, :granted}
              {:error, reason} -> {:error, reason}
            end
        end
      end)
      |> Multi.run(:revoke_previous, fn _repo, _ ->
        case previous do
          %{credential_id: old_id} when is_binary(old_id) and old_id != norm.credential_id ->
            case Shared.revoke_system_grant(actor, old_id, principal) do
              :ok -> {:ok, :revoked}
              {:error, :not_found} -> {:ok, :gone}
              {:error, reason} -> {:error, reason}
            end

          _ ->
            {:ok, :none}
        end
      end)
      |> Multi.insert(
        :audit,
        audit_changeset(actor, "platform.models.setting_changed", "update", f.key, old, %{
          "provider" => norm.provider,
          "model" => norm.model,
          "base_url" => norm.base_url,
          "credential_slug" => norm.credential_slug,
          "source" => "settings"
        })
      )

    case Repo.transaction(multi) do
      {:ok, %{audit: event}} ->
        after_write(event)
        {:ok, entry(f, false)}

      {:error, :grant, _reason, _} ->
        {:error, {:invalid, %{credential_id: "Choose a key from Vault."}}}

      {:error, :row, %Ecto.Changeset{}, _} ->
        {:error, {:invalid, %{provider: "That setting couldn't be saved."}}}

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  @doc """
  "Use server default": delete `feature`'s row, revoke its principal's grant
  on the row's credential, and audit. `{:ok, entry}`; a feature with no row
  is `{:ok, entry}` with nothing written.
  """
  @spec clear(term(), String.t()) :: {:ok, map()} | {:error, term()}
  def clear(actor, feature) do
    with :ok <- Access.authorize_install(actor),
         :ok <- not_hosted(),
         {:ok, f} <- fetch_feature(feature) do
      case current_row(f.key) do
        nil -> {:ok, entry(f, false)}
        {previous, slug} -> do_clear(actor, f, previous, slug)
      end
    end
  end

  defp do_clear(actor, f, previous, slug) do
    principal = Features.principal(f.key)
    old = snapshot_row(previous, slug)

    multi =
      Multi.new()
      |> Multi.delete(:row, previous)
      |> Multi.run(:revoke, fn _repo, _ ->
        case previous.credential_id do
          nil ->
            {:ok, :none}

          id ->
            case Shared.revoke_system_grant(actor, id, principal) do
              :ok -> {:ok, :revoked}
              {:error, :not_found} -> {:ok, :gone}
              {:error, reason} -> {:error, reason}
            end
        end
      end)
      |> Multi.run(:audit, fn repo, _ ->
        # The server default as it reads once the row is gone.
        repo.insert(
          audit_changeset(
            actor,
            "platform.models.setting_cleared",
            "delete",
            f.key,
            old,
            snapshot_env(f)
          )
        )
      end)

    case Repo.transaction(multi) do
      {:ok, %{audit: event}} ->
        after_write(event)
        {:ok, entry(f, false)}

      {:error, _step, reason, _} ->
        {:error, reason}
    end
  end

  @doc """
  Close or Cancel on the edit surface: revoke every grant the feature's
  principal holds on a credential the saved row does not use (one a
  `verify/3` made and nothing saved). `:ok`.
  """
  @spec cancel_edit(term(), String.t()) :: :ok | {:error, term()}
  def cancel_edit(actor, feature) do
    with :ok <- Access.authorize_install(actor),
         :ok <- not_hosted(),
         {:ok, f} <- fetch_feature(feature) do
      principal = Features.principal(f.key)
      saved = saved_credential_id(f.key)

      f.key
      |> granted_credential_ids()
      |> Enum.reject(&(&1 == saved))
      |> Enum.each(&revoke_quietly(actor, &1, principal))

      Cache.bust()
      :ok
    end
  end

  defp after_write(event) do
    Audit.broadcast_committed(event)
    Cache.bust()
    Platform.Meetings.Readiness.Cache.clear()
    :ok
  end

  # ── Validation ─────────────────────────────────────────────────────

  defp fetch_feature(key) do
    case Features.get(key) do
      nil -> {:error, :unknown_feature}
      f -> {:ok, f}
    end
  end

  defp not_hosted, do: if(hosted?(), do: {:error, :hosted_unavailable}, else: :ok)

  defp normalize(f, attrs) when is_map(attrs) do
    provider = str(attrs, "provider")

    if Features.provider_allowed?(f.key, provider) do
      normalize_provider(provider, attrs)
    else
      {:error, :provider_not_allowed}
    end
  end

  defp normalize(_f, _attrs), do: {:error, :provider_not_allowed}

  defp normalize_provider("off", _attrs) do
    {:ok, %{provider: "off", model: nil, base_url: nil, credential_id: nil, credential_slug: nil}}
  end

  defp normalize_provider(provider, attrs) when provider in ["anthropic", "openai"] do
    model = str(attrs, "model")
    base_url = str(attrs, "base_url")

    errors =
      %{}
      |> add_error(:model, model != nil and not EndpointCheck.valid_model_id?(model), model_msg())
      |> add_error(
        :base_url,
        base_url != nil,
        "#{provider_name(provider)} uses its own address; leave Endpoint empty."
      )

    {cred, errors} = credential(attrs, errors, required: true)
    finish(errors, provider, model, nil, cred)
  end

  defp normalize_provider("openai_compatible", attrs) do
    model = str(attrs, "model")
    base_url = str(attrs, "base_url")

    errors =
      %{}
      |> add_error(:model, model == nil, "Enter the model id.")
      |> add_error(:model, model != nil and not EndpointCheck.valid_model_id?(model), model_msg())
      |> put_message(:base_url, base_url_message(base_url))

    {cred, errors} = credential(attrs, errors, required: false)
    finish(errors, "openai_compatible", model, base_url, cred)
  end

  defp finish(errors, provider, model, base_url, cred) when errors == %{} do
    {:ok,
     %{
       provider: provider,
       model: model,
       base_url: base_url,
       credential_id: cred && cred.id,
       credential_slug: cred && cred.slug
     }}
  end

  defp finish(errors, _provider, _model, _base_url, _cred), do: {:error, {:invalid, errors}}

  defp base_url_message(nil), do: "Enter the endpoint's base URL."

  defp base_url_message(url) do
    case EndpointCheck.base_url_message(url) do
      nil ->
        case URI.parse(url) do
          %URI{query: nil, fragment: nil} ->
            if String.contains?(url, ["?", "#"]), do: query_msg(), else: nil

          _ ->
            query_msg()
        end

      message ->
        message
    end
  end

  defp query_msg,
    do: "Remove the ? or # part. The endpoint address can't carry a query string or fragment."

  defp model_msg, do: "A model id is one word: letters, digits and . _ : / @ -"

  defp credential(attrs, errors, opts) do
    case str(attrs, "credential_id") do
      nil ->
        if opts[:required],
          do: {nil, Map.put_new(errors, :credential_id, "Choose a key from Vault.")},
          else: {nil, errors}

      id ->
        case shared_credential(id) do
          nil -> {nil, Map.put_new(errors, :credential_id, "Choose a key from Vault.")}
          cred -> {cred, errors}
        end
    end
  end

  # id and slug only: no value is loaded.
  defp shared_credential(id) do
    case Platform.UUID.cast(id) do
      {:ok, uuid} ->
        from(c in Credential,
          where: c.id == ^uuid and c.scope_type == "shared",
          select: %{id: c.id, slug: c.slug}
        )
        |> Repo.one()

      :error ->
        nil
    end
  end

  defp confirm_destination(feature, norm, confirmed) do
    expected =
      Destination.recipient(feature, %{"provider" => norm.provider, "base_url" => norm.base_url})

    if is_binary(expected) and is_binary(confirmed) and confirmed == expected,
      do: :ok,
      else: {:error, :destination_not_confirmed}
  end

  defp check_verified(_feature, %{provider: "off"}, _attrs), do: {:ok, nil}

  defp check_verified(feature, norm, attrs) do
    with token when is_binary(token) <- str(attrs, "verify_token"),
         {:ok, %{"f" => ^feature, "fp" => fp}} <-
           Phoenix.Token.verify(PlatformWeb.Endpoint, @verify_salt, token,
             max_age: @verify_max_age_s
           ),
         true <- fp == fingerprint(norm) do
      {:ok, %{at: DateTime.utc_now(), fingerprint: fp}}
    else
      _ -> {:error, :verify_required}
    end
  end

  @doc false
  # sha256 of provider|base_url|model|credential_id. No key material.
  @spec fingerprint(map()) :: String.t()
  def fingerprint(%{
        provider: provider,
        base_url: base_url,
        model: model,
        credential_id: credential_id
      }) do
    :sha256
    |> :crypto.hash("#{provider}|#{base_url}|#{model}|#{credential_id}")
    |> Base.encode16(case: :lower)
  end

  # ── Helpers ────────────────────────────────────────────────────────

  # The saved row and its credential's slug, read directly (not through the
  # resolver's cache or its hosted gate): `{setting, slug}` or nil.
  defp current_row(feature) do
    case Repo.one(from(s in Setting, where: s.feature == ^feature)) do
      nil ->
        nil

      setting ->
        slug =
          if setting.credential_id,
            do:
              Repo.one(
                from(c in Credential, where: c.id == ^setting.credential_id, select: c.slug)
              )

        {setting, slug}
    end
  end

  defp saved_credential_id(feature) do
    from(s in Setting, where: s.feature == ^feature, select: s.credential_id) |> Repo.one()
  end

  defp granted_credential_ids(feature) do
    case Map.fetch(Platform.Vault.system_principals(), Features.principal(feature)) do
      {:ok, grantee_id} ->
        from(g in AccessGrant,
          where: g.grantee_type == "system" and g.grantee_id == ^grantee_id,
          select: g.credential_id
        )
        |> Repo.all()

      :error ->
        []
    end
  end

  defp snapshot_row(row, slug) do
    %{
      "provider" => row.provider,
      "model" => row.model,
      "base_url" => row.base_url,
      "credential_slug" => slug,
      "source" => "settings"
    }
  end

  defp snapshot_env(f) do
    view = env_view(f)

    %{
      "provider" => view.provider,
      "model" => view.model,
      "base_url" => view.base_url,
      "credential_slug" => nil,
      "source" => Atom.to_string(view.source)
    }
  end

  defp audit_changeset(actor, event_type, action, feature, old, new) do
    Event.changeset(%Event{}, %{
      event_type: event_type,
      actor_type: "user",
      actor_id: actor_id(actor),
      action: action,
      resource_type: "install_model_setting",
      resource_id: feature,
      metadata: %{"feature" => feature, "old" => old, "new" => new}
    })
  end

  defp actor_id(%{id: id}), do: id
  defp actor_id(%{user: %{id: id}}), do: id
  defp actor_id(_actor), do: nil

  defp provider_name("anthropic"), do: "Anthropic"
  defp provider_name("openai"), do: "OpenAI"

  defp add_error(errors, field, true, message), do: Map.put_new(errors, field, message)
  defp add_error(errors, _field, _false, _message), do: errors

  defp put_message(errors, _field, nil), do: errors
  defp put_message(errors, field, message), do: Map.put_new(errors, field, message)

  @attr_atoms %{
    "provider" => :provider,
    "model" => :model,
    "base_url" => :base_url,
    "credential_id" => :credential_id,
    "verify_token" => :verify_token
  }

  defp str(attrs, key) do
    value = Map.get(attrs, key, Map.get(attrs, Map.fetch!(@attr_atoms, key)))

    case value do
      v when is_binary(v) -> if String.trim(v) == "", do: nil, else: String.trim(v)
      _ -> nil
    end
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present(_value), do: nil
end
