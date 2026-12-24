defmodule PlatformWeb.AgentUsageCopyTest do
  @moduledoc """
  Metered agent usage copy (task 01a22e24 stage 4), verbatim from canvas
  01a22e27 rev 9 ("Refusals in chat") and 01a22e21 rev 11 (ceiling line,
  warnings), per cause and role; amounts and the name of credits from canvas
  01a29f47 rev 3 (task 01a29583).

  Mutants these name:

    * show the limit amount to a member -> "a member line has no digit";
    * keep the currency sign -> "amounts read in credits";
    * leave the old name in `ReplyFailure.cause_line/2` -> "no line says
      agent credits".
  """
  use ExUnit.Case, async: false

  alias Platform.Chat.ReplyFailure
  alias PlatformWeb.AgentUsageCopy, as: Copy
  alias PlatformWeb.Components.Meetings.ServiceNotice
  alias PlatformWeb.ControlCenter.CharacterWays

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
      for key <- [:agent_usage_provider, :agent_credits_contact],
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

  # Mutant: the hosting provider is named, or a contact that is set nowhere -> red.
  test "what ends an invoice stop or a declined card, whatever contact is set" do
    for contact <- [nil, "help@example.test"] do
      if contact, do: Application.put_env(:platform, :agent_credits_contact, contact)
      assert Copy.ends_line(:pay_invoice) == "They start again once it's paid."

      assert Copy.ends_line(:update_card) ==
               "The owner can update the card with the link in the newest email about this Burrow."
    end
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
                 text: "Ada can't reply: this install reached its monthly limit of 50 credits.",
                 action: :raise_limit,
                 note: nil
               }

      assert Copy.refusal(:monthly_cap_reached, "Ada", :admin, %{cap | "at_ceiling" => true}).text ==
               "Ada can't reply: this install reached its monthly limit of 50 credits. Ask the install's owner to raise the ceiling."

      assert Copy.refusal(:monthly_cap_reached, "Ada", :admin, %{cap | "at_ceiling" => true}).action ==
               nil

      assert %{
               text: "Ada can't reply: this install is out of Burrow credits.",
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

      assert Copy.refusal(:agent_paused, "Ada", :admin, %{
               "reason" => "spend",
               "max_millicredits" => 5_000,
               "window_s" => 600
             }) ==
               %{
                 text: "Ada is paused: it used more than 5 credits in 10 minutes.",
                 action: :resume,
                 note: "If it keeps happening, check what Ada is doing."
               }
    end

    test "member lines, verbatim" do
      assert Copy.refusal(:monthly_cap_reached, "Ada", :member, %{"limit_millicredits" => 50_000}).text ==
               "Ada can't reply. Ask an admin about the monthly limit."

      assert Copy.refusal(:out_of_credits, "Ada", :member, %{}).text ==
               "Ada can't reply. Ask an admin about credits."

      assert Copy.refusal(:agent_usage_off, "Ada", :member, %{"code" => "ai_usage_suspended"}).text ==
               "Ada can't reply. Ask an admin."

      assert Copy.refusal(:price_not_configured, "Ada", :member, %{}).text ==
               "Ada can't reply: its model isn't available right now."

      assert Copy.refusal(:agent_paused, "Ada", :member, %{"reason" => "spend"}).text ==
               "Ada is paused. Ask an admin to resume it."

      assert Copy.refusal(:gateway_provider_unavailable, "Ada", :member, %{}).text ==
               "Ada can't reply right now: the model service is down."
    end

    test "a member line has no digit" do
      ctx = %{
        "code" => "ai_usage_suspended",
        "limit_millicredits" => 50_000,
        "at_ceiling" => true,
        "max_millicredits" => 5_000,
        "window_s" => 600,
        "reason" => "spend"
      }

      for cause <- @causes, ctx <- [ctx, %{}] do
        line = Copy.refusal(cause, "Ada", :member, ctx)
        refute line.text =~ ~r/\d/, inspect(cause)
        assert line.action == nil
        assert line.note == nil
        # Control: the same cause and context give an admin the amount.
        if cause in [:monthly_cap_reached, :agent_paused] and ctx != %{},
          do: assert(Copy.refusal(cause, "Ada", :admin, ctx).text =~ ~r/\d+ credits/)
      end

      for reason <- [:monthly_cap_reached, :out_of_credits] do
        assert Copy.stopped_line(reason, @postpaid, :member) ==
                 "New agents can't reply right now. Ask an admin."
      end

      for {code, details} <- refusals(), role <- [:member, :guest], recording? <- [true, false] do
        {text, action} = ServiceNotice.refusal_line(code, details, role, recording?)
        refute text =~ ~r/\d/, inspect({code, role})
        assert action == nil
      end
    end
  end

  describe "credits, the ceiling and the warnings" do
    test "the ceiling line, verbatim" do
      assert Copy.ceiling_line(%{"ceiling_millicredits" => 50_000}) ==
               "Your limit is at the ceiling of 50 credits set by the install's owner. Ask the owner to raise it " <>
                 "on the install-status page; the link is in the email they got when the install was set up."
    end

    test "50% and 90% notices and the 90% strap" do
      assert Copy.notice(50, @postpaid) ==
               "This install has used 50% of its monthly limit of 50 credits."

      assert Copy.notice(90, @postpaid) ==
               "This install has used 90% of its monthly limit of 50 credits. Agents stop at 50 credits."

      assert Copy.strap(%{@postpaid | "used_pct" => 91}) == Copy.notice(90, @postpaid)
      assert Copy.strap(%{@postpaid | "used_pct" => 89}) == nil
      assert Copy.strap(:unavailable) == nil
    end
  end

  # Mutant: round before comparing -> 0.005 and 0.009 read "0.01".
  # Mutant: a balance above zero ends it in postpaid mode too -> red.
  test "only a prepaid balance above zero ends out of credits" do
    stop = &(Copy.panel_stop(&1, %{code: :out_of_credits, notice: nil}, false) != nil)
    prepaid = %{"mode" => "prepaid", "balance_millicredits" => 1}
    refute stop.(prepaid)
    assert stop.(%{prepaid | "balance_millicredits" => 0})
    assert stop.(%{prepaid | "mode" => "postpaid"})
    assert stop.(%{"mode" => "prepaid"})
    assert stop.(:unavailable)
  end

  test "a tiny amount never reads as nothing or as 0.01; large ones have separators" do
    for {millicredits, text} <- [
          {0, "0 credits"},
          {1, "under 0.01 credits"},
          {4, "under 0.01 credits"},
          {5, "under 0.01 credits"},
          {9, "under 0.01 credits"},
          {10, "0.01 credits"},
          {999, "1.00 credits"},
          {1_234_500, "1,234.50 credits"},
          {2_234_567_890, "2,234,567.89 credits"},
          {5_000_000_000, "5,000,000 credits"}
        ] do
      assert Copy.credits(millicredits) == text
    end
  end

  test "amounts read in credits" do
    assert Copy.credits(12_400) == "12.40 credits"
    assert Copy.credits(50_000) == "50 credits"
    assert Copy.credits(1_000) == "1 credit"
    assert Copy.credits(0) == "0 credits"

    refute Copy.notice(90, @postpaid) =~ "$"

    assert Copy.panel_stop(@postpaid, %{code: :monthly_cap_reached, limit: "auto_reload"}, false)
           |> elem(0) =~ "Auto-reload has reached your monthly limit. "

    assert {"Auto-reload has reached your monthly limit of 25 credits. Agents and" <> _, nil} =
             Copy.panel_stop(
               @postpaid,
               %{code: :monthly_cap_reached, limit: "auto_reload", cap_millicredits: 25_000},
               false
             )

    assert {"Monthly transcription limit of 1 credit reached. Transcription is" <> _, nil} =
             Copy.panel_stop(
               @postpaid,
               %{code: :monthly_cap_reached, limit: "dictation", cap_millicredits: 1_000},
               false
             )
  end

  # Mutant: an unknown reason falls back to the credits sentence -> red.
  test "a pause says why to an admin, and never guesses" do
    line = fn role, ctx -> Copy.refusal(:agent_paused, "Ada", role, ctx).text end
    limits = %{"max_millicredits" => 5_000, "window_s" => 600, "max_requests_per_min" => 70}
    reason = &Map.put(limits, "reason", &1)

    assert line.(:admin, reason.("spend")) ==
             "Ada is paused: it used more than 5 credits in 10 minutes."

    assert line.(:admin, reason.("requests")) ==
             "Ada is paused: it made more than 70 requests to its model in one minute."

    # No recorded limit: the guard's own setting.
    max = Platform.Hosting.AgentGuard.config()[:max_requests_per_min]
    assert line.(:admin, %{"reason" => "requests"}) =~ "more than #{max} requests"

    for ctx <- [limits, reason.(nil), reason.("something new"), %{}] do
      assert line.(:admin, ctx) == "Ada is paused."
      assert Copy.refusal(:agent_paused, "Ada", :admin, ctx).action == :resume
    end

    for ctx <- [reason.("spend"), reason.("requests"), limits, %{}],
        do: assert(line.(:member, ctx) == "Ada is paused. Ask an admin to resume it.")
  end

  test "no line says agent credits" do
    lines = every_line()

    for line <- lines do
      refute line =~ ~r/agent credits/i, line
      refute line =~ "$", line
    end

    # Controls: the lines under test are there, and some name the credits.
    assert length(lines) > 100
    assert "Ada can't reply: this install has no Burrow credits left. Ask an admin." in lines
    assert "Pick a model next. Ada uses Burrow credits." in lines
    assert "Burrow credits turn on server transcription." in lines
  end

  # Every public copy function, by role and cause.
  defp every_line do
    prepaid = %{"mode" => "prepaid", "balance_millicredits" => 0}
    at_ceiling = %{@postpaid | "ceiling_millicredits" => 50_000}
    usages = [@postpaid, at_ceiling, prepaid]

    ctxs = [
      %{},
      %{"code" => "ai_usage_suspended", "limit_millicredits" => 50_000, "at_ceiling" => true},
      %{"limit_millicredits" => 50_000, "at_ceiling" => false},
      %{"reason" => "spend"},
      %{"reason" => "requests"}
    ]

    chat =
      for cause <- [:unknown | @causes], role <- [:admin, :member], ctx <- ctxs do
        %{text: text, note: note} = Copy.refusal(cause, "Ada", role, ctx)
        [text, note]
      end

    posted = for cause <- [:unknown | @causes], do: ReplyFailure.cause_line(cause, "Ada")

    stopped =
      for reason <- [:monthly_cap_reached, :out_of_credits],
          usage <- usages,
          role <- [:admin, :member],
          do: Copy.stopped_line(reason, usage, role)

    panel =
      for {code, details} <- refusals(), usage <- usages, suspended? <- [true, false] do
        case Copy.panel_stop(usage, Map.put(details, :code, code), suspended?) do
          {text, _action} -> text
          nil -> nil
        end
      end

    meeting =
      for {code, info} <- refusals(), role <- [:admin, :member, :guest], rec? <- [true, false] do
        code |> ServiceNotice.refusal_line(info, role, rec?) |> Tuple.to_list()
      end

    status =
      for {code, _details} <- refusals() do
        ServiceNotice.admin_line(%{
          status: :down,
          pieces: %{transcription_primary: %{state: :down, reason: code}}
        })
      end

    rest = [
      Copy.credits_off_lines(),
      Copy.ceiling_ask(),
      Copy.strap(%{@postpaid | "used_pct" => 91}),
      Enum.map([:prepaid, :postpaid, :unknown], &Copy.unavailable_line/1),
      Enum.map([:pay_invoice, :update_card], &Copy.ends_line/1),
      Enum.map([:raise_limit, :add_credits, :pay_invoice, :update_card], &Copy.action_label/1),
      for(usage <- [@postpaid, at_ceiling, %{}], do: Copy.ceiling_line(usage)),
      for(pct <- [50, 90], usage <- [@postpaid, at_ceiling, %{}], do: Copy.notice(pct, usage)),
      for(way <- ["install", "metered", "federate"], do: CharacterWays.way_line(way, "Ada"))
    ]

    [chat, posted, stopped, panel, meeting, status, rest]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
  end

  # The gateway's refusals of a transcription call, with their details.
  defp refusals do
    [
      {:out_of_credits, %{action: "buy_agent_credits"}},
      {:out_of_credits, %{notice: "reload_card_declined"}},
      {:insufficient_credits_for_estimate, %{}},
      {:monthly_cap_reached, %{limit: "agent", cap_millicredits: 50_000}},
      {:monthly_cap_reached,
       %{limit: "auto_reload", raised_by: "install_admin", cap_millicredits: 25_000}},
      {:monthly_cap_reached, %{limit: "dictation", cap_millicredits: 20_000}},
      {:ai_usage_suspended, %{}},
      {:price_not_configured, %{}},
      {:gateway_provider_unavailable, %{}}
    ]
  end

  test "no template or copy module carries a currency symbol" do
    for path <- [
          "lib/platform_web/agent_usage_copy.ex",
          "lib/platform_web/components/agent_usage_panel.ex",
          "lib/platform_web/live/control_center/character_ways.ex",
          "lib/platform_web/live/control_center/metered_picker.ex",
          "lib/platform/hosting/usage_notices.ex"
        ] do
      refute File.read!(path) =~ "$", path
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
  end
end
