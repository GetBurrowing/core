defmodule Platform.Meetings.IntentModel do
  @moduledoc """
  Which model the meeting intent classifier talks to (task 01a1e5da).

  The classifier used to take `base_url` and `model` off the
  `meetings.intent_classify` assignee only. A native agent has neither, so on
  an install without the Ollama env var every chunk raised inside the Ollama
  adapter and logged one "LLM call failed" warning. This module is the single
  place that decides the route; the classifier, the meeting top bar and
  `admin_health` all ask it rather than re-deriving the rule.

  `route/1` returns exactly one of:

    * `{:assignee, %{base_url: b, model: m}}` when
      `Platform.Agents.ModelRoute.endpoint/1` answers `{:ok, %{base_url: b,
      model: m}}` for the agent. That module holds the one endpoint rule
      (task 01a1e670); this is the path that already worked, unchanged.
    * `{:hosted, %{provider: p, module: mod, credentials: creds, model: m, base_url: b}}`
      when the assignee path is not usable and an install-level provider is
      configured under `config :platform, :meetings_intent_model`, or saved
      on /admin/models. For a saved choice `creds` is
      `{:install_model, cfg}`: the key is read only at call time, through
      `call_credentials/1`.
    * `{:error, :not_configured}` otherwise. No provider call is made.

  "Blank" means `nil`, `""` or whitespace only.

  The install-level setting is read through
  `Platform.Chat.ContextSummary.Config.read/2`, so it has the same shape as
  the chat context summary setting (`provider`, `model`, `base_url`,
  `api_key_env`), but it is a SEPARATE app-env key: turning on chat summaries
  must never start sending meeting transcripts to a provider, and vice versa.
  The default provider is `:none`; nothing is enabled implicitly.

  Credentials mirror `Platform.Chat.ContextSummary`: the env var NAMED by
  `api_key_env` wins, else the platform Vault slug (`"anthropic"` /
  `"openai"`); Ollama needs none. The starter allowance and native agents'
  own `anthropic-api-key` Vault rows are never used here.

  Test seam: `config :platform, :meetings_intent_provider, SomeModule`
  replaces the built-in adapter module on the hosted route.
  """

  alias Platform.Agents.ModelRoute
  alias Platform.AI.ModelResolver
  alias Platform.Chat.ContextSummary.Config

  @responsibility "meetings.intent_classify"

  @defaults %{provider: :none, model: nil, base_url: nil, api_key_env: nil}

  @type route ::
          {:assignee, %{base_url: String.t() | nil, model: String.t()}}
          | {:hosted,
             %{
               provider: :anthropic | :openai | :ollama,
               module: module(),
               credentials: map() | {:install_model, map()},
               model: String.t() | nil,
               base_url: String.t() | nil
             }}
          | {:error, :not_configured}

  @feature "meetings_intent"

  @doc """
  The install-level intent model setting, as a map with atom keys: the env
  config with the choice saved on /admin/models laid over it
  (`ModelResolver.apply_override/2`, task 01a2b8da stage 2; marked
  `override: true` when a choice is saved).
  """
  @spec config() :: map()
  def config, do: ModelResolver.apply_override(@feature, config_from_env())

  @doc "The env-only setting (the server default), ignoring any saved choice."
  @spec config_from_env() :: map()
  def config_from_env, do: Config.read(:meetings_intent_model, @defaults)

  @doc "Resolve the model route for the given intent classifier assignee."
  @spec route(map() | nil) :: route()
  def route(agent) do
    case ModelRoute.endpoint(agent) do
      {:ok, endpoint} -> {:assignee, endpoint}
      {:error, :no_endpoint} -> hosted_route(config())
    end
  end

  @doc """
  `:ok`, `{:off, :not_configured}` or `{:off, :no_assignee}` for the current
  `meetings.intent_classify` assignee. An unassigned responsibility is the
  deliberate off state and is kept distinct from a missing model.
  """
  @spec status() :: :ok | {:off, :not_configured} | {:off, :no_assignee}
  def status do
    case Platform.Roles.assignee_for(@responsibility) do
      nil ->
        {:off, :no_assignee}

      agent ->
        case route(agent) do
          {:error, :not_configured} -> {:off, :not_configured}
          _ -> :ok
        end
    end
  end

  defp hosted_route(%{provider: :none}), do: {:error, :not_configured}

  # A saved choice: the row's provider, model and base_url, and NO key yet.
  # The key is read only at call time (`call_credentials/1`), through the
  # feature's own principal and for this exact choice, so `status/0` and
  # the meeting top bar never decrypt. Not usable (no grant, deleted key,
  # changed fingerprint) means not configured: no call.
  defp hosted_route(%{override: true, provider: provider} = cfg)
       when provider in [:anthropic, :openai, :ollama] do
    if ModelResolver.usable?(@feature) do
      {:hosted,
       %{
         provider: provider,
         module: adapter(provider),
         credentials: {:install_model, cfg},
         model: blank_to_nil(cfg.model),
         base_url: blank_to_nil(cfg.base_url)
       }}
    else
      {:error, :not_configured}
    end
  end

  defp hosted_route(%{provider: provider} = cfg)
       when provider in [:anthropic, :openai, :ollama] do
    {:hosted,
     %{
       provider: provider,
       module: adapter(provider),
       credentials: credentials(cfg),
       model: blank_to_nil(cfg.model),
       base_url: blank_to_nil(cfg.base_url)
     }}
  end

  defp hosted_route(_), do: {:error, :not_configured}

  @doc """
  The credentials of a hosted route at call time: a saved choice's key
  through `ModelResolver.call_credentials/3` (`{:error, reason}` means make
  no call), or the env-path map the route already carries.
  """
  @spec call_credentials(map() | {:install_model, map()}) :: {:ok, map()} | {:error, atom()}
  def call_credentials({:install_model, cfg}),
    do: ModelResolver.call_credentials(@feature, cfg, fn _ -> %{} end)

  def call_credentials(credentials) when is_map(credentials), do: {:ok, credentials}

  defp adapter(provider), do: ModelResolver.adapter(provider, :meetings_intent_provider)

  # Mirrors Platform.Chat.ContextSummary.llm_credentials/1.
  defp credentials(%{provider: :anthropic, api_key_env: env}) do
    case api_key_from_env(env) do
      nil -> %{credential_slug: "anthropic"}
      key -> %{api_key: key}
    end
  end

  defp credentials(%{provider: :openai, api_key_env: env}) do
    case api_key_from_env(env) do
      nil -> %{credential_slug: "openai"}
      key -> %{api_key: key}
    end
  end

  defp credentials(%{provider: :ollama, api_key_env: env}) do
    case api_key_from_env(env) do
      nil -> %{}
      key -> %{api_key: key}
    end
  end

  defp api_key_from_env(name) when is_binary(name) do
    if present?(name), do: blank_to_nil(System.get_env(name)), else: nil
  end

  defp api_key_from_env(_), do: nil

  defp present?(value), do: ModelRoute.present?(value)

  defp blank_to_nil(value), do: if(present?(value), do: value, else: nil)
end
