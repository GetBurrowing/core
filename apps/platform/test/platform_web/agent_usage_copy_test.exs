defmodule PlatformWeb.AgentUsageCopyTest do
  @moduledoc """
  Metered agent usage copy (task 01a22e24 stage 4), verbatim from canvas
  01a22e27 rev 9 ("Refusals in chat") and 01a22e21 rev 11 (billing words,
  ceiling line, warnings), per cause and role.

  Mutants these name:

    * show the limit amount to a member -> "members never see an amount";
    * hard-code "$" -> "currency comes from config".
  """
  use ExUnit.Case, async: false

  alias PlatformWeb.AgentUsageCopy, as: Copy

  @postpaid %{
    "mode" => "postpaid",
    "used_pct" => 24,
    "spent_millicredits" => 12_400,
    "monthly_limit_millicredits" => 50_000,
    "ceiling_millicredits" => 100_000
  }

  @causes [
    :monthly_cap_reached,
    :out_of_credits,
    :price_not_configured,
    :gateway_provider_unavailable,
    :agent_paused,
    :agent_usage_off
  ]

  setup do
    saved =
      for key <- [:agent_usage_currency, :agent_usage_provider, :agent_credits_contact],
          do: {key, Application.fetch_env(:platform, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    Application.put_env(:platform, :agent_usage_provider, "Acme Hosting")
    Application.delete_env(:platform, :agent_credits_contact)
    :ok
  end

  describe "chat refusals" do
    test "admin lines, verbatim" do
      cap = %{
        "code" => "monthly_cap_reached",
        "limit_millicredits" => 50_000,
        "at_ceiling" => false
      }

      assert Copy.refusal(:monthly_cap_reached, "Ada", :admin, cap) ==
               %{
                 text: "Ada can't reply: this install reached its $50 monthly limit.",
                 action: :raise_limit,
                 note: nil
               }

      assert Copy.refusal(:monthly_cap_reached, "Ada", :admin, %{cap | "at_ceiling" => true}).text ==
               "Ada can't reply: this install reached its $50 monthly limit. Ask the install's owner to raise the ceiling."

      assert Copy.refusal(:monthly_cap_reached, "Ada", :admin, %{cap | "at_ceiling" => true}).action ==
               nil

      assert %{
               text: "Ada can't reply: this install is out of agent credits.",
               action: :add_credits
             } =
               Copy.refusal(:out_of_credits, "Ada", :admin, %{})

      assert %{
               text:
                 "Ada can't reply: agent usage is off for this install because an invoice is unpaid.",
               action: :pay_invoice
             } =
               Copy.refusal(:agent_usage_off, "Ada", :admin, %{"code" => "ai_usage_suspended"})

      assert Copy.refusal(:agent_usage_off, "Ada", :admin, %{}).text ==
               "Agent usage is off for this install. Ada can't reply until it's back on."

      assert Copy.refusal(:gateway_provider_unavailable, "Ada", :admin, %{}) ==
               %{
                 text: "Ada can't reply right now: the model service is down.",
                 action: nil,
                 note: nil
               }

      assert Copy.refusal(:price_not_configured, "Ada", :admin, %{}).text ==
               "Ada can't reply: its model isn't available on this install. Contact Acme Hosting."

    end

    test "a pause: the same sentence for everybody, and Resume for an admin" do
      for {ctx, line} <- [
            {%{"minutes" => 10},
             "Ada did a lot in a short time and is taking a break; " <>
               "it goes on by itself in about 10 minutes."},
            {%{"minutes" => 1},
             "Ada did a lot in a short time and is taking a break; " <>
               "it goes on by itself in about 1 minute."},
            {%{"minutes" => nil},
             "Ada has done a lot in a short time again and is paused until an admin resumes it."},
            # Posted before pauses ended by themselves.
            {%{"max_millicredits" => 5_000, "window_s" => 600},
             "Ada is paused until an admin resumes it."}
          ] do
        assert Copy.refusal(:agent_paused, "Ada", :admin, ctx) ==
                 %{
                   text: line,
                   action: :resume,
                   note: "If it keeps happening, check what Ada is doing."
                 }

        assert Copy.refusal(:agent_paused, "Ada", :member, ctx) ==
                 %{text: line, action: nil, note: nil}
      end
    end

    test "member lines, verbatim" do
      assert Copy.refusal(:monthly_cap_reached, "Ada", :member, %{"limit_millicredits" => 50_000}).text ==
               "Ada can't reply. Ask an admin about the monthly limit."

      assert Copy.refusal(:out_of_credits, "Ada", :member, %{}).text ==
               "Ada can't reply. Ask an admin about agent credits."

      assert Copy.refusal(:agent_usage_off, "Ada", :member, %{"code" => "ai_usage_suspended"}).text ==
               "Ada can't reply. Ask an admin."

      assert Copy.refusal(:price_not_configured, "Ada", :member, %{}).text ==
               "Ada can't reply: its model isn't available right now."

      assert Copy.refusal(:agent_paused, "Ada", :member, %{"max_millicredits" => 5_000}).text ==
               "Ada is paused until an admin resumes it."

      assert Copy.refusal(:gateway_provider_unavailable, "Ada", :member, %{}).text ==
               "Ada can't reply right now: the model service is down."
    end

    test "members never see an amount" do
      ctx = %{
        "code" => "ai_usage_suspended",
        "limit_millicredits" => 50_000,
        "at_ceiling" => true,
        "max_millicredits" => 5_000,
        "window_s" => 600
      }

      for cause <- @causes, ctx <- [ctx, %{}] do
        line = Copy.refusal(cause, "Ada", :member, ctx)
        refute line.text =~ "$", inspect(cause)
        refute line.text =~ ~r/\d/, inspect(cause)
        assert line.action == nil
      end

      assert Copy.limit_sentence(@postpaid, :member).text ==
               "Agents stop replying when this install reaches its monthly limit."

      assert Copy.limit_sentence(
               %{"mode" => "prepaid", "balance_millicredits" => 18_200},
               :member
             ).text ==
               "Agents stop replying if this install runs out of agent credits."

      for usage <- [@postpaid, :unavailable, %{"mode" => "prepaid", "balance_millicredits" => 1}] do
        refute Copy.limit_sentence(usage, :member).text =~ ~r/[$\d]/
      end

      assert Copy.stopped_line(:monthly_cap_reached, @postpaid, :member) ==
               "New agents can't reply right now. Ask an admin."
    end
  end

  describe "the limit sentence" do
    test "postpaid admin: spend and the promise, Raise limit below the ceiling" do
      assert Copy.limit_sentence(@postpaid, :admin) == %{
               text:
                 "$12.40 used this month. Agents stop at your $50 monthly limit. " <>
                   "A reply that's already running still finishes, so the month can end slightly over $50.",
               action: :raise_limit
             }

      assert Copy.limit_sentence(%{@postpaid | "ceiling_millicredits" => 50_000}, :admin).action ==
               :ceiling
    end

    test "prepaid: the balance and Add credits (the owner buys on the install-status page)" do
      assert Copy.limit_sentence(%{"mode" => "prepaid", "balance_millicredits" => 18_200}, :admin) ==
               %{
                 text:
                   "$18.20 in agent credits. Agents and transcription stop when they run out, " <>
                     "so you're never charged more than you've added.",
                 action: :add_credits
               }

      owner_line =
        "The install's owner adds credits on the install-status page; the link is in the " <>
          "email they got when the install was set up."

      assert Copy.add_credits_line() == owner_line
      refute Copy.add_credits_line() =~ "Acme Hosting"

      Application.put_env(:platform, :agent_credits_contact, "help@example.test")
      assert Copy.add_credits_line() == owner_line <> " Questions: help@example.test."

      Application.put_env(:platform, :agent_credits_contact, "")
      assert Copy.add_credits_line() == owner_line
    end

    test "unavailable: never a figure" do
      assert Copy.limit_sentence(:unavailable, :admin).text ==
               "This month's usage is unavailable right now."
    end

    test "the ceiling line, verbatim" do
      assert Copy.ceiling_line(%{"ceiling_millicredits" => 50_000}) ==
               "Your limit is at the $50 ceiling set by the install's owner. Ask the owner to raise it " <>
                 "on the install-status page; the link is in the email they got when the install was set up."
    end
  end

  describe "warnings" do
    test "50% and 90% notices and the 90% strap" do
      assert Copy.notice(50, @postpaid) == "This install has used 50% of its $50 monthly limit."

      assert Copy.notice(90, @postpaid) ==
               "This install has used 90% of its $50 monthly limit. Agents stop at $50."

      assert Copy.strap(%{@postpaid | "used_pct" => 91}) == Copy.notice(90, @postpaid)
      assert Copy.strap(%{@postpaid | "used_pct" => 89}) == nil
      assert Copy.strap(:unavailable) == nil
    end
  end

  test "currency comes from config" do
    Application.put_env(:platform, :agent_usage_currency, "€")

    assert Copy.money(12_400) == "€12.40"
    assert Copy.limit_sentence(@postpaid, :admin).text =~ "€12.40 used this month"
    refute Copy.limit_sentence(@postpaid, :admin).text =~ "$"
    assert Copy.notice(90, @postpaid) =~ "€50"
    refute Copy.notice(90, @postpaid) =~ "$"

    assert Copy.refusal(:monthly_cap_reached, "Ada", :admin, %{"limit_millicredits" => 50_000}).text =~
             "€50 monthly limit"

    assert Copy.ceiling_line(%{"ceiling_millicredits" => 50_000}) =~ "€50 ceiling"
  end

  test "no template or copy module hard-codes the currency symbol" do
    for path <- [
          "lib/platform_web/agent_usage_copy.ex",
          "lib/platform_web/components/agent_usage_panel.ex",
          "lib/platform_web/live/control_center/metered_picker.ex",
          "lib/platform/hosting/usage_notices.ex"
        ] do
      source = File.read!(path)
      # The config default is the only "$" literal allowed.
      stripped = String.replace(source, ~s(:agent_usage_currency, "$"), "")
      refute stripped =~ "$", path
    end
  end

  test "spend is spent_millicredits only, never floor(used_pct) math" do
    assert Copy.spent(%{
             "spent_millicredits" => 4_770,
             "used_pct" => 9,
             "monthly_limit_millicredits" => 50_000
           }) ==
             4_770

    assert Copy.spent(%{"used_pct" => 9, "monthly_limit_millicredits" => 50_000}) == nil

    assert Copy.limit_sentence(Map.delete(@postpaid, "spent_millicredits"), :admin).text ==
             "Agents stop at your $50 monthly limit."
  end
end
