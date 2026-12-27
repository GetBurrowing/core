defmodule Platform.Test.AnthropicBodyStub do
  @moduledoc """
  Runs a caller through the REAL `Platform.Agents.Providers.Anthropic`
  adapter with its HTTP stubbed by `Req.Test`, so a test can assert the
  request body the adapter actually builds (`thinking`, `output_config`,
  `max_tokens`) rather than the opts handed to a stub provider.

  Every request sends `{:anthropic_body, decoded_body}` to the process that
  called `stub!/2`. Application env is changed, so tests using it must be
  `async: false`. Every change is restored on exit.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Platform.Agents.Agent
  alias Platform.Agents.Providers.Anthropic
  alias Platform.Repo
  alias Platform.Vault

  @doc "Point the provider-module seam `env_key` at the real Anthropic adapter."
  @spec route!(atom()) :: :ok
  def route!(env_key) when is_atom(env_key), do: put_env!(env_key, Anthropic)

  @doc """
  Stub the adapter's HTTP under `name`, answering every request with one
  text block `text`.
  """
  @spec stub!(atom(), String.t()) :: :ok
  def stub!(name, text) when is_atom(name) and is_binary(text) do
    pid = self()

    Req.Test.stub(name, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(pid, {:anthropic_body, Jason.decode!(raw)})

      Req.Test.json(conn, %{
        "content" => [%{"type" => "text", "text" => text}],
        "stop_reason" => "end_turn",
        "usage" => %{}
      })
    end)

    put_env!(:anthropic_req_client, Req.new(plug: {Req.Test, name}, retry: false))
  end

  @doc """
  Give an (external) agent `model` and a `vault_key` that resolves for it,
  so `Platform.Agents.ToollessChat` hands the adapter an api key.
  """
  @spec claude!(Agent.t(), String.t()) :: Agent.t()
  def claude!(%Agent{} = agent, model) when is_binary(model) do
    slug = "anthropic-body-#{System.unique_integer([:positive])}"
    agent = agent |> Ecto.Changeset.change(model: model, vault_key: slug) |> Repo.update!()
    {:ok, _} = Vault.put(slug, :api_key, "test-key-#{slug}", scope: {:agent, agent.id})
    agent
  end

  defp put_env!(key, value) do
    prev = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:platform, key, v)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end
end
