defmodule Platform.Chat.AttentionRouterPeopleGroupTest do
  @moduledoc """
  People-only group chats (task 01a2c911 stage 1): a group (Space kind
  `"group"`) with NO participant of type `"agent"` notifies a member on
  every message by default, like a DM. Step 1 of
  `Platform.Chat.AttentionRouter`'s human gate order, beside the DM rule.

  A member who explicitly chose a mode (the
  `attention_config["notification_mode_chosen"]` marker written by
  `Platform.Chat.set_notification_mode/3`) keeps it; Off still wins at
  gate 3; groups with an agent (silenced or not), channels and DMs are
  unchanged. The rule is evaluated per message, so an agent joining later
  turns it off and removing the agent turns it back on.

  Nobody is present in any space (no presence is tracked), so every decided
  reason that may push does.
  """
  use Platform.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, AttentionRouter, Message, Participant}
  alias Platform.Repo

  defmodule StubAgentChat do
    def chat(message, _opts) do
      {:ok, %{content: "reply: #{message}", model: "stub", usage: %{}}}
    end
  end

  defmodule GroupRecorder do
    def fan_out_to_user(user_id, payload, _opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:group_push, user_id, payload})
      :ok
    end

    def fan_out_to_humans(ids, payload, opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:group_push_humans, ids, payload, opts})
      :ok
    end
  end

  setup do
    previous_module = Application.get_env(:platform, :chat_agent_module)
    previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)

    Application.put_env(:platform, :chat_agent_module, StubAgentChat)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    Application.put_env(:platform, :notifications_module, GroupRecorder)
    :persistent_term.put({GroupRecorder, :owner}, self())

    on_exit(fn ->
      Application.put_env(:platform, :chat_agent_module, previous_module)
      Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode)
      Application.delete_env(:platform, :notifications_module)
      :persistent_term.erase({GroupRecorder, :owner})
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)

    store = Process.whereis(ActiveAgentStore) || start_supervised!({ActiveAgentStore, []})
    Sandbox.allow(Repo, self(), store)

    :ok
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp insert_user(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      name: name,
      email: "people-group-#{n}@example.com",
      oidc_sub: "people-group-sub-#{n}"
    })
  end

  defp join!(space, user, display_name) do
    {:ok, row} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: display_name,
        joined_at: DateTime.utc_now()
      })

    row
  end

  defp create_agent(name) do
    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{
        slug: "agent-#{System.unique_integer([:positive])}",
        name: name,
        status: "active",
        max_concurrent: 1,
        sandbox_mode: "off",
        model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
      })
      |> Repo.insert()

    agent
  end

  defp add_agent!(space, opts \\ []) do
    agent = create_agent("Helper")
    {:ok, row} = Chat.add_agent_participant(space.id, agent, display_name: "Helper")

    if Keyword.get(opts, :silenced, false) do
      row |> Participant.changeset(%{silenced: true}) |> Repo.update!()
    else
      row
    end
  end

  defp create_message(space_id, participant_id, content) do
    {:ok, message} =
      %Message{}
      |> Message.changeset(%{
        space_id: space_id,
        participant_id: participant_id,
        content_type: "text",
        content: content
      })
      |> Repo.insert()

    message
  end

  defp drain, do: :ok = GenServer.call(AttentionRouter, :__drain__)

  defp route!(message) do
    {:ok, decisions} = AttentionRouter.route(message)
    drain()
    decisions
  end

  defp reasons_for(decisions, participant),
    do: decisions |> Enum.filter(&(&1.participant_id == participant.id)) |> Enum.map(& &1.reason)

  defp pushes_for(user_id), do: collect_pushes(user_id, [])

  defp collect_pushes(user_id, acc) do
    receive do
      {:group_push, ^user_id, %{kind: kind}} -> collect_pushes(user_id, [kind | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A group with three people at defaults: author A, members B and C.
  defp three_people do
    {:ok, space} = Chat.create_space(%{kind: "group", name: "Three people"})
    a = insert_user("Avery")
    b = insert_user("Blake")
    c = insert_user("Casey")

    %{
      space: space,
      a: a,
      b: b,
      c: c,
      a_row: join!(space, a, "Avery"),
      b_row: join!(space, b, "Blake"),
      c_row: join!(space, c, "Casey")
    }
  end

  defp plain!(w), do: route!(create_message(w.space.id, w.a_row.id, "lunch at 1?"))

  # ── (a) ────────────────────────────────────────────────────────────────────

  test "(a) people-only group at defaults: a plain message gives both others :all and a push" do
    w = three_people()

    decisions = plain!(w)

    assert reasons_for(decisions, w.b_row) == [:all]
    assert reasons_for(decisions, w.c_row) == [:all]
    assert reasons_for(decisions, w.a_row) == []
    assert pushes_for(w.b.id) == ["chat_message"]
    assert pushes_for(w.c.id) == ["chat_message"]
    assert pushes_for(w.a.id) == []

    # Decision time only: no row was rewritten.
    for row <- [w.b_row, w.c_row] do
      stored = Repo.get!(Participant, row.id)
      assert stored.attention_mode == "mention"
      refute Participant.notification_mode_chosen?(stored)
    end
  end

  # ── (b) ────────────────────────────────────────────────────────────────────

  test "(b) people-only group: a direct mention gives :mention to that one, :all to the other" do
    w = three_people()

    decisions = route!(create_message(w.space.id, w.a_row.id, "@[Blake] can you bring it?"))

    assert reasons_for(decisions, w.b_row) == [:mention]
    assert reasons_for(decisions, w.c_row) == [:all]
    assert pushes_for(w.b.id) == ["chat_mention"]
    assert pushes_for(w.c.id) == ["chat_message"]
  end

  # ── (c) ────────────────────────────────────────────────────────────────────

  test "(c) people-only group, Off: nothing for plain or at-here, :mention for a mention" do
    w = three_people()
    {:ok, _} = Chat.set_notification_mode(w.c.id, w.space.id, "off")

    plain = plain!(w)
    assert reasons_for(plain, w.c_row) == []
    assert pushes_for(w.c.id) == []
    # POSITIVE CONTROL: the default member in the same message gets :all.
    assert reasons_for(plain, w.b_row) == [:all]
    assert pushes_for(w.b.id) == ["chat_message"]

    here = route!(create_message(w.space.id, w.a_row.id, "@[here] leaving now"))
    assert reasons_for(here, w.c_row) == []
    assert pushes_for(w.c.id) == []
    assert reasons_for(here, w.b_row) == [:here]
    _ = pushes_for(w.b.id)

    mention = route!(create_message(w.space.id, w.a_row.id, "@[Casey] are you coming?"))
    assert reasons_for(mention, w.c_row) == [:mention]
    assert pushes_for(w.c.id) == ["chat_mention"]
  end

  # ── (d) ────────────────────────────────────────────────────────────────────

  test "(d) people-only group, explicit Mentions: a plain message gives no decision" do
    w = three_people()
    {:ok, _} = Chat.set_notification_mode(w.b.id, w.space.id, "mention")

    decisions = plain!(w)

    assert reasons_for(decisions, w.b_row) == []
    assert pushes_for(w.b.id) == []
    # POSITIVE CONTROL: the member who never chose still gets :all.
    assert reasons_for(decisions, w.c_row) == [:all]
    assert pushes_for(w.c.id) == ["chat_message"]

    mention = route!(create_message(w.space.id, w.a_row.id, "@[Blake] ping"))
    assert reasons_for(mention, w.b_row) == [:mention]
  end

  # ── (e) ────────────────────────────────────────────────────────────────────

  test "(e) group with an agent: a default member gets no decision for a plain message" do
    w = three_people()
    add_agent!(w.space)

    decisions = plain!(w)

    assert reasons_for(decisions, w.b_row) == []
    assert reasons_for(decisions, w.c_row) == []
  end

  test "(e) group with a silenced agent: a default member gets no decision for a plain message" do
    w = three_people()
    add_agent!(w.space, silenced: true)

    decisions = plain!(w)

    assert reasons_for(decisions, w.b_row) == []
    assert reasons_for(decisions, w.c_row) == []
  end

  # ── (f) ────────────────────────────────────────────────────────────────────

  test "(f) agent added after creation turns the default off; removing it turns it back on" do
    w = three_people()

    before = plain!(w)
    assert reasons_for(before, w.b_row) == [:all]

    agent_row = add_agent!(w.space)
    with_agent = plain!(w)
    assert reasons_for(with_agent, w.b_row) == []
    assert reasons_for(with_agent, w.c_row) == []

    {:ok, _} = Chat.remove_participant(agent_row)
    after_removal = plain!(w)
    assert reasons_for(after_removal, w.b_row) == [:all]
    assert reasons_for(after_removal, w.c_row) == [:all]

    # No membership change wrote a mode.
    assert Repo.get!(Participant, w.b_row.id).attention_mode == "mention"
  end

  # ── (g) ────────────────────────────────────────────────────────────────────

  test "(g) explicit All in a group with an agent gives :all" do
    w = three_people()
    add_agent!(w.space)
    {:ok, _} = Chat.set_notification_mode(w.b.id, w.space.id, "all")

    decisions = plain!(w)

    assert reasons_for(decisions, w.b_row) == [:all]
    assert reasons_for(decisions, w.c_row) == []
  end

  # ── (h) ────────────────────────────────────────────────────────────────────

  test "(h) channel at defaults: a plain message gives no decision (unchanged)" do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{kind: "channel", name: "People #{n}", slug: "people-channel-#{n}"})

    a = insert_user("Avery")
    b = insert_user("Blake")
    a_row = join!(space, a, "Avery")
    b_row = join!(space, b, "Blake")

    decisions = route!(create_message(space.id, a_row.id, "lunch at 1?"))

    assert reasons_for(decisions, b_row) == []
    assert pushes_for(b.id) == []
  end

  # ── (i) ────────────────────────────────────────────────────────────────────

  test "(i) DM at defaults is unchanged: a plain message gives :all" do
    {:ok, dm} = Chat.create_space(%{kind: "dm", name: "Two people"})
    a = insert_user("Avery")
    b = insert_user("Blake")
    a_row = join!(dm, a, "Avery")
    b_row = join!(dm, b, "Blake")
    {:ok, _} = Chat.set_notification_mode(b.id, dm.id, "mention")

    decisions = route!(create_message(dm.id, a_row.id, "hi"))

    # Explicit Mentions in a DM still gets the DM rule's :all.
    assert reasons_for(decisions, b_row) == [:all]
    assert pushes_for(b.id) == ["chat_message"]
  end

  # ── router and picker agree (task 01a2c911 stage 2) ───────────────────────
  #
  # The router matches the people-only default itself rather than calling
  # `Chat.effective_notification_mode/3`, which the picker shows. This table
  # runs both over the same rows so they cannot drift: for a plain message,
  # router :all <=> effective "all"; no decision <=> "mention" or "off".

  @agreement [
    # {viewer's setup, group kind, effective mode the picker shows}
    {:default, :people, "all"},
    {:default, :agent, "mention"},
    {"mention", :people, "mention"},
    {"mention", :agent, "mention"},
    {"all", :people, "all"},
    {"all", :agent, "all"},
    {"off", :people, "off"},
    {"off", :agent, "off"}
  ]

  test "router decision and effective_notification_mode/3 agree on every row" do
    for {setup, kind, expected} <- @agreement do
      w = three_people()
      if kind == :agent, do: add_agent!(w.space)

      case setup do
        :default -> :ok
        mode -> {:ok, _} = Chat.set_notification_mode(w.b.id, w.space.id, mode)
      end

      decisions = plain!(w)
      _ = pushes_for(w.b.id)
      _ = pushes_for(w.c.id)

      participants = Chat.list_participants(w.space.id)
      row = Enum.find(participants, &(&1.id == w.b_row.id))
      {effective, _source} = Chat.effective_notification_mode(row, w.space, participants)
      reasons = reasons_for(decisions, w.b_row)
      label = "#{inspect(setup)} in a #{kind} group"

      assert effective == expected, "#{label}: effective mode #{inspect(effective)}"
      assert reasons in [[:all], []], "#{label}: router gave #{inspect(reasons)}"

      router_all? = reasons == [:all]

      assert router_all? == (effective == "all"),
             "#{label}: router #{inspect(reasons)} but the picker shows #{inspect(effective)}"
    end
  end
end
