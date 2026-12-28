defmodule Platform.Agents.NativeLogin do
  @moduledoc """
  How a native (install-managed) agent logs in to its model provider (task
  01a10322 stage 6).

  ## What ships: an Anthropic API key, or the owner's own Claude sign-in

  Claude Code 2.1.354 (the CLI the agent host pins) has no subscription login
  that finishes on its own. `claude auth login` prints a claude.ai authorize
  URL (claude.com up to 2.1.295) whose redirect is Anthropic's code page, then
  waits at "Paste code here if prompted >". The only other variant redirects to
  `localhost:<port>`, so it finishes only in a browser on the agent's own
  machine. (Measured on the test
  rig on 2026-10-09, again for task 01a1b365, and on 2.1.354 for task
  01a29a85; see the org journal.)

  Anthropic's Claude Code terms
  (code.claude.com/docs/en/legal-and-compliance) say developers "may not
  collect, store, or intermediate Claude.ai credentials or session tokens",
  and that sign-in must complete through Anthropic's own flow. Task 01a1b365
  replaces task 01a17b10's "no Burrow surface accepts a Claude login code"
  with this narrower rule, for an owner logging in THEIR OWN agent on the
  same install:

    * sign-in itself happens on Anthropic's page, in the owner's browser. The
      URL comes from the agent's own, unmodified `claude auth login` on the
      agent host (`Platform.AgentHost.claude_login_start/3`), whose PKCE
      verifier the code is bound to;
    * the code that page shows is pasted once and passes through core's
      process for ONE request, `agent.claude_login_code`, to the agent host on
      the same install, over the install's agents network (core is reached as
      `core-platform` only inside its container networks, config/prod.exs),
      which writes it to that login's stdin
      (`Platform.AgentHost.claude_login_submit/4`);
    * it is held as a `Platform.AgentHost.LoginCode`, which never prints, and
      is never persisted, logged, broadcast, audited, put in
      `Platform.AgentHost.State` or returned by a tool. The reply carries the
      account and plan only;
    * only `NativeAgents.can_manage?/2` may start or finish one, checked in
      core, and a code goes only into the login its own caller started.

  `api_key_shape/1` still refuses anything that is not shaped like an
  Anthropic API key, so a login code cannot be stored as one by mistake.

  An API key saved for the agent wins over a subscription login (it is in the
  agent's env file at its next start, and Claude Code prefers it), so an
  agent with a saved key stays on `:api_key` in `login_view/1`.

  ## The API key

    * Stored with `Platform.Vault.put/4`, scope `{:agent, agent_id}`, slug
      `anthropic-api-key`: encrypted at rest, one per agent.
    * Read only by `start_env/1`, as the agent itself (`accessor: {:agent,
      agent_id}`), when the reconciler builds that agent's `agent.start`.
    * Delivered ONLY in that agent's env file (`/etc/burrow-agents/<id>.env`,
      0600, owned by the agent's uid), as `ANTHROPIC_API_KEY`. Never in the
      agent's files, the agent host's own environment or another agent's unit.
    * suite-cli answers Claude Code's "use this API key?" confirmation only for
      the key in the agent's own environment.
    * Never logged, never put in an assign, never rendered.

  Only `NativeAgents.can_manage?/2` may set or remove it.

  ## Login mode: `api_key` (default) or `operator` (task 01a17b10 stage 1)

  Install config, `config :platform, :native_agent_login`, set from the env
  `NATIVE_AGENT_LOGIN` (the installer renders it from the manifest's
  `[agents] login`). `api_key` is the shipped default and what an unset or
  unrecognised value means. `operator` is opt-in: the agent carries NO API key
  (`start_env/1` returns `%{}` without reading the Vault, even when a key is
  saved), its pane waits at Claude Code's own login, and a human operator
  attaches to that pane and logs in there (README, "Operator login"). In this
  mode Burrow never sees, relays or stores the login code or the login URL.
  """

  alias Platform.Agents.{Agent, AgentRuntime, NativeAgents}
  alias Platform.Vault

  @slug "anthropic-api-key"
  @env_name "ANTHROPIC_API_KEY"
  @endpoint_slug "openai-compatible-endpoint-key"
  @endpoint_env_name "OPENAI_COMPATIBLE_API_KEY"
  # The most output one request of a credits agent on Claude may ask for, by
  # model (task 01a29bbf). The usage gateway sizes each request's hold from
  # `max_tokens`, and Claude Code 2.1.354 asks for 128,000 when nothing is set.
  # Thinking counts towards the same limit as the answer.
  # Why Opus 5.5 and Fable 5.2 have more: see the @doc on `metered_env/1`.
  # scripts/real-claude-channel-smoke.sh reads these lines: keep one
  # `"model" => number` a line.
  @claude_max_output_tokens %{
    "claude-haiku-5-5" => 16_384,
    "claude-sonnet-5-5" => 16_384,
    "claude-opus-5-5" => 32_000,
    "claude-fable-5-2" => 32_000
  }
  # A model not listed gets the higher value: too low a limit can cost the
  # whole answer and every request that was cut, while a hold that is too big
  # is given back when the request ends.
  @claude_max_output_tokens_default 32_000

  @modes [:api_key, :operator]

  @doc """
  The install's native-agent login mode: `:api_key` unless the install opted in
  to `:operator` (`config :platform, :native_agent_login`, env
  `NATIVE_AGENT_LOGIN`). Anything other than exactly `operator` is `:api_key`.
  """
  @spec login_mode() :: :api_key | :operator
  def login_mode, do: parse_mode(Application.get_env(:platform, :native_agent_login))

  @doc "Every login mode, the default first."
  def login_modes, do: @modes

  @doc "True when the install runs native agents in operator login mode."
  @spec operator?() :: boolean()
  def operator?, do: login_mode() == :operator

  defp parse_mode(:operator), do: :operator
  defp parse_mode("operator"), do: :operator
  defp parse_mode(_), do: :api_key

  @doc """
  The command an operator runs to reach a native agent's pane, as a template:
  placeholders only, filled in by the person. Mirrors how the host reads the
  pane (services/agent-host/src/pane.ts `captureArgv`); see the agent-host
  README, "Operator login".
  """
  @spec attach_command_template() :: String.t()
  def attach_command_template do
    "docker exec -it <agent-host container> " <>
      "runuser -u agent-<12 hex> -- " <>
      "env TMUX_TMPDIR=/run/burrow-agents/<agent id> tmux attach -t suite-agent"
  end

  @doc "The Vault slug an agent's Anthropic API key is stored under."
  def slug, do: @slug

  @doc "The environment variable the key reaches the agent as."
  def env_name, do: @env_name

  @doc """
  Can this harness log in with an Anthropic API key here? Claude Code only.
  Codex logs in with its own device login instead (`device_login?/1`).
  """
  @spec api_key_harness?(String.t() | nil) :: boolean()
  def api_key_harness?("claude_code"), do: true
  def api_key_harness?(_), do: false

  @doc """
  Does this harness log in with a device code the owner enters on the
  provider's own page (task 01a10315 stage 4)? Codex only: `codex login
  --device-auth` runs on the agent host as the agent, prints an
  auth.openai.com URL and a one-time code, and finishes by itself once the
  person approves there. Burrow shows the code and relays nothing back.

  Claude Code has no such login: its subscription login finishes only when
  the code Anthropic's page shows is pasted back. Burrow takes that code from
  the owner and passes it, for one request, to the agent's own login on the
  agent host on the same install (task 01a1b365; the rule is in this
  module's doc, under Anthropic's terms at
  code.claude.com/docs/en/legal-and-compliance). That is not a device login:
  false.
  """
  @spec device_login?(String.t() | nil) :: boolean()
  def device_login?("codex"), do: true
  def device_login?(_), do: false

  @typedoc "What the owner is shown to log an agent in (`login_view/1`)."
  @type login_view ::
          %{kind: :device_code, url: String.t() | nil, code: String.t() | nil}
          | %{kind: :claude_subscription, account: String.t() | nil, plan: String.t() | nil}
          | :api_key
          | :unsupported

  @doc """
  How `agent` logs in, for a screen to render:

    * `%{kind: :device_code, url: url, code: code}` for Codex. `url` and
      `code` are the ones the agent host last observed
      (`Platform.AgentHost.State`, kept only in the shapes the reconciler
      accepts), or nil until the host has printed one. Display only.
    * `%{kind: :claude_subscription, account: account, plan: plan}` for Claude
      Code when no API key is in play: the owner signs in on Anthropic's page
      and pastes the code (`Platform.AgentHost.claude_login_start/3` and
      `claude_login_submit/4`). `account` and `plan` come from the `login`
      given, the `{:ok, %{account, plan}}` of a submit; nil until then.
      Nothing about a Claude login is read from the host's observed state.
      In `:operator` mode this is the view whatever key is saved: core sends
      no key in that mode, and the sign-in is the agent's own `claude auth
      login` on the host, not a code typed through Burrow. (Until 2026-11-11
      operator mode answered `:subscription_terminal_only` here, a rule from
      task 01a17b10 that predates the connect-ai sign-in of task 01a1b365;
      on legacypie, an operator install, it left the owner with no way to
      sign Burrow in from the browser at all.)
    * `:api_key` for Claude Code in the `:api_key` login mode when an
      Anthropic API key is saved (`put_api_key/3`): the key wins over a
      subscription login.
    * `:unsupported` for an agent this install does not run or a harness it
      does not know.
  """
  @spec login_view(Agent.t(), %{account: String.t(), plan: String.t()} | nil) :: login_view()
  def login_view(%Agent{} = agent, login \\ nil) do
    case NativeAgents.get_managed_runtime(agent) do
      %AgentRuntime{harness: harness} ->
        key_set? = api_key_harness?(harness) and api_key_set?(agent)

        login_view(harness, Platform.AgentHost.status(agent.id), login_mode(),
          key_set?: key_set?,
          login: login
        )

      nil ->
        :unsupported
    end
  end

  @doc """
  `login_view/1` from a harness, an observed entry, a login mode and `opts`:
  `key_set?` (an Anthropic API key is saved; default false) and `login` (a
  submit's `%{account, plan}`, or nil). Pure.
  """
  @spec login_view(String.t() | nil, map() | nil, :api_key | :operator, keyword()) ::
          login_view()
  def login_view(harness, observed, mode, opts \\ []) do
    cond do
      device_login?(harness) ->
        observed = observed || %{}

        %{
          kind: :device_code,
          url: Map.get(observed, :device_url),
          code: Map.get(observed, :login_code)
        }

      api_key_harness?(harness) and mode != :operator and
          Keyword.get(opts, :key_set?, false) ->
        :api_key

      api_key_harness?(harness) ->
        login = Keyword.get(opts, :login) || %{}

        %{
          kind: :claude_subscription,
          account: string_or_nil(Map.get(login, :account)),
          plan: string_or_nil(Map.get(login, :plan))
        }

      true ->
        :unsupported
    end
  end

  @doc """
  `:ok` when `value` is shaped like an Anthropic API key: one token, starting
  `sk-ant-`, 28 to 512 characters of letters, digits, `-` and `_`. Anything
  else, including a Claude login code, is refused.
  """
  @spec api_key_shape(term()) :: :ok | {:error, :invalid_api_key}
  def api_key_shape(value) when is_binary(value) do
    if byte_size(value) in 28..512 and Regex.match?(~r/\Ask-ant-[A-Za-z0-9_-]+\z/, value),
      do: :ok,
      else: {:error, :invalid_api_key}
  end

  def api_key_shape(_), do: {:error, :invalid_api_key}

  @doc "True when `agent` has an Anthropic API key saved. Reads metadata only."
  @spec api_key_set?(Agent.t()) :: boolean()
  def api_key_set?(%Agent{id: id}) do
    [scope: {:agent, id}]
    |> Vault.list()
    |> Enum.any?(&(&1.slug == @slug))
  end

  @doc """
  Save `key` as `agent`'s Anthropic API key, as `actor`. Replaces a key
  already saved. Refused, storing nothing, with:

    * `{:error, :not_managed}` for an agent this install does not run;
    * `{:error, :forbidden}` unless `NativeAgents.can_manage?(actor, agent)`,
      checked before anything about the key;
    * `{:error, :unsupported_harness}` for a harness other than Claude Code;
    * `{:error, :invalid_api_key}` unless `api_key_shape/1` accepts it.

  Returns `:ok`; the key is never returned.
  """
  @spec put_api_key(map() | binary() | nil, Agent.t(), term()) ::
          :ok
          | {:error, :not_managed | :forbidden | :unsupported_harness | :invalid_api_key | term()}
  def put_api_key(actor, %Agent{} = agent, key) do
    key = if is_binary(key), do: String.trim(key), else: key

    with {:ok, runtime} <- managed_runtime(agent),
         true <- NativeAgents.can_manage?(actor, agent) || {:error, :forbidden},
         true <- api_key_harness?(runtime.harness) || {:error, :unsupported_harness},
         :ok <- api_key_shape(key) do
      store(agent, key)
    end
  end

  @doc """
  Remove `agent`'s Anthropic API key, as `actor`. `:ok` when there was none.
  Refused like `put_api_key/3`.
  """
  @spec remove_api_key(map() | binary() | nil, Agent.t()) ::
          :ok | {:error, :not_managed | :forbidden | term()}
  def remove_api_key(actor, %Agent{} = agent) do
    with {:ok, _runtime} <- managed_runtime(agent),
         true <- NativeAgents.can_manage?(actor, agent) || {:error, :forbidden} do
      case Vault.delete(@slug, scope: {:agent, agent.id}, accessor: {:agent, agent.id}) do
        {:ok, _} -> :ok
        {:error, :not_found} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  The env `agent.start` carries for `agent`: `%{"ANTHROPIC_API_KEY" => key}`
  when a key is saved and the harness is Claude Code, else `%{}`. Read as the
  agent itself, at the moment of the start. The result goes into the start
  command and nowhere else.

  In `:operator` login mode it is always `%{}` and the Vault is not read.

  One exception, in both modes: an agent marked as running on Burrow's starter
  allowance (`Platform.Agents.Burrow.Starter`) gets the install's starter key
  as `ANTHROPIC_API_KEY`, read from config, not the Vault. It stops the moment
  the agent is retired from the starter.

  ## Metered agents (task 01a22e24 stage 3)

  An agent whose metadata says `"usage" => %{"mode" => "metered"}` runs on
  the install's Burrow Cloud agent credits, through core's LLM relay. Its
  env is `metered_env/1` and NOTHING else, in both login modes: the relay's
  URL (`ANTHROPIC_BASE_URL`), a freshly minted per-agent `brk_` relay key
  (`ANTHROPIC_API_KEY`, minted at every start like the runtime token, so
  the previous one stops working) and the chosen model. Never the Vault's
  `ANTHROPIC_API_KEY`, never the starter key, never the install's `bgw_`
  gateway token: the `bgw_` token is never exposed through any Burrow
  surface; if an agent with root takes it, spend is bounded by the
  per-install monthly limit.
  """
  @spec start_env(Agent.t()) :: %{optional(String.t()) => String.t()}
  def start_env(%Agent{} = agent) do
    cond do
      metered?(agent) ->
        metered_env(agent)

      endpoint_harness?(agent) ->
        endpoint_env(agent)

      true ->
        case Platform.Agents.Burrow.Starter.key_for(agent) do
          nil -> vault_env(agent)
          key -> %{@env_name => key}
        end
    end
  end

  # What `start_env/1` may carry that is no secret (task 01a2ac7c). A name goes
  # in here by hand, and only if its value never holds a credential. The relay
  # URLs stay out: an address can hold one.
  @setting_names ~w(
    ANTHROPIC_MODEL
    ANTHROPIC_DEFAULT_OPUS_MODEL
    ANTHROPIC_DEFAULT_SONNET_MODEL
    ANTHROPIC_DEFAULT_HAIKU_MODEL
    ANTHROPIC_DEFAULT_FABLE_MODEL
    ANTHROPIC_SMALL_FAST_MODEL
    ENABLE_TOOL_SEARCH
    CLAUDE_CODE_MAX_OUTPUT_TOKENS
    CLAUDE_CODE_AUTO_COMPACT_WINDOW
    CODEX_RELAY_MODEL
  )

  @doc """
  The names in `env` whose values are ordinary settings, sorted. The agent host
  refuses every command line that contains a secret, so a setting such as `"1"`
  must not count as one: it would stop every agent on the host. A name that is
  not on the fixed list is a secret.
  """
  @spec setting_names(%{optional(String.t()) => String.t()}) :: [String.t()]
  def setting_names(env) when is_map(env),
    do: env |> Map.keys() |> Enum.filter(&(&1 in @setting_names)) |> Enum.sort()

  # ── The openai_compatible endpoint key (task 01a2337d) ──────────────

  @doc "The Vault slug an `openai_compatible` agent's endpoint key is stored under."
  @spec endpoint_key_slug() :: String.t()
  def endpoint_key_slug, do: @endpoint_slug

  @doc "The env name the endpoint key reaches the agent host under."
  @spec endpoint_key_env() :: String.t()
  def endpoint_key_env, do: @endpoint_env_name

  @doc """
  Save `key` as `agent`'s `openai_compatible` endpoint key, as `actor`,
  mirroring `put_api_key/3`: replaces a key already saved. Refused, storing
  nothing, with:

    * `{:error, :not_managed}` for an agent this install does not run;
    * `{:error, :forbidden}` unless `NativeAgents.can_manage?(actor, agent)`,
      checked before anything about the key;
    * `{:error, :unsupported_harness}` for a harness other than
      `openai_compatible`;
    * `{:error, :invalid_endpoint_key}` unless `endpoint_key_shape/1` accepts
      it.

  Returns `:ok`; the key is never returned, logged or echoed.
  """
  @spec put_endpoint_key(map() | binary() | nil, Agent.t(), term()) ::
          :ok
          | {:error,
             :not_managed | :forbidden | :unsupported_harness | :invalid_endpoint_key | term()}
  def put_endpoint_key(actor, %Agent{} = agent, key) do
    key = if is_binary(key), do: String.trim(key), else: key

    with {:ok, runtime} <- managed_runtime(agent),
         true <- NativeAgents.can_manage?(actor, agent) || {:error, :forbidden},
         true <- runtime.harness == "openai_compatible" || {:error, :unsupported_harness},
         :ok <- endpoint_key_shape(key) do
      store_endpoint_key(agent, key)
    end
  end

  @doc """
  Remove `agent`'s endpoint key, as `actor`: an endpoint that needs no key.
  `:ok` when there was none. Refused like `put_endpoint_key/3`.
  """
  @spec remove_endpoint_key(map() | binary() | nil, Agent.t()) ::
          :ok | {:error, :not_managed | :forbidden | term()}
  def remove_endpoint_key(actor, %Agent{} = agent) do
    with {:ok, _runtime} <- managed_runtime(agent),
         true <- NativeAgents.can_manage?(actor, agent) || {:error, :forbidden} do
      case Vault.delete(@endpoint_slug, scope: {:agent, agent.id}, accessor: {:agent, agent.id}) do
        {:ok, _} -> :ok
        {:error, :not_found} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "True when `agent` has an endpoint key saved. Reads metadata only."
  @spec endpoint_key_set?(Agent.t()) :: boolean()
  def endpoint_key_set?(%Agent{id: id}) do
    [scope: {:agent, id}]
    |> Vault.list()
    |> Enum.any?(&(&1.slug == @endpoint_slug))
  end

  @doc """
  `:ok` when `value` can be an endpoint key: one token of 1 to 4096
  printable characters with no whitespace. Any provider's key shape passes
  (the endpoint is the judge, through the connection test); a multi-line
  paste does not.
  """
  @spec endpoint_key_shape(term()) :: :ok | {:error, :invalid_endpoint_key}
  def endpoint_key_shape(value) when is_binary(value) do
    if byte_size(value) in 1..4096 and Regex.match?(~r/\A[\x21-\x7E]+\z/, value),
      do: :ok,
      else: {:error, :invalid_endpoint_key}
  end

  def endpoint_key_shape(_), do: {:error, :invalid_endpoint_key}

  defp store_endpoint_key(agent, key) do
    opts = [scope: {:agent, agent.id}, accessor: {:agent, agent.id}]

    result =
      if endpoint_key_set?(agent) do
        Vault.rotate(@endpoint_slug, key, opts)
      else
        Vault.put(@endpoint_slug, :api_key, key,
          scope: {:agent, agent.id},
          provider: "openai_compatible",
          name: "OpenAI-compatible endpoint key"
        )
      end

    case result do
      {:ok, _credential} -> :ok
      {:error, %Ecto.Changeset{}} -> {:error, :not_saved}
      {:error, reason} -> {:error, reason}
    end
  end

  defp endpoint_harness?(agent) do
    match?(
      %AgentRuntime{harness: "openai_compatible"},
      NativeAgents.get_managed_runtime(agent)
    )
  end

  # An `openai_compatible` agent's env is its endpoint key and NOTHING else:
  # never the Anthropic key, the starter key or a relay key. The key is
  # optional (a local endpoint may need none), so no key is `%{}`. Read in
  # both login modes, because operator mode is about Claude's own login,
  # which this harness does not have. The endpoint's URL and model travel
  # in the start command's `endpoint` map, never here and never in `files`.
  defp endpoint_env(agent) do
    case Vault.get(@endpoint_slug, scope: {:agent, agent.id}, accessor: {:agent, agent.id}) do
      {:ok, key} when is_binary(key) and key != "" -> %{@endpoint_env_name => key}
      _ -> %{}
    end
  end

  @doc "True when `agent` runs on metered agent usage (its metadata says so)."
  @spec metered?(Agent.t()) :: boolean()
  def metered?(%Agent{metadata: %{"usage" => %{"mode" => "metered"}}}), do: true
  def metered?(_agent), do: false

  @doc """
  A metered agent's start env: `ANTHROPIC_BASE_URL` (`<core_url>/api/agents/llm`),
  `ANTHROPIC_API_KEY` (a fresh `brk_` relay key), and the model the owner
  picked under all six names Claude Code reads one from: `ANTHROPIC_MODEL`
  (the main loop), `ANTHROPIC_DEFAULT_OPUS_MODEL`,
  `ANTHROPIC_DEFAULT_SONNET_MODEL`, `ANTHROPIC_DEFAULT_HAIKU_MODEL` and
  `ANTHROPIC_DEFAULT_FABLE_MODEL` (what the aliases `opus`, `sonnet`, `haiku`
  and `fable` mean) and `ANTHROPIC_SMALL_FAST_MODEL` (background calls). See
  "Why every alias" below. A metered Codex agent gets `CODEX_RELAY_KEY`
  (the brk_), `CODEX_RELAY_BASE_URL` (`<core_url>/api/agents/llm/openai/v1`)
  and `CODEX_RELAY_MODEL` instead (task 01a22e45). `%{}` when no key can be minted (the agent
  then waits at its login, and the relay refuses nothing it never gets).

  ## Why `ANTHROPIC_API_KEY` and never `ANTHROPIC_AUTH_TOKEN` (task 01a290c5)

  Claude Code turns channels off ("Channels are not currently available")
  when `ANTHROPIC_AUTH_TOKEN` is set, alone or together with
  `ANTHROPIC_API_KEY`: channels need claude.ai or a Console API key
  (https://code.claude.com/docs/en/channels.md). A metered agent with no
  channel never hears its DMs. So the brk_ key goes in `ANTHROPIC_API_KEY`
  (Claude Code sends it as `x-api-key`, which the relay reads) and
  `ANTHROPIC_AUTH_TOKEN` is never emitted.

  Claude Code asks once whether to use a custom API key. The one choice for
  that prompt: the pinned burrow-cli's existing `api-key-confirm` dialog
  answer (`src/claude_dialogs.ts`, at the `BURROW_CLI_REF` pinned in
  `services/agent-host/versions.env`), which presses Yes only when the masked
  key on screen matches the launch env's `ANTHROPIC_API_KEY`. Rejected:
  seeding `customApiKeyResponses` in `~/.claude.json`, which is undocumented
  (https://code.claude.com/docs/en/authentication.md documents only the
  interactive prompt and the `/config` toggle); and `apiKeyHelper`, which
  sits below `ANTHROPIC_API_KEY` in precedence (same page) and whose channel
  eligibility is unmeasured. Whether the prompt is cleared unattended is
  measured with the real binary in task 01a290c5 stage 3.

  ## Why every alias names the sold model (task 01a29a85)

  A subagent, skill or command can ask for a model by alias (`model: opus`).
  With only `ANTHROPIC_MODEL` set, Claude Code 2.1.354 resolved `opus` to its
  own current Opus (`claude-opus-5-6`) and built the request for that model.
  The relay then rewrote the name to the sold model, leaving a request shaped
  for one model and sent to another. The relay's rewrite stays: it is what
  bounds the cost, and this only keeps the request's shape in step with it.

  ## Why `ENABLE_TOOL_SEARCH=true` on a metered Claude agent (task 01a2951d)

  A metered Claude Code agent also gets `ENABLE_TOOL_SEARCH=true`, so its MCP
  tools are sent with `defer_loading: true` and loaded only when used, rather
  than every tool schema being billed into the first prompt of every session.
  The value is the literal `"true"`, never `"auto"`: `auto` stayed off at
  60 tools and adds a token-counting call to every launch. Claude Code then
  sends the `advanced-tool-use-2025-11-20` beta, which the cloud gateway must
  allow before this key ships; `tool-search` betas and typed server tools
  stay refused there. Loaded tool definitions are billed as ordinary input
  tokens. Only the minted-key branch carries it: the empty map, a Codex
  agent and the Vault-key env never do.

  ## Why `CLAUDE_CODE_AUTO_COMPACT_WINDOW=100000` on a metered Claude agent (task 01a2ac7d)

  The first message after a pause of more than five minutes pays for the whole
  history again. By itself Claude Code 2.1.354 shortens it at about 367,000
  tokens; with this, the smallest value it takes, at about 70,500. Only agents
  on credits get it: on a person's own plan nothing changes.

  It can shorten in the middle of an answer, so the agent then has to be told
  which messages it still owes a reply (`Platform.Chat.CatchUp`). The agent
  host's hook does that, and `Platform.AgentHost.Reconciler` leaves the value
  out of a start for a host whose hello does not list `compact_catch_up`.

  ## Why `CLAUDE_CODE_MAX_OUTPUT_TOKENS` on a metered Claude agent (task 01a29bbf)

  The usage gateway reserves credits for each request from its `max_tokens`.
  With nothing set, Claude Code 2.1.354 asks for 128,000 on every model sold.
  With this set, it sends exactly this value on every request it makes: main
  turns, session titles, subagents and `/compact`. The value is a string,
  because the agent host refuses a start command whose env value is not one.
  It depends on the agent's model (`claude_max_output_tokens/1`), read with the
  model's name at every start, so the two always agree. A running agent keeps
  the value it started with until core restarts it. Only the minted-key branch
  carries it, as with `ENABLE_TOOL_SEARCH`.

  Measured with Claude Code 2.1.354 and a scripted gateway, at 32,000 and at
  16,384: after an answer cut at the limit, Claude Code goes on by itself, in
  text, in a thought and in a file write (nothing is written from a cut call),
  and never raises the value. In text and in a thought it stops with an error
  after four cut answers in a row. A cut file write has no such stop: it is
  repeated for as long as it is cut (99 times in a row, when the test ended).

  Measured with the real models, at Claude Code's default effort (medium):

    * Opus 5.5, a hard problem to be solved by thinking alone: at 16,384 it
      was cut four times in a row and never replied, in both of two tries. At
      32,000 it replied, and its first request used 31,799 tokens, so 32,000
      is only just enough for that problem.
    * Fable 5.2, the same problem: 9 requests with 3 cuts at 16,384, against
      2 with none at 32,000. A large file: 13 requests with 2 cuts, against 6
      with none. Its largest answer at 32,000 was 28,258 tokens.
  """
  @spec metered_env(Agent.t()) :: %{optional(String.t()) => String.t()}
  def metered_env(%Agent{} = agent) do
    case NativeAgents.get_managed_runtime(agent) do
      %AgentRuntime{harness: "codex"} -> codex_metered_env(agent)
      _ -> claude_metered_env(agent)
    end
  end

  @doc """
  The most output one request of a metered Claude agent on `model` may ask
  for. A model with no value of its own gets the default, 32,000. See
  "Why `CLAUDE_CODE_MAX_OUTPUT_TOKENS`" on `metered_env/1`.
  """
  @spec claude_max_output_tokens(String.t()) :: pos_integer()
  def claude_max_output_tokens(model) when is_binary(model),
    do: Map.get(@claude_max_output_tokens, model, @claude_max_output_tokens_default)

  # A metered CODEX agent (task 01a22e45 stage 3): its own brk_ key, core's
  # OpenAI-shaped relay and the model, for the agent host's runner to log
  # Codex in with (key on stdin, `codex login --with-api-key`) and write into
  # `$CODEX_HOME/config.toml`. NEVER the install's bgw_ token, a Vault key or
  # a provider key.
  defp codex_metered_env(agent) do
    model = get_in(agent.metadata, ["usage", "model"])

    case Platform.Hosting.AgentUsage.RelayKey.mint(agent) do
      {:ok, key, _agent} when is_binary(model) ->
        %{
          "CODEX_RELAY_KEY" => key,
          "CODEX_RELAY_BASE_URL" =>
            String.trim_trailing(Platform.AgentHost.core_url(), "/") <>
              "/api/agents/llm/openai/v1",
          "CODEX_RELAY_MODEL" => model
        }

      _ ->
        %{}
    end
  end

  defp claude_metered_env(agent) do
    model = get_in(agent.metadata, ["usage", "model"])

    case Platform.Hosting.AgentUsage.RelayKey.mint(agent) do
      {:ok, key, _agent} when is_binary(model) ->
        base = String.trim_trailing(Platform.AgentHost.core_url(), "/") <> "/api/agents/llm"

        %{
          "ANTHROPIC_BASE_URL" => base,
          "ANTHROPIC_API_KEY" => key,
          "ANTHROPIC_MODEL" => model,
          # One per alias, see the @doc on `metered_env/1` (task 01a29a85).
          "ANTHROPIC_DEFAULT_OPUS_MODEL" => model,
          "ANTHROPIC_DEFAULT_SONNET_MODEL" => model,
          "ANTHROPIC_DEFAULT_HAIKU_MODEL" => model,
          "ANTHROPIC_DEFAULT_FABLE_MODEL" => model,
          "ANTHROPIC_SMALL_FAST_MODEL" => model,
          # Deferred MCP tool loading, see the @doc on `metered_env/1` (task 01a2951d).
          "ENABLE_TOOL_SEARCH" => "true",
          # A string, see the @doc on `metered_env/1` (task 01a29bbf).
          "CLAUDE_CODE_MAX_OUTPUT_TOKENS" => Integer.to_string(claude_max_output_tokens(model)),
          # Shorter history, see the @doc on `metered_env/1` (task 01a2ac7d).
          "CLAUDE_CODE_AUTO_COMPACT_WINDOW" => "100000"
        }

      _ ->
        %{}
    end
  end

  defp vault_env(agent) do
    with :api_key <- login_mode(),
         %AgentRuntime{harness: harness} <- NativeAgents.get_managed_runtime(agent),
         true <- api_key_harness?(harness),
         {:ok, key} <- Vault.get(@slug, scope: {:agent, agent.id}, accessor: {:agent, agent.id}) do
      %{@env_name => key}
    else
      _ -> %{}
    end
  end

  @doc """
  Which login step the detail pane shows for a managed agent, from its
  observed state and whether a key is saved:

    * `:needs_key` — the agent is waiting for a login and no key is saved;
    * `:key_refused` — it is waiting for a login although a key is saved (the
      key did not reach it, or Claude Code did not take it);
    * `:waiting` — a key is saved and the agent is starting with it;
    * `:logged_in` — a key is saved and the agent is running;
    * `:idle` — anything else (stopped, crashed, no observation).

  In `:operator` mode (`step/3`) a saved key is irrelevant:

    * `:needs_operator` — the agent is waiting at Claude's login for a human
      to attach to its pane;
    * `:waiting` / `:logged_in` — starting / running;
    * `:idle` — anything else.
  """
  @spec step(map() | nil, boolean()) ::
          :needs_key | :needs_operator | :key_refused | :waiting | :logged_in | :idle
  def step(observed, key_set?), do: step(observed, key_set?, login_mode())

  @doc "`step/2` for an explicit login mode."
  @spec step(map() | nil, boolean(), :api_key | :operator) ::
          :needs_key | :needs_operator | :key_refused | :waiting | :logged_in | :idle
  def step(%{state: :needs_login}, _key_set?, :operator), do: :needs_operator
  def step(%{state: :starting}, _key_set?, :operator), do: :waiting
  def step(%{state: :running}, _key_set?, :operator), do: :logged_in
  def step(_observed, _key_set?, :operator), do: :idle
  def step(observed, key_set?, _api_key), do: api_key_step(observed, key_set?)

  defp api_key_step(%{state: :needs_login}, false), do: :needs_key
  defp api_key_step(%{state: :needs_login}, true), do: :key_refused
  defp api_key_step(%{state: :starting}, true), do: :waiting
  defp api_key_step(%{state: :running}, true), do: :logged_in
  defp api_key_step(_observed, _key_set?), do: :idle

  defp string_or_nil(value) when is_binary(value) and value != "", do: value
  defp string_or_nil(_), do: nil

  defp managed_runtime(agent) do
    case NativeAgents.get_managed_runtime(agent) do
      nil -> {:error, :not_managed}
      runtime -> {:ok, runtime}
    end
  end

  defp store(agent, key) do
    opts = [scope: {:agent, agent.id}, accessor: {:agent, agent.id}]

    result =
      if api_key_set?(agent) do
        Vault.rotate(@slug, key, opts)
      else
        Vault.put(@slug, :api_key, key,
          scope: {:agent, agent.id},
          provider: "anthropic",
          name: "Anthropic API key"
        )
      end

    case result do
      {:ok, _credential} -> :ok
      {:error, %Ecto.Changeset{}} -> {:error, :not_saved}
      {:error, reason} -> {:error, reason}
    end
  end
end
