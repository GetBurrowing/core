defmodule Platform.AgentHost.State do
  @moduledoc """
  OBSERVED state of native agents, as the install's agent host last reported
  it (task 01a10322 stage 2). ETS, ephemeral, rebuilt from `host.inventory`
  every time a host joins.

  Desired state lives in Postgres (`agent_runtimes.desired_state`) because a
  person chose it. Observed state lives here because it is only ever a copy of
  what the host says: when the host goes away the copy is wrong, so the table
  is cleared rather than left to look authoritative.

  One row per agent:

      {agent_id, %{state: observed(), detail: String.t() | nil,
                   files_applied: term(), profile: String.t() | nil,
                   login_code: String.t() | nil, device_url: String.t() | nil,
                   login_kind: login_kind() | nil,
                   observed_at: DateTime.t()}}

  There is deliberately no Claude login page or login code here (task
  01a17b10, kept by task 01a1b365): a `needs_login` Claude agent is a state
  and a step name only. The owner's Claude sign-in URL and pasted code travel
  only in the ref'd request and reply of `Platform.AgentHost.claude_login_start/3`
  and `claude_login_submit/4`, never through this table.

  The one login value kept is Codex's DEVICE login (task 01a10315 stage 4):
  `login_code` and `device_url` are set only for step `device_code`, when the
  URL is on auth.openai.com and the code matches `^[A-Z0-9-]{4,16}$`
  (`Platform.AgentHost.Reconciler`). They are only ever DISPLAYED to the
  agent's owner, who enters the code on OpenAI's own page; nothing in Burrow
  sends either back to the host or the agent, and the code grants nothing
  until that person approves it there.

  `login_kind` says which login a RUNNING Codex agent has (task 01a2a006), so
  that a screen calls it a ChatGPT login only when the host has seen one. Nil in
  every other state, for every other harness, and from a host older than that.

  plus one `{:__host__, %{profile, connected_at}}` row for the connected host.

  The table is created by `Platform.AgentHost.Reconciler`, which owns it for
  its lifecycle. Reads run in the caller's process.
  """

  @table :platform_agent_host_state
  @host_key :__host__

  @observed ~w(starting running stopped crashed needs_login)a
  @login_kinds ~w(relay chatgpt api_key unknown)a

  @type observed :: :starting | :running | :stopped | :crashed | :needs_login
  @type login_kind :: :relay | :chatgpt | :api_key | :unknown
  @type entry :: %{
          state: observed(),
          detail: String.t() | nil,
          files_applied: term(),
          files_drifted: [String.t()] | nil,
          profile: String.t() | nil,
          login_code: String.t() | nil,
          device_url: String.t() | nil,
          login_kind: login_kind() | nil,
          observed_at: DateTime.t()
        }

  @doc false
  def table, do: @table

  @doc "Create the table. Called once, by the Reconciler, which owns it."
  @spec init_table() :: :ok
  def init_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    end

    :ok
  end

  @doc "Every state an agent can be observed in."
  @spec observed_states() :: [observed()]
  def observed_states, do: @observed

  @doc """
  Parse a state string sent by the host. Unknown strings are refused rather
  than turned into atoms.
  """
  @spec parse_state(term()) :: {:ok, observed()} | :error
  def parse_state(value) when is_atom(value) and value in @observed, do: {:ok, value}

  def parse_state(value) when is_binary(value) do
    case Enum.find(@observed, &(Atom.to_string(&1) == value)) do
      nil -> :error
      state -> {:ok, state}
    end
  end

  def parse_state(_), do: :error

  @doc "The login kind a host sent, as an atom, or nil for any other value. Never makes an atom."
  @spec parse_login_kind(term()) :: login_kind() | nil
  def parse_login_kind(value), do: Enum.find(@login_kinds, &(Atom.to_string(&1) == value))

  @doc "The observed entry for `agent_id`, or nil when nothing has been reported."
  @spec get(binary()) :: entry() | nil
  def get(agent_id) when is_binary(agent_id) do
    case safe_lookup(agent_id) do
      [{^agent_id, entry}] -> entry
      _ -> nil
    end
  end

  @doc "Every observed agent entry, keyed by agent id."
  @spec all() :: %{binary() => entry()}
  def all do
    if :ets.whereis(@table) == :undefined do
      %{}
    else
      @table
      |> :ets.tab2list()
      |> Enum.reject(fn {key, _} -> key == @host_key end)
      |> Map.new()
    end
  end

  @doc "Record one agent's observed state."
  @spec put(binary(), observed(), map()) :: entry()
  def put(agent_id, state, attrs \\ %{}) when is_binary(agent_id) and state in @observed do
    entry = %{
      state: state,
      detail: Map.get(attrs, :detail),
      files_applied: Map.get(attrs, :files_applied),
      files_drifted: Map.get(attrs, :files_drifted),
      profile: Map.get(attrs, :profile) || host_profile(),
      login_code: Map.get(attrs, :login_code),
      device_url: Map.get(attrs, :device_url),
      login_kind: Map.get(attrs, :login_kind),
      observed_at: Map.get(attrs, :observed_at) || DateTime.utc_now()
    }

    :ets.insert(@table, {agent_id, entry})
    entry
  end

  @doc "Record the connected host."
  @spec put_host(map()) :: :ok
  def put_host(host) when is_map(host) do
    :ets.insert(@table, {@host_key, host})
    :ok
  end

  @doc "The connected host's record, or nil."
  @spec host() :: map() | nil
  def host do
    case safe_lookup(@host_key) do
      [{@host_key, host}] -> host
      _ -> nil
    end
  end

  @doc "Forget everything: the host is gone, so nothing here is true any more."
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc "Forget every agent row but keep the host row (before an inventory)."
  @spec clear_agents() :: :ok
  def clear_agents do
    if :ets.whereis(@table) != :undefined do
      :ets.select_delete(@table, [{{:"$1", :_}, [{:"=/=", :"$1", @host_key}], [true]}])
    end

    :ok
  end

  defp host_profile do
    case host() do
      %{profile: profile} -> profile
      _ -> nil
    end
  end

  defp safe_lookup(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end
end
