defmodule Platform.AgentUsageFixtures do
  @moduledoc """
  Fixtures for metered native agents (task 01a22e24 stage 3): a linked
  install through `Platform.Hosting.AgentUsage.GatewayStub`, a stubbed
  gateway `/models`, users and metered agents. Callers are `async: false`
  (the gateway stub's state is global).
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Platform.Accounts.User
  alias Platform.AgentHost.Reconciler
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

  @doc """
  `models_body/0` plus the providers of task 01a22e45: `fake-gpt` (OpenAI,
  wire `openai_responses`), `fakelab/fake-model` (OpenRouter, typical) and
  `fake-weird` (a wire core has no harness for).
  """
  def codex_models_body do
    body = models_body()

    extra = [
      %{
        "provider" => "openai",
        "provider_label" => "OpenAI",
        "wire" => "openai_responses",
        "lab" => nil,
        "typical" => false,
        "model" => "fake-gpt",
        "label" => "Fake GPT",
        "good_for" => "Everyday chat",
        "is_default" => false,
        "short_reply_charged_micros" => "1000",
        # $1 / $0.10 cached / $4 per million at cost, x 1.25
        "price_per_million_micros" => %{
          "input_token" => "1250000",
          "cache_read_token" => "125000",
          "output_token" => "5000000"
        }
      },
      %{
        "provider" => "openrouter",
        "provider_label" => "OpenRouter",
        "wire" => "openai_responses",
        "lab" => "Fakelab",
        "typical" => true,
        "model" => "fakelab/fake-model",
        "label" => "Fake Model",
        "good_for" => "Other labs",
        "is_default" => false,
        "short_reply_charged_micros" => "500",
        "price_per_million_micros" => %{"input_token" => "625000", "output_token" => "2500000"}
      },
      %{
        "provider" => "elsewhere",
        "provider_label" => "Elsewhere",
        "wire" => "carrier_pigeon",
        "model" => "fake-weird",
        "label" => "Fake Weird",
        "is_default" => false,
        "price_per_million_micros" => %{"input_token" => "1", "output_token" => "1"}
      }
    ]

    %{body | "models" => body["models"] ++ extra}
  end

  @doc """
  `codex_models_body/0` plus three models on Google's wire (task 01a29ad3).
  The names are only data: nothing in core knows them.
  """
  def gemini_models_body do
    body = codex_models_body()

    extra =
      for {model, label} <- [
            {"gemini-helium", "Gemini Helium"},
            {"gemini-4-neon", "Gemini 4 Neon"},
            {"gemini-4-carbon", "Gemini 4 Carbon"}
          ] do
        %{
          "provider" => "google",
          "provider_label" => "Google",
          "wire" => "gemini_generate_content",
          "lab" => nil,
          "typical" => false,
          "model" => model,
          "label" => label,
          "good_for" => "Everyday chat",
          "is_default" => false,
          "short_reply_charged_micros" => "1000",
          # Made-up prices: $1 / $0.10 cached / $4 per million, x 1.25
          "price_per_million_micros" => %{
            "input_token" => "1250000",
            "cache_read_token" => "125000",
            "output_token" => "5000000"
          }
        }
      end

    %{body | "models" => body["models"] ++ extra}
  end

  @doc "`link!/0` with the gateway's `/models` answering `gemini_models_body/0`."
  def link_gemini!(overrides \\ %{}), do: link_codex!(overrides, gemini_models_body())

  @doc """
  Connect an agent host that lists `features` in its hello. Every command core
  sends it reaches the test as `{:host_push, event, payload}`. It goes away with
  `disconnect_host!/1`, or at the end of the test.
  """
  def agent_host!(features \\ ["claude_login", "gemini_wire"], agents \\ []) do
    test_pid = self()

    pid =
      spawn(fn ->
        hello = %{"profile" => "full_machine", "features" => features}
        :ok = Reconciler.host_joined(self(), hello)
        :ok = Reconciler.inventory(self(), %{"profile" => "full_machine", "agents" => agents})
        send(test_pid, {:host_up, self()})
        host_loop(test_pid)
      end)

    on_exit(fn -> disconnect_host!(pid) end)

    receive do
      {:host_up, ^pid} -> pid
    after
      5_000 -> raise "the agent host did not connect"
    end
  end

  @doc "The host reports one agent's state, as `agent.state` does."
  def host_reports!(pid, agent_id, state, detail \\ nil) do
    ref = make_ref()

    send(
      pid,
      {:report, self(), ref, %{"agent_id" => agent_id, "state" => state, "detail" => detail}}
    )

    receive do
      {^ref, result} -> result
    after
      5_000 -> raise "the agent host did not report"
    end
  end

  def disconnect_host!(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, _, _} -> :ok
    after
      5_000 -> raise "the agent host did not stop"
    end
  end

  defp host_loop(test_pid) do
    receive do
      {:agent_host_push, event, payload} ->
        send(test_pid, {:host_push, event, payload})

      {:report, from, ref, payload} ->
        send(from, {ref, Reconciler.agent_state(self(), payload)})

      _ ->
        :ok
    end

    host_loop(test_pid)
  end

  @doc """
  A metered native agent on `model` (default `gemini-4-carbon`; link with
  `link_gemini!/0`, and have an `agent_host!/0` connected).
  """
  def metered_gemini_agent!(owner, name \\ "Gem", model \\ "gemini-4-carbon") do
    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})

    {agent, runtime}
  end

  @doc "`link!/0` with the gateway's `/models` answering `codex_models_body/0`."
  def link_codex!(overrides \\ %{}, models \\ codex_models_body()) do
    state = link!(overrides)
    test_pid = self()

    Req.Test.stub(AgentUsage, fn conn ->
      send(test_pid, {:gateway_get, conn.request_path, auth_fp(conn)})

      case conn.request_path do
        "/api/gateway/v1/models" ->
          Req.Test.json(conn, models)

        "/api/gateway/v1/balance" ->
          Req.Test.json(conn, %{"used_pct" => 0, "monthly_limit_millicredits" => 50_000})

        "/api/gateway/v1/usage" ->
          Req.Test.json(conn, %{"by_agent" => []})

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    state
  end

  @doc "A metered native agent on `model` (default `fake-gpt`; link with `link_codex!/0`)."
  def metered_codex_agent!(owner, name \\ "Gpt", model \\ "fake-gpt") do
    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})

    {agent, runtime}
  end

  @doc "A metered native agent on `fake-claude` (the install must be linked)."
  def metered_agent!(owner, name \\ "Ada") do
    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: name, usage: :metered, model: @model})

    {agent, runtime}
  end
end
