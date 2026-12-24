defmodule Platform.AgentHost do
  @moduledoc """
  Core's side of the install's AGENT HOST: the daemon that runs native agents
  (task 01a10322 stage 2).

  ## Who dials whom

  The host dials OUT to core, over `PlatformWeb.AgentHostSocket`
  (`/agent-host/websocket`), and core pushes commands down that channel. Core
  never reaches into the host: no container-runtime socket and no host D-Bus
  is mounted into core-platform, so core holds no capability over the
  machine. The host authenticates with `AGENT_HOST_TOKEN`; without it set,
  every connection is refused (`configured?/0`).

  ## What runs where

  On the host, every native agent is a systemd unit `burrow-agent@<agent_id>`
  running the real Claude Code CLI through suite-cli, as its own OS user
  (`agent-<short id>`). Per-agent users stop agents from crossing into each
  other BY ACCIDENT. They are not a security boundary: an install is one trust
  group, and an agent with sudo can read every other agent's files.

  ## Commands (core to host)

    * `agent.start` / `agent.restart` `{agent_id, runtime_id, runtime_token,
      harness, core_url, env, files}`, the token minted fresh every time;
      `files` is `[%{key, content, version}]` (`NativeAgents.start_files/1`),
      written into the agent's work dir AS THE AGENT before it launches;
      `force_keys` names the drifted keys (edited on disk by the agent since the
      host wrote them) the owner has resolved; the host overwrites no other
      drifted key (`NativeAgents.force_keys/1`); an `openai_compatible` agent's
      start also carries `endpoint` `%{base_url, model}` (or nil), and its
      endpoint key only as an `env` entry (task 01a2337d); no other harness's
      start carries `endpoint`; `by_person: true` when a person asked for this
      very start (`t:asked/0`): the host then clears systemd's start limit;
    * `agent.stop` `{agent_id}`;
    * `agent.logs` `{agent_id, lines, ref}`;
    * `agent.pane` `{agent_id, lines, ref}`: the agent's recent pane text, for
      the read-only "Recent output" disclosure (stage 6);
    * `agent.file_read` `{agent_id, key, ref}`: one file of the work dir, redacted,
      answered by `agent.file` `{ref, content, sha256}` or `{ref, error}`;
    * `agent.restart` may carry a `ref`; the host then answers
      `agent.restarted` `{ref, agent_id, outcome, before, after}` with the tool
      snapshots (`restart_with_tools/2`);
    * `agent.check_auth` `{agent_id, ref}`: does the agent's sign-in still
      work? Asked by the no-reply watchdog (stage 7 round 2,
      `Platform.Chat.ReplyFailure.Watchdog`), at its first verdict and again
      on busy re-checks at most once per agent per
      `NATIVE_REPLY_AUTH_RECHECK_S` (task 01a27560). An API key is tested
      against the API; a subscription login is checked from the agent's
      PANE, never its credential (task 01a27560 stage 1);
    * `agent.claude_login_start` `{agent_id, ref}`, `agent.claude_login_code`
      `{agent_id, ref, code}` and `agent.claude_logout` `{agent_id, ref}`: the
      owner's Claude subscription login (task 01a1b365,
      `claude_login_start/3`, `claude_login_submit/4`, `claude_logout/3`).

  ## Events (host to core)

    * `host.inventory` `{profile, agents: [{agent_id, state, detail,
      files_applied}]}`. The host REPORTS its capability profile; core
      displays it and never branches on it. `files_applied` is
      `%{key => version}` as of the agent's last start, or nil;
    * `agent.state` `{agent_id, state, detail, files_applied, files_drifted}`;
      `files_drifted` is the keys whose disk copy no longer matches what the host
      wrote;
    * `agent.log` `{ref, agent_id, lines}`;
    * `agent.pane` `{ref, agent_id, lines, hidden}`: `hidden` is `"login"` (and
      `lines` empty) while the pane shows a login screen;
    * `agent.auth` `{ref, agent_id, result}`: `"ok"`, `"rejected"` (the API
      answered 401 for an API key, or a subscription login's pane shows an
      auth error as its last turn; the host then also reports the agent
      `needs_login` with detail `auth_error`) or `"unknown"` (a subscription
      login whose pane shows no auth error, or no answer);
    * `agent.claude_login` `{ref, agent_id, result, url? | account?, plan?}`:
      `url` (a start), `ok` with account and plan, `bad_code`,
      `no_subscription`, `no_session` or `failed`. It never carries the code.

  Observed state is broadcast on `"agent_host:status"` as
  `{:agent_host_status, event}`.
  """

  alias Platform.AgentHost.{LoginCode, Reconciler, Redact, State}
  alias Platform.Agents.{Agent, NativeAgents}

  require Logger

  @logs_timeout_ms 5_000
  # The host waits up to 90 s for the agent to come back, then probes.
  @restart_timeout_ms 120_000
  # The host's own request to the API times out at 8 s (auth.ts).
  @auth_timeout_ms 10_000
  # The host waits up to 30 s for the sign-in URL (claude_login.ts URL_WAIT_MS).
  @login_start_timeout_ms 35_000
  # The host waits up to 30 s for the login to end, then reads `claude auth status`.
  @login_submit_timeout_ms 45_000
  @logout_timeout_ms 15_000

  @doc "The token the host must present, or nil when none is configured."
  @spec token() :: String.t() | nil
  def token do
    case Application.get_env(:platform, :agent_host_token) do
      token when is_binary(token) and token != "" -> token
      _ -> nil
    end
  end

  @doc "True when this install has an `AGENT_HOST_TOKEN`."
  @spec configured?() :: boolean()
  def configured?, do: not is_nil(token())

  @doc "True while an agent host is connected."
  @spec connected?() :: boolean()
  def connected?, do: is_pid(Reconciler.host_pid())

  @doc """
  The connected host, `%{profile, connected_at, full_root, build}`, or nil.
  """
  @spec host() :: map() | nil
  def host do
    cond do
      not connected?() -> nil
      Platform.Role.Peer.remote?() -> Platform.Role.Peer.read(State, :host, [], nil)
      true -> State.host()
    end
  end

  @doc """
  The connected host's agent-host tree id from its hello (task 01a27828
  stage 4): 40 hex, `"unknown"` for a host that sent none or a malformed one,
  or nil when no host is connected or the read fails. Never raises.
  """
  @spec host_build() :: String.t() | nil
  def host_build do
    case host() do
      %{} = host -> Map.get(host, :build, "unknown")
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc """
  One line describing the host for the UI: "No agent host configured" when
  there is no `AGENT_HOST_TOKEN`, otherwise whether one is connected.
  """
  @spec describe() :: String.t()
  def describe do
    cond do
      not configured?() -> "No agent host configured"
      connected?() -> "Agent host connected"
      true -> "Agent host not connected"
    end
  end

  @doc """
  The URL agents reach core at, sent in every `agent.start`. Read per call
  from `config :platform, :agent_host_core_url` (`AGENT_HOST_CORE_URL`),
  falling back to the endpoint's URL.
  """
  @spec core_url() :: String.t()
  def core_url do
    case Application.get_env(:platform, :agent_host_core_url) do
      url when is_binary(url) and url != "" -> url
      _ -> PlatformWeb.Endpoint.url()
    end
  end

  @typedoc """
  `by_person: true` only where a person asked for this very start: Start,
  Restart, Retry, a new key or sign-in. The host then clears systemd's start
  limit first (task 01a29e5b). Never for a start Burrow decides on, such as
  `Platform.Doctor`'s restart: the limit is what ends a crash loop.
  """
  @type asked :: [by_person: boolean()]

  @doc "Keep `agent` running: record the desire, then converge it."
  @spec start_agent(Agent.t(), asked()) :: :ok | {:error, term()}
  def start_agent(%Agent{} = agent, opts \\ []),
    do: set_and_converge(agent, "running", by_person?(opts))

  @doc "Stop `agent` and keep it stopped."
  @spec stop_agent(Agent.t()) :: :ok | {:error, term()}
  def stop_agent(%Agent{} = agent), do: set_and_converge(agent, "stopped")

  @doc "Restart `agent` with a fresh token. Its desired state becomes running."
  @spec restart_agent(Agent.t(), asked()) :: :ok | {:error, term()}
  def restart_agent(%Agent{} = agent, opts \\ []) do
    with {:ok, _runtime} <- NativeAgents.set_desired_state(agent, "running") do
      Reconciler.restart(agent.id, nil, by_person?(opts))
    end
  end

  @doc """
  Restart `agent` and wait for the host's account of it (task 01a17b1c stage
  4): `{:ok, %{outcome, before, after}}`. The host takes a tool snapshot of the
  MCP servers the agent loads (as the agent's user) before it rewrites the
  files and after the agent is back; `before`/`after` are
  `%{"servers" => [...], "tools" => [...]}` or nil (a `needs_login` agent is
  not probed). `outcome` is `ready | needs_login | gone | timeout`.

  The same `agent.restart` command as `restart_agent/2`, with a `ref`; there is
  no second restart command.
  """
  @spec restart_with_tools(Agent.t(), keyword()) ::
          {:ok, %{outcome: String.t(), before: map() | nil, after: map() | nil}}
          | {:error, term()}
  def restart_with_tools(%Agent{} = agent, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @restart_timeout_ms)
    ref = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    topic = restart_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with {:ok, _runtime} <- NativeAgents.set_desired_state(agent, "running"),
           :ok <- Reconciler.restart(agent.id, ref, by_person?(opts)) do
        receive do
          {:agent_host_restarted, ^ref, payload} ->
            {:ok,
             %{
               outcome: Map.get(payload, "outcome", "gone"),
               before: Map.get(payload, "before"),
               after: Map.get(payload, "after")
             }}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc false
  def restart_topic(ref), do: "agent_host:restart:" <> ref

  @doc """
  What the host last reported for `agent` (or an agent id): `%{state, detail,
  files_applied, profile, observed_at}`, or nil when nothing is known — no
  host connected, or the host has not reported this agent.
  """
  @spec status(Agent.t() | binary()) :: State.entry() | nil
  def status(%Agent{id: id}), do: status(id)

  def status(agent_id) when is_binary(agent_id) do
    # Task 01a155a6 stage 4: the observed-state table belongs to the full
    # node's reconciler; a web node with a peer reads the peer's.
    if Platform.Role.Peer.remote?(),
      do: Platform.Role.Peer.read(State, :get, [agent_id], nil),
      else: State.get(agent_id)
  end

  @doc """
  The last `lines` journal lines of `agent`, asked of the host and waited for.
  """
  @spec logs(Agent.t() | binary(), keyword()) ::
          {:ok, [String.t()]} | {:error, :not_connected | :timeout}
  def logs(agent, opts \\ [])
  def logs(%Agent{id: id}, opts), do: logs(id, opts)

  def logs(agent_id, opts) when is_binary(agent_id) do
    lines = Keyword.get(opts, :lines, 200)
    timeout = Keyword.get(opts, :timeout, @logs_timeout_ms)
    ref = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    topic = logs_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with :ok <- Reconciler.request_logs(agent_id, lines, ref) do
        receive do
          {:agent_host_logs, ^ref, log_lines} -> {:ok, log_lines}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc false
  def logs_topic(ref), do: "agent_host:logs:" <> ref

  @doc """
  The last `lines` lines of `agent`'s pane, for the read-only "Recent output"
  disclosure (stage 6), asked of the host and waited for.

  Returns `{:ok, %{lines: [String.t()], hidden: nil | :login}}`. While the
  pane shows a Claude login screen it is withheld whole (`hidden: :login`,
  no lines), and every line that does come back passes through
  `Platform.AgentHost.Redact.lines/1` here, whatever the host already did.
  The caller decides who may see it: only `NativeAgents.can_manage?/2`.
  """
  @spec recent_output(Agent.t() | binary(), keyword()) ::
          {:ok, %{lines: [String.t()], hidden: nil | :login}}
          | {:error, :not_connected | :timeout}
  def recent_output(agent, opts \\ [])
  def recent_output(%Agent{id: id}, opts), do: recent_output(id, opts)

  def recent_output(agent_id, opts) when is_binary(agent_id) do
    lines = Keyword.get(opts, :lines, 80)
    timeout = Keyword.get(opts, :timeout, @logs_timeout_ms)
    ref = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    topic = pane_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with :ok <- Reconciler.request_pane(agent_id, lines, ref) do
        receive do
          {:agent_host_pane, ^ref, payload} -> {:ok, Redact.pane(payload)}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc false
  def pane_topic(ref), do: "agent_host:pane:" <> ref

  @doc """
  One file of `agent`'s work dir as the host sees it on disk, asked of the host
  and waited for: `{:ok, %{content, sha256}}`. The host redacts before it
  sends and `Platform.Agents.Config` redacts again. The sha256 is over the full
  on-disk bytes. Used so a conflict can show the disk copy (Compare).
  """
  @spec file_read(Agent.t() | binary(), String.t(), keyword()) ::
          {:ok, %{content: binary(), sha256: String.t()}}
          | {:error, :not_connected | :timeout | :not_found | :unreadable}
  def file_read(agent, key, opts \\ [])
  def file_read(%Agent{id: id}, key, opts), do: file_read(id, key, opts)

  def file_read(agent_id, key, opts) when is_binary(agent_id) do
    timeout = Keyword.get(opts, :timeout, @logs_timeout_ms)
    ref = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    topic = file_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with :ok <- Reconciler.request_file(agent_id, key, ref) do
        receive do
          {:agent_host_file, ^ref, %{"content" => c, "sha256" => s}}
          when is_binary(c) and is_binary(s) ->
            {:ok, %{content: c, sha256: s}}

          {:agent_host_file, ^ref, %{"error" => "not_found"}} ->
            {:error, :not_found}

          {:agent_host_file, ^ref, _} ->
            {:error, :unreadable}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc false
  def file_topic(ref), do: "agent_host:file:" <> ref

  @doc """
  Ask the host whether `agent`'s API key still works, and wait for the answer:
  `{:ok, :ok | :rejected | :unknown | :endpoint_unreachable}`.

  The host sends one request to the Anthropic API with the agent's own key,
  which is where Claude Code sends it. A subscription login is checked from
  the agent's pane, never its credential (task 01a27560 stage 1): `:rejected`
  when the pane's last turn ended in a Claude auth error (such as "Login
  expired"), else `:unknown`; the host never sends pane text, only the
  result. An `openai_compatible` agent is answered from its bridge's
  status instead: `:ok`, or `:endpoint_unreachable` when the bridge cannot
  reach the model endpoint (task 01a2337d; `auth_result/1`). Used by the
  no-reply watchdog to name the cause honestly.
  """
  @spec check_auth(Agent.t() | binary(), keyword()) ::
          {:ok, :ok | :rejected | :unknown | :endpoint_unreachable}
          | {:error, :not_connected | :timeout}
  def check_auth(agent, opts \\ [])
  def check_auth(%Agent{id: id}, opts), do: check_auth(id, opts)

  def check_auth(agent_id, opts) when is_binary(agent_id) do
    timeout = Keyword.get(opts, :timeout, @auth_timeout_ms)
    ref = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    topic = auth_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with :ok <- Reconciler.request_auth_check(agent_id, ref) do
        receive do
          {:agent_host_auth, ^ref, result} -> {:ok, auth_result(result)}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc false
  def auth_topic(ref), do: "agent_host:auth:" <> ref

  @doc """
  The host's `agent.auth` result as `check_auth/2` returns it: `"ok"`,
  `"rejected"` and `"endpoint_unreachable"` (an `openai_compatible` agent's
  bridge, task 01a2337d) map to atoms; anything else is `:unknown`.
  """
  @spec auth_result(term()) :: :ok | :rejected | :unknown | :endpoint_unreachable
  def auth_result("ok"), do: :ok
  def auth_result("rejected"), do: :rejected
  def auth_result("endpoint_unreachable"), do: :endpoint_unreachable
  def auth_result(_), do: :unknown

  # ── Claude subscription login (task 01a1b365 stage 2) ────────────────

  @typedoc "Why a Claude login command was refused before anything reached the host."
  @type login_refusal :: :not_managed | :forbidden | :unsupported_harness

  @doc """
  Start `agent`'s own `claude auth login` on the host, as `actor`, and wait for
  the sign-in URL: `{:ok, url}`. The owner opens it, signs in on Anthropic's
  page and pastes the code that page shows into `claude_login_submit/4`.

  Refused, sending nothing, with `{:error, :not_managed}` for an agent this
  install does not run, `{:error, :forbidden}` unless
  `NativeAgents.can_manage?(actor, agent)` (checked here, whatever the screen
  already checked) and `{:error, :unsupported_harness}` for anything but
  Claude Code.

  One pending login per agent (`Platform.AgentHost.Reconciler`): it is bound
  to `actor` and to the calling process (or `opts[:caller]`, for a screen
  that waits for the host in a task of its own and must stay the login's
  owner), and a start by anyone else while it is pending is `{:error,
  :busy}`. Otherwise `{:error, :not_connected}`, `{:error, :timeout}`,
  `{:error, :refused}` when the host printed no URL, or
  `{:error, :host_outdated}` at once when the connected host predates Claude
  login (its hello lists no `claude_login` feature) and would never answer.

  The URL is returned to the caller only: it is never put in
  `Platform.AgentHost.State`, broadcast on the status topic, audited or
  logged.
  """
  @spec claude_login_start(map() | binary() | nil, Agent.t(), keyword()) ::
          {:ok, String.t()}
          | {:error,
             login_refusal() | :busy | :not_connected | :host_outdated | :timeout | :refused}
  def claude_login_start(actor, %Agent{} = agent, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @login_start_timeout_ms)

    with {:ok, actor_id} <- login_gate(actor, agent) do
      ref = new_ref()

      caller = Keyword.get(opts, :caller, self())

      result =
        await_claude_login(ref, timeout, fn ->
          Reconciler.claude_login_start(agent.id, actor_id, caller, ref)
        end)

      case result do
        {:ok, %{"result" => "url", "url" => url}} ->
          {:ok, url}

        other ->
          # No URL, no login: the next start begins clean.
          _ = Reconciler.claude_login_end(agent.id, ref)

          case other do
            {:error, reason} -> {:error, reason}
            {:ok, _} -> {:error, :refused}
          end
      end
    end
    |> log_login_failure(:claude_login_start, agent)
  end

  @doc """
  Hand `code`, the one the owner pasted from Anthropic's page, to `agent`'s
  pending login on the host, as `actor`, and wait for the outcome, which
  `claude auth status --json` on the host decides: `{:ok, %{account, plan}}`
  (the agent's unit then restarts, logged in), or `{:error, :bad_code |
  :no_subscription | :no_session | :failed | :timeout | :not_connected}`.
  `no_subscription` means the account has no Pro, Max, Team or Enterprise plan; the host has
  logged the agent out again.

  Refused like `claude_login_start/3`, and with `{:error, :no_session}` when no
  login is pending or `{:error, :forbidden}` when the pending login was
  started by another user or another process: a code goes only into the
  login its own caller started. The pending login ends with this call,
  whatever the outcome (the host's ends too), so a retry starts again.

  The code stays a `Platform.AgentHost.LoginCode` up to the channel push that
  serialises it. It passes through core's process for this one request to the
  agent host on the same install and is never stored, logged or broadcast; the
  reply does not carry it.
  """
  @spec claude_login_submit(map() | binary() | nil, Agent.t(), LoginCode.t(), keyword()) ::
          {:ok, %{account: String.t(), plan: String.t()}}
          | {:error,
             login_refusal()
             | :bad_code
             | :no_subscription
             | :no_session
             | :failed
             | :timeout
             | :not_connected}
  def claude_login_submit(actor, %Agent{} = agent, %LoginCode{} = code, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @login_submit_timeout_ms)

    with {:ok, actor_id} <- login_gate(actor, agent) do
      ref = new_ref()
      caller = Keyword.get(opts, :caller, self())

      result =
        await_claude_login(ref, timeout, fn ->
          Reconciler.claude_login_code(agent.id, actor_id, caller, ref, code)
        end)

      case result do
        {:ok, %{"result" => "ok", "account" => account, "plan" => plan}} ->
          # The host restarts the unit so it starts logged in; a logout left
          # the agent desired `stopped` (`claude_logout/3`), so the desire is
          # set back to running here, or the reconciler would stop it again.
          _ = start_agent(agent, by_person: true)
          {:ok, %{account: account, plan: plan}}

        {:ok, %{"result" => r}} when r in ["bad_code", "no_subscription", "no_session"] ->
          {:error, String.to_existing_atom(r)}

        {:ok, _} ->
          {:error, :failed}

        {:error, reason} ->
          {:error, reason}
      end
    end
    |> log_login_failure(:claude_login_submit, agent)
  end

  @doc """
  Log `agent` out of its Claude subscription, as `actor`: ends any pending
  login and runs `claude auth logout` as the agent. `:ok` once the host's
  `claude auth status` reads logged out, else `{:error, :failed | :timeout |
  :not_connected}`, or refused like `claude_login_start/3`.

  Logout does not touch the agent's unit on the host, so a running agent
  keeps its session until it restarts. With `stop: true` (the default) a
  successful logout is followed by `stop_agent/1`: the agent stays stopped
  until the next sign-in (`claude_login_submit/4` sets it running again).

  Not a restart: a logged-out Claude Code agent whose unit is up reads
  `running` to the host (the login prompt sits in its pane and nothing
  observes it), so a restart here made Connect your AI show "connected" and
  never offer the sign-in, and the chat found out only at the next reply.
  """
  @spec claude_logout(map() | binary() | nil, Agent.t(), keyword()) ::
          :ok | {:error, login_refusal() | :failed | :timeout | :not_connected | term()}
  def claude_logout(actor, %Agent{} = agent, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @logout_timeout_ms)

    with {:ok, _actor_id} <- login_gate(actor, agent) do
      ref = new_ref()

      case await_claude_login(ref, timeout, fn -> Reconciler.claude_logout(agent.id, ref) end) do
        {:ok, %{"result" => "ok"}} ->
          if Keyword.get(opts, :stop, true), do: stop_agent(agent), else: :ok

        {:ok, _} ->
          {:error, :failed}

        {:error, reason} ->
          {:error, reason}
      end
    end
    |> log_login_failure(:claude_logout, agent)
  end

  # Every refused or failed Claude login step leaves one warning line with the
  # agent and the reason, so "Burrow didn't answer" on a screen can be traced
  # (task 01a289c9). The reason only when it is an atom; never the URL, the
  # code, the host's reply or the actor.
  defp log_login_failure({:error, reason} = error, step, %Agent{id: agent_id}) do
    reason = if is_atom(reason), do: reason, else: :other
    Logger.warning("[AgentHost] #{step} failed agent_id=#{agent_id} reason=#{reason}")
    error
  end

  defp log_login_failure(result, _step, _agent), do: result

  defp login_gate(actor, agent) do
    with %Platform.Agents.AgentRuntime{harness: harness} <-
           NativeAgents.get_managed_runtime(agent) || {:error, :not_managed},
         true <- NativeAgents.can_manage?(actor, agent) || {:error, :forbidden},
         true <- harness == "claude_code" || {:error, :unsupported_harness} do
      {:ok, actor_id(actor)}
    end
  end

  defp actor_id(id) when is_binary(id), do: id
  defp actor_id(%{id: id}) when is_binary(id), do: id

  defp new_ref, do: Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  # The ref'd request/reply pattern `check_auth/2` uses, on `reply_topic/1`.
  defp await_claude_login(ref, timeout, send_fun) do
    topic = reply_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with :ok <- send_fun.() do
        receive do
          {:agent_host_claude_login, ^ref, reply} -> {:ok, reply}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc "True when the connected host advertised `full_root` in its hello."
  @spec full_root?() :: boolean()
  def full_root?, do: match?(%{full_root: true}, host())

  @doc """
  Send the host a command and wait for its `host.reply` (task 01a17b10 stage
  3): `{:ok, result_map}`. Used by the admin tools for `host.env_names` and
  `host.admin`.
  """
  @spec host_call(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, :not_connected | :timeout}
  def host_call(event, payload, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @logs_timeout_ms)
    ref = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    topic = reply_topic(ref)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, topic)

    try do
      with :ok <- Reconciler.host_call(event, Map.put(payload, "ref", ref)) do
        receive do
          {:agent_host_reply, ^ref, result} -> {:ok, result}
        after
          timeout -> {:error, :timeout}
        end
      end
    after
      Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
    end
  end

  @doc false
  def reply_topic(ref), do: "agent_host:reply:" <> ref

  @doc "Subscribe the caller to observed-state changes."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Platform.PubSub, Reconciler.status_topic())

  defp by_person?(opts), do: Keyword.get(opts, :by_person, false)

  defp set_and_converge(agent, desired, by_person \\ false) do
    with {:ok, _runtime} <- NativeAgents.set_desired_state(agent, desired) do
      case Reconciler.converge(agent.id, by_person) do
        # The desire is recorded; a host that connects later converges it.
        {:error, :not_connected} -> :ok
        other -> other
      end
    end
  end
end
