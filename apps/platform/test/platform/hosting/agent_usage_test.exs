defmodule Platform.Hosting.AgentUsageTest do
  @moduledoc """
  Metered agent usage (task 01a22e24 stage 3): when an install may offer it,
  the gateway's model offer, and `NativeAgents.create/3` for a metered
  agent (metadata, model check, `brk_` relay key stored hashed).

  The link state is read through the seam `Platform.Hosting.AgentUsage.Gateway`
  (stubbed by `GatewayStub`; `Gateway.Live`, step 2's GatewayRoute and
  CloudLink, is exercised in its own describe). Secrets are compared by sha256 prefix only.

  Mutant this names:

    * make `metered_available?/0` true without the Burrow Cloud link ->
      "self-host never offers metered usage" goes red.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures

  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Hosting.AgentUsage
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Vault

  describe "metered_available?/0" do
    test "self-host never offers metered usage" do
      unlink!()

      refute AgentUsage.metered_available?()
      assert AgentUsage.models() == {:error, :unavailable}
      assert AgentUsage.usage() == {:error, :unavailable}
      assert AgentUsage.balance() == {:error, :unavailable}
      assert AgentUsage.model(model()) == nil

      # Even with credits and a token somehow present, no link means no offer.
      GatewayStub.set(%{GatewayStub.linked() | linked: false})
      refute AgentUsage.metered_available?()
      assert AgentUsage.models() == {:error, :unavailable}

      refute_received {:gateway_get, _, _}

      # Positive control: the same calls on a linked install do reach the gateway.
      link!()
      assert AgentUsage.metered_available?()
      assert {:ok, [_ | _]} = AgentUsage.models()
      assert_received {:gateway_get, "/api/gateway/v1/models", _}
    end

    test "is false with credits off, usage suspended or no token held" do
      for overrides <- [
            %{agent_credits: false},
            %{ai_usage_suspended: true},
            %{token: nil}
          ] do
        link!(overrides)
        refute AgentUsage.metered_available?(), inspect(Map.keys(overrides))
      end

      link!()
      assert AgentUsage.metered_available?()
    end
  end

  describe "models/0" do
    test "reads the gateway with the held bgw_ token, server-side, and caches it" do
      state = link!()

      assert {:ok, models} = AgentUsage.models()
      assert Enum.map(models, & &1["model"]) == ["fake-claude", "fake-claude-big"]
      assert_received {:gateway_get, "/api/gateway/v1/models", auth}
      assert auth == fp(state.token)

      assert {:ok, ^models} = AgentUsage.models()
      refute_received {:gateway_get, _, _}

      assert %{"label" => "Fake Claude"} = AgentUsage.model("fake-claude")
      assert AgentUsage.model("not-offered") == nil
    end

    test "a failed read is an error, never a stale or invented list" do
      link!()

      Req.Test.stub(AgentUsage, fn conn -> Plug.Conn.send_resp(conn, 503, "{}") end)
      assert AgentUsage.models() == {:error, :gateway_error}
      assert AgentUsage.usage() == {:error, :gateway_error}
    end
  end

  describe "estimate_millicredits/3" do
    test "prices each token kind at the model's marked-up per-million price" do
      [model | _] = models_body()["models"]

      usage = %{
        "input_tokens" => 1_000,
        "output_tokens" => 2_000,
        "cache_creation_input_tokens" => 0,
        "cache_read_input_tokens" => 10_000
      }

      # micros: 1000*3.75 + 2000*18.75 + 10000*0.375 = 3750 + 37500 + 3750 = 45_000
      # at 1_000_000 micros a credit: 45 millicredits
      assert AgentUsage.estimate_millicredits(usage, model, 1_000_000) == 45
      assert AgentUsage.estimate_millicredits(%{}, model, 1_000_000) == 0
      assert AgentUsage.estimate_millicredits(usage, nil, 1_000_000) == 0
    end
  end

  describe "NativeAgents.create/3 with usage: :metered" do
    test "stores the usage metadata and a brk_ relay key hashed in the Vault" do
      link!()
      owner = user!("owner")

      {:ok, agent, runtime} =
        NativeAgents.create(owner.id, %{name: "Ada", usage: :metered, model: "fake-claude"})

      assert runtime.harness == "claude_code"

      assert %{"mode" => "metered", "model" => "fake-claude", "key_id" => key_id} =
               agent.metadata["usage"]

      assert byte_size(key_id) == 16

      [cred] = Enum.filter(Vault.list(scope: {:agent, agent.id}), &(&1.slug == RelayKey.slug()))
      assert cred.slug == "llm-relay-key"

      # The stored value is a 64-hex sha256, never a brk_ key.
      {:ok, stored} =
        Vault.get(RelayKey.slug(), scope: {:agent, agent.id}, accessor: {:agent, agent.id})

      assert stored =~ ~r/\A[0-9a-f]{64}\z/
      refute String.starts_with?(stored, "brk_")
    end

    test "a minted key verifies for its agent only; a re-mint retires the old key" do
      link!()
      owner = user!("owner")
      {ada, _} = metered_agent!(owner, "Ada")
      {bo, _} = metered_agent!(owner, "Bo")

      {:ok, key1, _} = RelayKey.mint(ada)
      assert "brk_" <> _ = key1
      assert {:ok, %Agent{id: id}} = RelayKey.verify(key1)
      assert id == ada.id

      {:ok, key2, _} = RelayKey.mint(ada)
      assert RelayKey.verify(key1) == :error
      assert {:ok, %Agent{id: ^id}} = RelayKey.verify(key2)

      {:ok, bo_key, _} = RelayKey.mint(bo)
      assert {:ok, %Agent{id: bo_id}} = RelayKey.verify(bo_key)
      assert bo_id == bo.id

      assert RelayKey.verify("brk_" <> String.duplicate("A", 43)) == :error
      assert RelayKey.verify("sk-ant-x") == :error
      assert RelayKey.verify(nil) == :error

      :ok = RelayKey.revoke(ada)
      assert RelayKey.verify(key2) == :error
    end

    test "refused unless metered usage is available and the model is offered" do
      owner = user!("owner")

      unlink!()

      assert NativeAgents.create(owner.id, %{name: "Ada", usage: :metered, model: "fake-claude"}) ==
               {:error, :metered_unavailable}

      link!()

      assert NativeAgents.create(owner.id, %{name: "Ada", usage: :metered, model: "gpt-x"}) ==
               {:error, :unknown_model}

      assert NativeAgents.create(owner.id, %{
               name: "Ada",
               usage: :metered,
               model: "fake-claude",
               harness: "codex"
             }) == {:error, :unsupported_harness}

      refute Repo.exists?(from(a in Agent, where: a.name == "Ada"))
    end

    test "without usage, create is today's: no usage metadata, no relay key" do
      link!()
      owner = user!("owner")
      {:ok, agent, _} = NativeAgents.create(owner.id, %{name: "Plain", harness: "claude_code"})

      refute Map.has_key?(agent.metadata || %{}, "usage")
      refute Enum.any?(Vault.list(scope: {:agent, agent.id}), &(&1.slug == RelayKey.slug()))
    end
  end

  describe "the seam's production implementation (step 2's GatewayRoute and CloudLink)" do
    alias Platform.Hosting.AgentUsage.Gateway
    alias Platform.Hosting.GatewayRoute

    setup do
      saved_link = Application.fetch_env(:platform, :burrow_cloud_link)
      saved_usage = Application.fetch_env(:platform, Platform.Hosting.AgentUsage)
      GatewayRoute.reset_cache()

      on_exit(fn ->
        for {key, saved} <- [
              {:burrow_cloud_link, saved_link},
              {Platform.Hosting.AgentUsage, saved_usage}
            ] do
          case saved do
            {:ok, value} -> Application.put_env(:platform, key, value)
            :error -> Application.delete_env(:platform, key)
          end
        end

        GatewayRoute.reset_cache()
        AgentUsage.reset_cache()
      end)

      Application.put_env(:platform, Platform.Hosting.AgentUsage, gateway: Gateway.Live)
      :ok
    end

    test "Live reads the link and route step 2 applied; self-host stays off" do
      assert Gateway.impl() == Gateway.Live
      token = "bgw_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

      {:ok, _} =
        GatewayRoute.apply_link(%{
          "agent_credits" => true,
          "ai_usage_suspended" => false,
          "gateway" => %{"base_url" => "https://cloud.test/api/gateway/v1", "token" => token}
        })

      # Credits on and a token held, but no link configured: a self-hosted
      # install's answer.
      Application.delete_env(:platform, :burrow_cloud_link)
      refute Gateway.Live.linked?()
      refute AgentUsage.metered_available?()

      Application.put_env(:platform, :burrow_cloud_link,
        url: "https://cloud.test",
        token: "bcl_test-link-token"
      )

      assert Gateway.Live.linked?()

      assert Gateway.Live.entitlement() == %{
               agent_credits: true,
               ai_usage_suspended: false,
               token_held: true,
               billing_mode: "prepaid",
               credit_purchase: nil,
               support_contact: nil
             }

      {:ok, _} =
        GatewayRoute.apply_link(%{
          "agent_credits" => true,
          "billing_mode" => "postpaid",
          "gateway" => %{"base_url" => "https://cloud.test/api/gateway/v1", "token" => token}
        })

      # The link's billing mode crosses the seam (task 01a22918 stage 5).
      assert Gateway.Live.entitlement().billing_mode == "postpaid"
      assert {:gateway, "https://cloud.test/api/gateway/v1", held} = Gateway.Live.resolve()
      assert fp(held) == fp(token)
      assert AgentUsage.metered_available?()

      :ok = Gateway.Live.record_refusal(:monthly_cap_reached, %{"mode" => "postpaid"})
      assert %{code: :monthly_cap_reached, mode: "postpaid"} = GatewayRoute.last_refusal()
      :ok = Gateway.Live.clear_refusal()
      assert GatewayRoute.last_refusal() == nil

      {:ok, _} = GatewayRoute.apply_link(%{"agent_credits" => true, "ai_usage_suspended" => true})
      refute AgentUsage.metered_available?()

      {:ok, :off} = GatewayRoute.apply_link(%{"agent_credits" => false})
      assert Gateway.Live.resolve() == :none
      refute AgentUsage.metered_available?()
    end
  end
end
