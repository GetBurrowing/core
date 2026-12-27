defmodule Platform.Chat.ComposerSuggest.Config do
  @moduledoc """
  Install-level settings for the composer's next-message suggestion
  (`Platform.Chat.ComposerSuggest`, task 01a2b499).

  Read from `config :platform, :chat_composer_suggest` through
  `Platform.Chat.ContextSummary.Config.read/2`, so it has the same shape as
  the chat context summary and meeting intent settings (`provider`, `model`,
  `base_url`, `api_key_env`) but is a SEPARATE app-env key: turning on
  context summaries must never start sending channel text to a provider for
  suggestions, and vice versa.

  The default provider is `:none`. With nothing configured the feature is
  off: no provider call, no suggestion, no error and no copy in the UI. The
  same holds for `:anthropic` or `:openai` without a key in
  `COMPOSER_SUGGEST_API_KEY` (see `enabled?/1`): there is deliberately no
  fallback to the platform Vault credential.
  `config/runtime.exs` sets the key from `COMPOSER_SUGGEST_PROVIDER` and its
  siblings.

  ## Model

  The suggestion is one short line on every new message in a channel, so it
  wants a small, fast model. When `model` is nil and the provider is
  `:anthropic`, `model/1` answers `#{inspect("claude-haiku-5-5")}`; every
  other provider falls back to its adapter's own default.

  `max_tokens` defaults to 256. The output is clamped to one line of 140
  characters by `ComposerSuggest.shape_output/2` either way; the headroom is
  for models that think by default (Haiku 5.5), where thinking tokens count
  toward `max_tokens` and a cap of 80 could be spent before any text. The
  call also passes `think: false` to the Anthropic adapter.

  `temperature` is sent only to models that accept it: the Anthropic adapter
  drops it for any model outside its sampling allowlist
  (`Platform.Agents.Providers.Anthropic.sampling_allowed?/1`).
  """

  alias Platform.AI.ModelResolver
  alias Platform.Chat.ContextSummary.Config, as: SharedConfig

  @default_anthropic_model "claude-haiku-5-5"

  @defaults %{
    provider: :none,
    model: nil,
    base_url: nil,
    api_key_env: nil,
    max_tokens: 256,
    temperature: 0.3,
    max_messages: 20
  }

  @feature "composer_suggest"

  @doc """
  The resolved config as a map with atom keys: the env config with the
  choice saved on /admin/models laid over it
  (`Platform.AI.ModelResolver.apply_override/2`, task 01a2b8da stage 2).
  With a saved choice the map carries `override: true`; with none it is
  exactly `config_from_env/0`.
  """
  @spec config() :: map()
  def config, do: ModelResolver.apply_override(@feature, config_from_env())

  @doc "The env-only config (the server default), ignoring any saved choice."
  @spec config_from_env() :: map()
  def config_from_env, do: SharedConfig.read(:chat_composer_suggest, @defaults)

  @doc """
  True when the feature can run: a provider other than `:none` AND, for
  `:anthropic` and `:openai`, an API key in the env var named by
  `api_key_env` (non-blank). With a choice saved on /admin/models, true
  exactly when `ModelResolver.usable?/1` is: no decrypt and no Vault
  access-log row, so the composer UI may ask on every event. There is no fallback to a platform Vault
  credential: a missing key means off. `:ollama` needs no key.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: enabled?(config())

  @doc "`enabled?/0` over a given config map."
  @spec enabled?(map()) :: boolean()
  def enabled?(%{override: true}), do: ModelResolver.usable?(@feature)
  def enabled?(%{provider: :none}), do: false
  def enabled?(%{provider: :ollama}), do: true
  def enabled?(%{provider: p} = cfg) when p in [:anthropic, :openai], do: is_binary(api_key(cfg))
  def enabled?(_cfg), do: false

  @doc """
  The API key: the value of the env var named by `api_key_env`, or nil when
  that is unset or blank. Read at call time, never stored.
  """
  @spec api_key(map()) :: String.t() | nil
  def api_key(%{api_key_env: name}) when is_binary(name) and name != "" do
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: value
    end
  end

  def api_key(_cfg), do: nil

  @doc """
  The model to request: the configured one, else the small default for
  Anthropic, else nil (the adapter's own default).
  """
  @spec model(map()) :: String.t() | nil
  def model(%{model: model}) when is_binary(model) and model != "", do: model
  def model(%{provider: :anthropic}), do: @default_anthropic_model
  def model(_cfg), do: nil
end
