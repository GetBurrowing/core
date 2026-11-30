defmodule Platform.AgentUsageFixtures do
  @moduledoc """
  Fixtures for metered native agents (task 01a22e24 stage 3): a linked
  install through `Platform.Hosting.AgentUsage.GatewayStub`, a stubbed
  gateway `/models`, users and metered agents. Callers are `async: false`
  (the gateway stub's state is global).
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Platform.Accounts.User
  alias Platform.Agents.NativeAgents
  alias Platform.Hosting.AgentUsage
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Repo

  @model "fake-claude"

  def model, do: @model

  @doc "The gateway's `/models` answer, two models, `fake-claude` default."
  def models_body do
    %{
      "default_model" => @model,
      "models" => [
        %{
          "provider" => "anthropic",
          "model" => @model,
          "label" => "Fake Claude",
          "good_for" => "Everyday chat",
          "is_default" => true,
          "short_reply_charged_micros" => "1250",
          # $3 / $15 per million at cost, x 1.25
          "price_per_million_micros" => %{
            "input_token" => "3750000",
            "output_token" => "18750000",
            "cache_write_token" => "4687500",
            "cache_read_token" => "375000"
          }
        },
        %{
          "provider" => "anthropic",
          "model" => "fake-claude-big",
          "label" => "Fake Claude Big",
          "good_for" => "Hard problems",
          "is_default" => false,
          "short_reply_charged_micros" => "6250",
          "price_per_million_micros" => %{
            "input_token" => "18750000",
            "output_token" => "93750000"
          }
        }
      ]
    }
  end

  @doc """
  Link the install (credits on, a bgw_ token held) and stub the gateway's
  GET endpoints. Every gateway GET sends `{:gateway_get, path,
  authorization_sha256_prefix}` to the test process. Returns the stub state.
  """
  def link!(
        overrides \\ %{},
        balance \\ %{"used_pct" => 0, "monthly_limit_millicredits" => 50_000}
      ) do
    state = GatewayStub.linked(overrides)
    GatewayStub.set(state)
    AgentUsage.reset_cache()
    test_pid = self()

    Req.Test.stub(AgentUsage, fn conn ->
      send(test_pid, {:gateway_get, conn.request_path, auth_fp(conn)})

      case conn.request_path do
        "/api/gateway/v1/models" -> Req.Test.json(conn, models_body())
        "/api/gateway/v1/balance" -> Req.Test.json(conn, balance)
        "/api/gateway/v1/usage" -> Req.Test.json(conn, %{"by_agent" => []})
        _ -> Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    on_exit(fn ->
      GatewayStub.reset()
      AgentUsage.reset_cache()
    end)

    state
  end

  @doc "Unlinked (self-host); stubbed gateway records any call it gets."
  def unlink! do
    GatewayStub.reset()
    AgentUsage.reset_cache()
    test_pid = self()

    Req.Test.stub(AgentUsage, fn conn ->
      send(test_pid, {:gateway_get, conn.request_path, auth_fp(conn)})
      Req.Test.json(conn, models_body())
    end)

    on_exit(fn -> AgentUsage.reset_cache() end)
    :ok
  end

  def auth_fp(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] -> fp(token)
      _ -> nil
    end
  end

  @doc "sha256 prefix (12 hex), the only form a secret is compared in."
  def fp(secret), do: Platform.Hosting.AgentUsage.Gateway.fingerprint(secret)

  def user!(label \\ "user") do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "agent-usage-#{label}-#{n}@example.com",
      name: "Agent usage #{label} #{n}",
      oidc_sub: "oidc-agent-usage-#{label}-#{n}"
    })
  end

  @doc "A metered native agent on `fake-claude` (the install must be linked)."
  def metered_agent!(owner, name \\ "Ada") do
    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: name, usage: :metered, model: @model})

    {agent, runtime}
  end
end
