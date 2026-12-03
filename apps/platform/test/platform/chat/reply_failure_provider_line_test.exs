defmodule Platform.Chat.ReplyFailureProviderLineTest do
  @moduledoc """
  The provider-named outage line (task 01a22e45 stage 4; canvas 01a22e47,
  "Copy that now names a provider"): when the gateway's refusal carries
  `provider_label`, the chat line names that provider, for admins and
  members alike, with no Retry. Without it, step 3's generic line. The
  withdrawn / unpriced model keeps step 3's "not set up" lines.
  """
  use ExUnit.Case, async: false

  alias Platform.Chat.ReplyFailure
  alias PlatformWeb.AgentUsageCopy, as: Copy

  setup do
    previous = Application.get_env(:platform, :agent_usage_provider)
    Application.put_env(:platform, :agent_usage_provider, "Acme Hosting")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_usage_provider, previous),
        else: Application.delete_env(:platform, :agent_usage_provider)
    end)
  end

  describe "the posted record (ReplyFailure.cause_line/3)" do
    test "names the provider when the refusal did" do
      assert ReplyFailure.cause_line(:gateway_provider_unavailable, "Gpt", %{
               "provider_label" => "OpenAI",
               "provider" => "openai"
             }) == "Gpt can't reply right now: OpenAI's model service is down."

      assert ReplyFailure.cause_line(:gateway_provider_unavailable, "Lab", %{
               "provider_label" => "OpenRouter"
             }) == "Lab can't reply right now: OpenRouter's model service is down."
    end

    test "falls back to the generic line without a provider" do
      for details <- [%{}, nil, %{"provider_label" => ""}, %{"provider_label" => nil}] do
        assert ReplyFailure.cause_line(:gateway_provider_unavailable, "Ada", details) ==
                 "Ada can't reply right now: the model service is down."
      end
    end

    test "other causes ignore the provider" do
      assert ReplyFailure.cause_line(:price_not_configured, "Ada", %{"provider_label" => "OpenAI"}) ==
               ReplyFailure.cause_line(:price_not_configured, "Ada")
    end
  end

  describe "the line each viewer reads (AgentUsageCopy.refusal/4)" do
    test "provider named: the same line for admins and members, no action" do
      for role <- [:admin, :member] do
        assert Copy.refusal(:gateway_provider_unavailable, "Lab", role, %{
                 "provider_label" => "OpenRouter"
               }) == %{
                 text: "Lab can't reply right now: OpenRouter's model service is down.",
                 action: nil,
                 note: nil
               }
      end
    end

    test "provider unknown: step 3's generic line for both roles" do
      for role <- [:admin, :member] do
        assert Copy.refusal(:gateway_provider_unavailable, "Ada", role, %{}).text ==
                 "Ada can't reply right now: the model service is down."
      end
    end

    test "a withdrawn or unpriced model keeps the not-set-up lines, provider or not" do
      ctx = %{"provider_label" => "OpenAI"}

      assert Copy.refusal(:price_not_configured, "Gpt", :admin, ctx).text ==
               "Gpt can't reply: its model isn't available on this install. Contact Acme Hosting."

      assert Copy.refusal(:price_not_configured, "Gpt", :member, ctx).text ==
               "Gpt can't reply: its model isn't available right now."
    end
  end
end
