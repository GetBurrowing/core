defmodule Platform.Hosting.GatewayRouteTest do
  @moduledoc """
  `Platform.Hosting.GatewayRoute` (task 01a22918 stage 1): the route a
  hosted install's metered AI traffic takes, from Burrow Cloud's last link
  answer and the install's own key; persisted in the vault so a restart
  with the cloud down keeps it.

  `async: false`: the route's cache is a node-wide `:persistent_term` and the
  own-key endpoint is application env.
  """

  use Platform.DataCase, async: false

  alias Platform.Hosting.GatewayRoute

  @token "bgw_route-test-token-5f4e3d2c1b0a"
  @other_token "bgw_route-test-token-rotated-99"
  @gateway "https://gateway.route.test/api/gateway/v1"
  @own "https://own-stt.route.test/v1"
  @own_key "own-stt-key-route-test-0a1b2c"

  setup do
    saved = Application.fetch_env(:platform, :meetings_stt_customer)
    Application.delete_env(:platform, :meetings_stt_customer)
    GatewayRoute.reset_cache()

    on_exit(fn ->
      case saved do
        {:ok, value} -> Application.put_env(:platform, :meetings_stt_customer, value)
        :error -> Application.delete_env(:platform, :meetings_stt_customer)
      end

      GatewayRoute.reset_cache()
    end)

    :ok
  end

  defp own_key!,
    do:
      Application.put_env(:platform, :meetings_stt_customer, %{base_url: @own, api_key: @own_key})

  defp link(on?, token \\ @token) do
    %{
      "agent_credits" => on?,
      "support_credits" => false,
      "ai_usage_suspended" => false,
      "gateway" => %{"base_url" => @gateway, "token" => token}
    }
  end

  test "nothing applied and no own key: no route" do
    assert GatewayRoute.current() == :none
    refute GatewayRoute.entitlement().token_held
  end

  test "credits on with a token: the gateway, with that token" do
    assert {:ok, {:stored, fp}} = GatewayRoute.apply_link(link(true))
    assert fp == GatewayRoute.fingerprint(@token)
    assert GatewayRoute.current() == {:gateway, @gateway}
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
  end

  test "credits on beat the own key; credits off fall to it" do
    own_key!()
    assert {:ok, {:stored, _}} = GatewayRoute.apply_link(link(true))
    assert GatewayRoute.current() == {:gateway, @gateway}

    assert {:ok, :off} = GatewayRoute.apply_link(link(false))
    assert GatewayRoute.resolve() == {:customer, @own, @own_key}
  end

  test "credits off with a customer key routes to the customer endpoint, never a bgw_ token" do
    own_key!()
    {:ok, _} = GatewayRoute.apply_link(link(true))
    {:ok, :off} = GatewayRoute.apply_link(link(false))

    assert {:customer, @own, key} = GatewayRoute.resolve()
    assert key == @own_key
    refute String.starts_with?(key, "bgw_")
    refute GatewayRoute.entitlement().token_held
  end

  test "on -> off -> on cycles store, drop and store again" do
    assert {:ok, {:stored, _}} = GatewayRoute.apply_link(link(true))
    assert GatewayRoute.current() == {:gateway, @gateway}

    assert {:ok, :off} = GatewayRoute.apply_link(link(false))
    assert GatewayRoute.current() == :none
    refute GatewayRoute.entitlement().token_held

    assert {:ok, {:stored, fp}} = GatewayRoute.apply_link(link(true, @other_token))
    assert fp == GatewayRoute.fingerprint(@other_token)
    assert GatewayRoute.resolve() == {:gateway, @gateway, @other_token}
  end

  test "credits on with no token sent and none held is token_missing, no route" do
    assert {:ok, :token_missing} = GatewayRoute.apply_link(link(true, nil))
    assert GatewayRoute.current() == :none
  end

  test "credits on with no token sent keeps the token already held" do
    {:ok, _} = GatewayRoute.apply_link(link(true))
    assert {:ok, {:stored, _}} = GatewayRoute.apply_link(link(true, nil))
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
  end

  test "after a restart the cached answer is read back from the vault" do
    {:ok, _} = GatewayRoute.apply_link(link(true))
    GatewayRoute.reset_cache()
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}

    own_key!()
    {:ok, :off} = GatewayRoute.apply_link(link(false))
    GatewayRoute.reset_cache()
    assert GatewayRoute.current() == {:customer, @own}
  end

  test "a refusal is recorded by code, cleared, and dropped with a new token" do
    {:ok, _} = GatewayRoute.apply_link(link(true))
    :ok = GatewayRoute.record_refusal(:monthly_cap_reached)
    assert %{code: :monthly_cap_reached, at: at} = GatewayRoute.last_refusal()
    assert is_binary(at)

    GatewayRoute.reset_cache()
    assert %{code: :monthly_cap_reached} = GatewayRoute.last_refusal()

    :ok = GatewayRoute.clear_refusal(:agent)
    assert GatewayRoute.last_refusal() == nil

    :ok = GatewayRoute.record_refusal(:out_of_credits)
    {:ok, _} = GatewayRoute.apply_link(link(true, @other_token))
    assert GatewayRoute.last_refusal() == nil
  end

  test "an unknown refusal atom is ignored" do
    :ok = GatewayRoute.record_refusal(:not_a_gateway_code)
    assert GatewayRoute.last_refusal() == nil
  end

  test "the fingerprint is a sha256 prefix and never contains the token" do
    fp = GatewayRoute.fingerprint(@token)
    assert fp =~ ~r/\A[0-9a-f]{12}\z/
    refute String.contains?(@token, fp)
    refute String.contains?(inspect(GatewayRoute.entitlement()), @token)
  end

  describe "billing mode" do
    test "prepaid is the default when the cloud names none" do
      assert GatewayRoute.entitlement().billing_mode == "prepaid"
      {:ok, _} = GatewayRoute.apply_link(link(true))
      assert GatewayRoute.entitlement().billing_mode == "prepaid"
    end

    test "postpaid is per-account data the cloud answers, and survives a restart" do
      {:ok, _} = GatewayRoute.apply_link(Map.put(link(true), "billing_mode", "postpaid"))
      assert GatewayRoute.entitlement().billing_mode == "postpaid"
      GatewayRoute.reset_cache()
      assert GatewayRoute.entitlement().billing_mode == "postpaid"

      {:ok, _} = GatewayRoute.apply_link(Map.put(link(true), "billing_mode", "invoice_me"))
      assert GatewayRoute.entitlement().billing_mode == "prepaid"
    end
  end

  describe "refusal codes" do
    test "monthly_cap_reached carries the mode" do
      {:ok, _} = GatewayRoute.apply_link(link(true))
      :ok = GatewayRoute.record_refusal(:monthly_cap_reached, %{"mode" => "postpaid"})
      assert %{code: :monthly_cap_reached, mode: "postpaid"} = GatewayRoute.last_refusal()

      GatewayRoute.reset_cache()
      assert %{mode: "postpaid"} = GatewayRoute.last_refusal()
    end

    test "monthly_cap_reached with no mode reads as the prepaid default" do
      :ok = GatewayRoute.record_refusal(:monthly_cap_reached)
      assert %{code: :monthly_cap_reached, mode: "prepaid"} = GatewayRoute.last_refusal()
    end

    test "out_of_credits and ai_usage_suspended are refusals" do
      for code <- [:out_of_credits, :ai_usage_suspended] do
        assert code in Map.values(GatewayRoute.refusal_codes())
        :ok = GatewayRoute.record_refusal(code)
        assert %{code: ^code} = GatewayRoute.last_refusal()
        :ok = GatewayRoute.clear_refusal(:agent)
      end
    end

    test "the gateway's limit, raised_by, action, notice and cap are kept through closed lists" do
      {:ok, _} = GatewayRoute.apply_link(link(true))

      :ok =
        GatewayRoute.record_refusal(:monthly_cap_reached, %{
          "mode" => "postpaid",
          "limit" => "dictation",
          "raised_by" => "owner",
          "cap_millicredits" => 20_000,
          "spent_millicredits" => 20_000
        })

      GatewayRoute.reset_cache()

      assert %{limit: "dictation", raised_by: "owner", cap_millicredits: 20_000, action: nil} =
               GatewayRoute.last_refusal()

      :ok =
        GatewayRoute.record_refusal(:out_of_credits, %{
          "action" => "buy_agent_credits",
          "notice" => "reload_card_declined",
          "pool" => "agent"
        })

      assert %{action: "buy_agent_credits", notice: "reload_card_declined", limit: nil} =
               GatewayRoute.last_refusal()

      # Any other text is dropped, never kept or atomized.
      :ok =
        GatewayRoute.record_refusal(:monthly_cap_reached, %{
          "limit" => "everything",
          "raised_by" => "anyone",
          "action" => "open_a_shell",
          "cap_millicredits" => "lots"
        })

      assert %{limit: nil, raised_by: nil, action: nil, cap_millicredits: nil} =
               GatewayRoute.last_refusal()
    end

    test "reload_card_declined is a notice, never a refusal" do
      refute Map.has_key?(GatewayRoute.refusal_codes(), "reload_card_declined")
      assert GatewayRoute.notice_codes() == %{"reload_card_declined" => :reload_card_declined}

      {:ok, _} = GatewayRoute.apply_link(link(true))
      :ok = GatewayRoute.record_refusal(:reload_card_declined)
      assert GatewayRoute.last_refusal() == nil
      assert GatewayRoute.current() == {:gateway, @gateway}
    end
  end

  describe "the latest credit purchase and support (task 01a29583 stage 4)" do
    defp told(purchase, contact \\ nil) do
      true
      |> link()
      |> Map.merge(%{"credit_purchase" => purchase, "support_contact" => contact})
      |> GatewayRoute.apply_link()
    end

    defp purchase(state, age \\ 5, id \\ "p1"),
      do: %{"id" => id, "state" => state, "age_seconds" => age, "amount" => 1}

    test "kept across a restart, with the moment it entered its state" do
      told(purchase("confirming", 20))
      GatewayRoute.reset_cache()

      assert %{id: "p1", state: :confirming, since: since} = GatewayRoute.credit_purchase()
      assert DateTime.diff(DateTime.utc_now(), since) in 20..22

      # The same state again, whatever its age now: the same moment.
      told(purchase("confirming", 0))
      assert GatewayRoute.credit_purchase().since == since

      told(purchase("credited", 0))
      assert GatewayRoute.credit_purchase().since != since

      told(nil)
      assert GatewayRoute.credit_purchase() == nil
    end

    test "a state nobody here knows is no purchase" do
      told(purchase("a_state_from_the_future"))
      assert GatewayRoute.credit_purchase() == nil
    end

    # T9. Mutant: broadcast on every answer -> red.
    test "one message per change, none for a repeated answer" do
      :ok = GatewayRoute.subscribe()

      told(purchase("open"))
      assert_received :hosting_entitlement
      told(purchase("open", 60))
      told(purchase("open", 120), "mailto:help@example.test")
      refute_received :hosting_entitlement

      told(purchase("confirming"))
      assert_received :hosting_entitlement
      told(purchase("confirming", 5, "p2"))
      assert_received :hosting_entitlement
      refute_received :hosting_entitlement

      GatewayRoute.apply_link(%{link(true) | "ai_usage_suspended" => true})
      assert_received :hosting_entitlement
      refute_received :hosting_entitlement
      GatewayRoute.apply_link(link(false))
      assert_received :hosting_entitlement
      GatewayRoute.apply_link(link(false))
      refute_received :hosting_entitlement
    end

    # Mutant: the refusal stays -> red.
    test "credits just bought end a refusal for having none, and only that" do
      told(purchase("confirming"))

      for {code, details, left} <- [
            {:out_of_credits, %{}, nil},
            {:insufficient_credits_for_estimate, %{}, nil},
            {:monthly_cap_reached, %{mode: "postpaid"}, :monthly_cap_reached}
          ] do
        id = "p-#{code}"
        told(purchase("confirming", 0, id))
        GatewayRoute.record_refusal(code, details)
        told(purchase("confirming", 9, id))
        assert GatewayRoute.last_refusal().code == code
        told(purchase("credited", 0, id))
        assert {code, GatewayRoute.last_refusal()[:code]} == {code, left}
      end

      # Used up again later: the same credited purchase doesn't hide it.
      told(purchase("credited", 0, "p3"))
      GatewayRoute.record_refusal(:out_of_credits, %{})
      told(purchase("credited", 60, "p3"))
      assert GatewayRoute.last_refusal().code == :out_of_credits
    end

    # Mutants: it stays, any answer ends it, or nobody hears of it -> red.
    test "an answer that says not suspended ends a refusal over the invoice, and only that" do
      answers = fn suspended? ->
        true |> link() |> Map.put("ai_usage_suspended", suspended?) |> GatewayRoute.apply_link()
      end

      answers.(true)
      GatewayRoute.record_refusal(:ai_usage_suspended, %{})
      answers.(true)
      assert GatewayRoute.last_refusal().code == :ai_usage_suspended
      answers.(false)
      assert GatewayRoute.last_refusal() == nil

      # One that comes after the answer stands until the next one, which tells.
      GatewayRoute.record_refusal(:ai_usage_suspended, %{})
      GatewayRoute.reset_cache()
      assert GatewayRoute.last_refusal().code == :ai_usage_suspended
      GatewayRoute.subscribe()
      answers.(false)
      assert GatewayRoute.last_refusal() == nil
      assert_received :hosting_entitlement

      for code <- [:out_of_credits, :monthly_cap_reached, :price_not_configured] do
        GatewayRoute.record_refusal(code, %{})
        answers.(false)
        assert GatewayRoute.last_refusal().code == code
      end
    end

    # Mutant: only Burrow Cloud's answers tell -> red.
    test "a refusal, another one in its place and its end are told, a repeated one isn't" do
      true |> link() |> GatewayRoute.apply_link()
      GatewayRoute.subscribe()

      for change <- [
            fn -> GatewayRoute.record_refusal(:ai_usage_suspended, %{}) end,
            fn -> GatewayRoute.record_refusal(:out_of_credits, %{}) end,
            fn -> GatewayRoute.clear_refusal(:agent) end
          ] do
        change.()
        assert_received :hosting_entitlement
        change.()
        refute_received :hosting_entitlement
      end
    end

    # T16. Mutant: any address kept -> red.
    test "only a mail or https address is kept as the way to support" do
      for {told, kept} <- [
            {"mailto:help@example.test", "mailto:help@example.test"},
            {"https://help.example.test/a", "https://help.example.test/a"},
            {"javascript:alert(1)", nil},
            {"http://help.example.test", nil},
            {" https://help.example.test", nil},
            {"help@example.test", nil},
            {"mailto:", nil},
            {7, nil},
            {nil, nil}
          ] do
        told(nil, told)
        assert {told, GatewayRoute.entitlement().support_contact} == {told, kept}
      end
    end
  end
end
