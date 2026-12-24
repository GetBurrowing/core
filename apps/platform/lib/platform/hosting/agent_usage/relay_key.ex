defmodule Platform.Hosting.AgentUsage.RelayKey do
  @moduledoc """
  A metered agent's own key to core's LLM relay (task 01a22e24 stage 3):
  `brk_` + 32 random bytes (url-safe base64), the ONLY credential a metered
  agent holds. It spends through `PlatformWeb.AgentLlmRelayController` and
  the per-agent guard, never directly at the usage gateway.

  ## Storage

  Only the key's sha256 is kept, encrypted in the Vault (scope `{:agent,
  id}`, slug `llm-relay-key`). A non-secret lookup id (the first 16 hex of
  that hash) sits in `agent.metadata["usage"]["key_id"]` so a presented key
  finds its agent without scanning; the full hash is then compared in
  constant time.

  ## Lifecycle

  Minted at `NativeAgents.create/3` and minted AGAIN at every start
  (`NativeLogin.start_env/1`), exactly like the runtime token: the new key
  replaces the old one, so no key outlives the process it was handed to.
  `revoke/1` drops it, when the agent leaves credits
  (`NativeAgents.leave_credits/1`); an agent that is not active, not
  install-managed or no longer metered is refused whatever key it presents.
  """

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.{Agent, NativeAgents, NativeLogin}
  alias Platform.Repo
  alias Platform.Vault

  @slug "llm-relay-key"
  @prefix "brk_"

  @doc "The Vault slug the key's hash is stored under."
  def slug, do: @slug

  @doc """
  Mint a fresh key for `agent`, replacing any earlier one. Returns
  `{:ok, key, agent}` with the agent's metadata updated; the key itself is
  returned to the caller only and never stored or logged.

  `{:error, :not_on_credits}`, storing nothing, when the agent's row is not on
  credits (any more): the struct a caller holds may predate the switch.
  """
  @spec mint(Agent.t()) :: {:ok, String.t(), Agent.t()} | {:error, term()}
  def mint(%Agent{} = agent) do
    key = @prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    hash = hash(key)

    Repo.transaction(fn ->
      with %Agent{} = agent <- NativeAgents.lock_row(agent) || {:error, :not_found},
           true <- NativeLogin.metered?(agent) || {:error, :not_on_credits},
           :ok <- store(agent, hash),
           {:ok, agent} <- put_key_id(agent, key_id(hash)) do
        agent
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, agent} -> {:ok, key, agent}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Drop `agent`'s key: any key it held stops working at once."
  @spec revoke(Agent.t()) :: :ok | {:error, term()}
  def revoke(%Agent{} = agent) do
    case Vault.delete(@slug, scope: {:agent, agent.id}, accessor: {:agent, agent.id}) do
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The agent a presented key belongs to: `{:ok, agent}` for a live,
  install-managed, metered agent whose stored hash matches, else
  `:error`. Constant-time on the hash. Metered is `NativeLogin.metered?/1`,
  the predicate `NativeLogin.start_env/1` hands the key out by.
  """
  @spec verify(String.t() | nil) :: {:ok, Agent.t()} | :error
  def verify(@prefix <> _ = presented) when byte_size(presented) <= 128 do
    hash = hash(presented)
    id = key_id(hash)

    with [%Agent{} = agent] <- by_key_id(id),
         {:ok, stored} <-
           Vault.get(@slug, scope: {:agent, agent.id}, accessor: {:agent, agent.id}),
         true <- Plug.Crypto.secure_compare(stored, hash),
         "active" <- agent.status,
         true <- NativeAgents.managed?(agent),
         true <- NativeLogin.metered?(agent) do
      {:ok, agent}
    else
      _ -> :error
    end
  end

  def verify(_), do: :error

  @doc "A sha256 prefix of a key, safe in logs and test assertions."
  @spec fingerprint(String.t()) :: String.t()
  def fingerprint(key) when is_binary(key), do: key |> hash() |> binary_part(0, 12)

  defp hash(key), do: :sha256 |> :crypto.hash(key) |> Base.encode16(case: :lower)

  defp key_id(hash), do: binary_part(hash, 0, 16)

  defp by_key_id(id) do
    Repo.all(
      from(a in Agent,
        where: fragment("?->'usage'->>'key_id'", a.metadata) == ^id,
        limit: 2
      )
    )
  end

  defp store(agent, hash) do
    opts = [scope: {:agent, agent.id}, accessor: {:agent, agent.id}]

    result =
      case Vault.rotate(@slug, hash, opts) do
        {:error, :not_found} ->
          Vault.put(@slug, :token, hash,
            scope: {:agent, agent.id},
            provider: "burrow",
            name: "LLM relay key (sha256)"
          )

        other ->
          other
      end

    case result do
      {:ok, _} -> :ok
      {:error, %Ecto.Changeset{}} -> {:error, :not_saved}
      {:error, reason} -> {:error, reason}
    end
  end

  # `agent` is the locked row, so a guard pause written meanwhile is kept.
  defp put_key_id(agent, id) do
    agent
    |> Agent.changeset(%{metadata: put_in(agent.metadata, ["usage", "key_id"], id)})
    |> Repo.update()
  end
end
