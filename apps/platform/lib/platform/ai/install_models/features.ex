defmodule Platform.AI.InstallModels.Features do
  @moduledoc """
  The static registry of install-level AI features an admin can point at a
  provider on /admin/models (task 01a2b8da stage 1).

  Each entry carries:

    * `key` - the feature key, also the `install_model_settings.feature`
      value and the suffix of its vault principal `"install_models.<key>"`;
    * `label` - the name shown on the page;
    * `data_sent` - what the feature sends to a provider, as a lowercase
      phrase that reads after "Send ..." and before "will be sent to ...";
    * `providers` - the provider strings the page may offer (`"off"` is
      always one of them);
    * `default_models` - the model used when an admin leaves Model blank,
      per provider (no entry means the adapter's own API-key default,
      resolved by `default_model/2` so it is never nil for a vendor);
    * `env` - where the server default (the env/YAML value) is read from,
      used by `Platform.AI.InstallModels.list/1` when no row is saved;
    * `vault_fallback?` - whether the env path falls back to the platform
      Vault slug (`"anthropic"` / `"openai"`) when its env key is unset.
      This is the server default's own behaviour, kept unchanged; it never
      applies to a saved row;
    * `scope_note` - optional; a sentence `Destination.disclosure/2` adds
      to say which data a switch-on reaches (file cards: new uploads only);
    * `experiment_surface` - optional; the experiment surface (key and
      target) whose payloads may name a provider. A saved choice wins over
      such a payload, and one naming a DIFFERENT provider stops the call
      (`:arm_provider_conflict`), so `list/1` reports `:arm_conflict`;
    * `conflict_effect` - with `experiment_surface`, the sentence the page
      shows for that conflict;
    * `adapter_seam` - the app-env key a feature's tests already use to
      replace its provider adapter, honoured by the Test button so it goes
      through the same adapter the feature does.

  ## Excluded, on purpose

  `excluded/0` lists every other LLM caller and the reason it is not on the
  page; stage 4's registry-completeness guard checks the codebase against
  `all/0` plus this list. Dependency inference is excluded from the editable
  list but surfaced read-only through `read_only_notices/0`.
  """

  @anthropic_host "Anthropic (api.anthropic.com)"

  @features [
    %{
      key: "composer_suggest",
      label: "Composer suggestions",
      data_sent: "the recent messages in a channel",
      providers: ~w(off anthropic openai openai_compatible),
      default_models: %{"anthropic" => "claude-haiku-5-5"},
      env: {:app_env, :chat_composer_suggest},
      vault_fallback?: false,
      adapter_seam: :chat_composer_suggest_provider
    },
    %{
      key: "meetings_intent",
      label: "Meeting intent",
      data_sent: "meeting transcript lines",
      providers: ~w(off anthropic openai openai_compatible),
      default_models: %{},
      env: {:app_env, :meetings_intent_model},
      vault_fallback?: true,
      adapter_seam: :meetings_intent_provider
    },
    %{
      key: "design_evaluator",
      label: "Design evaluator",
      data_sent: "published prototype content",
      providers: ~w(off openai),
      default_models: %{},
      env: {:app_env, :design_evaluator_model},
      vault_fallback?: true,
      adapter_seam: :design_evaluator_provider
    },
    %{
      key: "chat_context_summary",
      label: "Message context summaries",
      data_sent: "the messages before an agent's reply",
      providers: ~w(off anthropic openai openai_compatible),
      default_models: %{},
      env: {:app_env, :chat_context_summary},
      vault_fallback?: true,
      adapter_seam: nil,
      experiment_surface: "chat.context_summary",
      conflict_effect:
        "Message context summaries make no calls while an experiment or promoted default names a different provider. Stop the experiment or revert the default."
    },
    %{
      key: "meetings_summary",
      label: "Meeting summaries",
      data_sent:
        "meeting transcripts, and each tenant organisation's name and identity notes for the organisation summary",
      providers: ~w(off anthropic openai openai_compatible),
      default_models: %{},
      env: {:meetings_config, :summary},
      vault_fallback?: true,
      adapter_seam: nil,
      # Only the meeting brief synthesis pass reads this surface; the
      # summarizer itself takes no experiment payload.
      experiment_surface: "meetings.brief_synthesis",
      conflict_effect:
        "Meeting brief synthesis makes no calls while an experiment or promoted default names a different provider. Meeting summaries still run. Stop the experiment or revert the default."
    },
    %{
      key: "file_cards",
      label: "File catalog cards",
      data_sent: "the contents of uploaded files",
      # Switching on catalogs only files whose ingest finishes afterwards:
      # Platform.Files.CatalogEmitter attaches to
      # [:platform, :files, :ingested, :stop] (catalog_emitter.ex:86, :145)
      # and catalogs that one file (:257). Files already ingested are
      # reached only by the operator-run `mix platform.backfill_file_cards
      # --write` (backfill_file_cards.ex:14, :22; card_backfill.ex:36, :100,
      # dry run by default). Nothing starts that backfill automatically.
      scope_note:
        "New uploads only: files already uploaded are sent only if a server operator runs the file-card backfill.",
      providers: ~w(off anthropic openai openai_compatible),
      default_models: %{},
      env: {:app_env_map, :file_cards},
      vault_fallback?: true,
      adapter_seam: nil
    }
  ]

  @keys Enum.map(@features, & &1.key)

  @excluded [
    %{
      key: "stack_dependency_inference",
      where: "lib/platform/tasks/stacks/dep_inference/anthropic_adapter.ex",
      reason:
        "Its adapter behaviour is Anthropic-only: there is no provider choice to make. Shown read-only (read_only_notices/0)."
    },
    %{
      key: "agent_assignee_toolless_chat",
      where:
        "mail/classifier.ex, mail/drafter.ex, feedback/classifier.ex, experiments/labeler.ex, ux/friction_watch.ex, security/llm_enrichment.ex; apps/social social/composer.ex, social/weekly_note_sweep.ex",
      reason: "These run on the assigned agent's own credentials, not an install-level model."
    },
    %{
      key: "operator_eval_tools",
      where:
        "lib/mix/tasks/platform.intent_eval.prelabel.ex, meetings/intent_eval/harness.ex, meetings/open_question_pilot/runner.ex",
      reason:
        "Offline evaluation tools a server operator runs by hand against a named agent's own endpoint; no feature of the running install uses them."
    },
    %{
      key: "speech_to_text",
      where: "config/runtime.exs MEETINGS_STT_*",
      reason: "Speech-to-text is not a chat model; it has its own settings."
    },
    %{
      key: "starter_anthropic_key",
      where: "config/runtime.exs STARTER_ANTHROPIC_API_KEY",
      reason: "The starter allowance for new agents, not a feature's model."
    },
    %{
      key: "anthropic_api_key",
      where: "config/runtime.exs :anthropic_api_key",
      reason: "The platform's shared Anthropic key, not a per-feature choice."
    },
    %{
      key: "proof_runner_auth",
      where: "config/runtime.exs proof runner auth env",
      reason: "Credentials for the proof runner's own agent, not a feature's model."
    },
    %{
      key: "memory_service",
      where: "config/runtime.exs MEMORY_SERVICE_API_KEY",
      reason: "The memory service's own key, not a chat model."
    },
    %{
      key: "agent_providers",
      where: "lib/platform_web/live/connect_ai_live.ex",
      reason: "Agents' own providers are chosen on Connect your AI, per agent."
    }
  ]

  @read_only_notices [
    %{
      key: "stack_dependency_inference",
      label: "Stack dependency inference",
      data_sent: "the titles and descriptions of the tasks in a stack",
      recipient: @anthropic_host,
      notice:
        "Stack dependency inference sends the titles and descriptions of the tasks in a stack to #{@anthropic_host}. It has no provider choice."
    }
  ]

  @doc "Every editable feature, in page order."
  @spec all() :: [map()]
  def all, do: @features

  @doc "Every editable feature key, in page order."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "The feature for `key`, or nil."
  @spec get(term()) :: map() | nil
  def get(key) when is_binary(key), do: Enum.find(@features, &(&1.key == key))
  def get(_key), do: nil

  @doc "True when `key` is an editable feature."
  @spec known?(term()) :: boolean()
  def known?(key), do: key in @keys

  @doc "The vault system principal name for `key`: `\"install_models.<key>\"`."
  @spec principal(String.t()) :: String.t()
  def principal(key) when key in @keys, do: "install_models." <> key

  @doc "True when `provider` (a string) may be chosen for `key`."
  @spec provider_allowed?(String.t(), term()) :: boolean()
  def provider_allowed?(key, provider) do
    case get(key) do
      nil -> false
      feature -> provider in feature.providers
    end
  end

  @doc "The model used for `provider` when Model is left blank, or nil."
  @spec default_model(String.t(), term()) :: String.t() | nil
  def default_model(key, provider) do
    case get(key) do
      nil ->
        nil

      feature ->
        Map.get(feature.default_models, to_string(provider)) || provider_default(provider)
    end
  end

  # The adapter's own default (its API-key one: a saved choice reads a
  # shared vault key) when the feature names none. Resolving it HERE, the
  # one place both `ModelResolver.override/1` and the Test button read, is
  # what keeps a blank Model from reaching a real call as an explicit
  # `"model": null` while the Test ran on the adapter's default (task
  # 01a2b8da stage 5). An OpenAI-compatible choice always names its model.
  defp provider_default(provider) when provider in ["anthropic", :anthropic],
    do: Platform.Agents.Providers.Anthropic.default_model(:api_key)

  defp provider_default(provider) when provider in ["openai", :openai],
    do: Platform.Agents.Providers.OpenAI.default_model(:api_key)

  defp provider_default(_provider), do: nil

  @doc """
  The feature's env-only config, the server default with NO saved row laid
  over it (stage 2). `list/1` uses it for the "From server environment"
  fields and `verify/3` for the non-provider request settings.
  """
  @spec env_config(String.t()) :: map()
  def env_config("composer_suggest"), do: Platform.Chat.ComposerSuggest.Config.config_from_env()
  def env_config("meetings_intent"), do: Platform.Meetings.IntentModel.config_from_env()
  def env_config("design_evaluator"), do: Platform.Designer.Evaluator.config_from_env()

  def env_config("chat_context_summary"),
    do: Platform.Chat.ContextSummary.Config.summary_from_env()

  def env_config("meetings_summary"), do: Platform.Meetings.Config.summary_from_env()
  def env_config("file_cards"), do: Platform.Files.Cataloger.llm_config_from_env()

  @doc """
  The request settings a feature sends on EVERY provider call besides the
  prompt, model, base_url and timeout, defined once (Moore, stage 2): the
  feature's real call and the Test button (`InstallModels.verify/3`) both
  take them from here, so a Test exercises what the feature really sends.
  `cfg` is the feature's effective config (its `provider` decides the
  provider-specific switches).

  Temperature is passed as the features always did; the Anthropic adapter
  drops it for models outside its sampling allowlist (Claude 5 included).
  """
  @spec request_opts(String.t(), map()) :: keyword()
  def request_opts("composer_suggest", cfg) do
    [max_tokens: cfg.max_tokens, temperature: cfg.temperature] ++
      if(cfg.provider == :anthropic, do: [think: false], else: [])
  end

  def request_opts("meetings_intent", _cfg), do: [temperature: 0.0, max_tokens: 1024]
  def request_opts("design_evaluator", _cfg), do: [temperature: 0.0, max_tokens: 600]

  def request_opts(key, cfg)
      when key in ["chat_context_summary", "meetings_summary", "file_cards"],
      do: [max_tokens: cfg.max_tokens, temperature: cfg.temperature]

  @doc "LLM callers deliberately left off the page, each with its reason."
  @spec excluded() :: [map()]
  def excluded, do: @excluded

  @doc """
  Features that send data to a provider but offer no choice, for one line
  each on the page: `%{key, label, data_sent, recipient, notice}`.
  """
  @spec read_only_notices() :: [map()]
  def read_only_notices, do: @read_only_notices
end
