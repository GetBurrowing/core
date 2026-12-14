defmodule Platform.Chat.AttentionRouterNotificationOffTest do
  @moduledoc """
  The per-space Off setting (task 01a14a91 stage 1): gate 3 of
  `Platform.Chat.AttentionRouter`'s human gate order.

  Off keeps only `:mention` (a direct mention always notifies) and drops
  at-here, the DM rule's `:all`, the level floor's `:all`, `:active` and
  `:heartbeat`. Every case asserts BOTH the router's decisions and the
  pushes recorded through the `:notifications_module` seam. Nobody is
  present in any space (no presence is tracked), so every decided reason
  that may push does.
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

  defmodule OffRecorder do
    def fan_out_to_user(user_id, payload, _opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:off_push, user_id, payload})
      :ok
    end

    def fan_out_to_humans(ids, payload, opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:off_push_humans, ids, payload, opts})
      :ok
    end
  end

  setup do
    previous_module = Application.get_env(:platform, :chat_agent_module)
    previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)

    Application.put_env(:platform, :chat_agent_module, StubAgentChat)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    Application.put_env(:platform, :notifications_module, OffRecorder)
    :persistent_term.put({OffRecorder, :owner}, self())

    on_exit(fn ->
      Application.put_env(:platform, :chat_agent_module, previous_module)
      Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode)
      Application.delete_env(:platform, :notifications_module)
      :persistent_term.erase({OffRecorder, :owner})
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)

    store = Process.whereis(ActiveAgentStore) || start_supervised!({ActiveAgentStore, []})
    Sandbox.allow(Repo, self(), store)

    :ok
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp create_space(attrs) do
    default = %{name: "Test", slug: "test-#{System.unique_integer([:positive])}", kind: "channel"}
    {:ok, space} = Chat.create_space(Map.merge(default, attrs))
    space
  end

  defp create_participant(space_id, attrs) do
    default = %{
      participant_type: "user",
      participant_id: Ecto.UUID.generate(),
      display_name: "Author",
      joined_at: DateTime.utc_now()
    }

    {:ok, participant} = Chat.add_participant(space_id, Map.merge(default, attrs))
    participant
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

  defp insert_user(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      name: name,
      email: "user-#{n}@example.com",
      oidc_sub: "sub-#{n}"
    })
  end

  defp join_space(space, user, display_name, mode) do
    create_participant(space.id, %{
      participant_id: user.id,
      display_name: display_name,
      attention_mode: mode
    })
  end

  defp set_mode!(row, mode) do
    row |> Participant.changeset(%{attention_mode: mode}) |> Repo.update!()
  end

  defp drain, do: :ok = GenServer.call(AttentionRouter, :__drain__)

  defp route!(message) do
    {:ok, decisions} = AttentionRouter.route(message)
    drain()
    decisions
  end

  defp reasons_for(decisions, participant),
    do: decisions |> Enum.filter(&(&1.participant_id == participant.id)) |> Enum.map(& &1.reason)

  # Every push recorded for `user_id` so far, in order, by kind.
  defp pushes_for(user_id) do
    collect_pushes(user_id, [])
  end

  defp collect_pushes(user_id, acc) do
    receive do
      {:off_push, ^user_id, %{kind: kind}} -> collect_pushes(user_id, [kind | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A channel with user A (display name "Avery Off") in `mode` and an author.
  defp setup_channel(mode, kind \\ "channel") do
    space = create_space(%{kind: kind})
    a = insert_user("Avery Off")
    a_row = join_space(space, a, "Avery Off", mode)
    author = create_participant(space.id, %{display_name: "Blake Author"})
    {space, a, a_row, author}
  end

  # ── (a) ────────────────────────────────────────────────────────────────────

  test "(a) Off: a plain channel message gives A no decision and no push" do
    {space, a, a_row, author} = setup_channel("off")

    decisions = route!(create_message(space.id, author.id, "plain update"))

    assert reasons_for(decisions, a_row) == []
    assert pushes_for(a.id) == []
  end

  # ── (b) ────────────────────────────────────────────────────────────────────

  test "(b) Off: an at-here gives A no :here and no push; a mention-mode human still gets :here" do
    {space, a, a_row, author} = setup_channel("off")
    c = insert_user("Casey Mention")
    c_row = join_space(space, c, "Casey Mention", "mention")

    decisions = route!(create_message(space.id, author.id, "@[here] standup"))

    assert reasons_for(decisions, a_row) == []
    assert pushes_for(a.id) == []
    assert reasons_for(decisions, c_row) == [:here]
    assert pushes_for(c.id) == ["chat_message"]
  end

  # ── (c) ────────────────────────────────────────────────────────────────────

  test "(c) Off: a direct mention gives [:mention] and one chat_mention push" do
    {space, a, a_row, author} = setup_channel("off")

    decisions = route!(create_message(space.id, author.id, "@[Avery Off] look at this"))

    assert reasons_for(decisions, a_row) == [:mention]
    assert pushes_for(a.id) == ["chat_mention"]
  end

  # ── (d) ────────────────────────────────────────────────────────────────────

  test "(d) Off: at-here plus a direct mention in one message gives exactly [:mention] and one push" do
    {space, a, a_row, author} = setup_channel("off")

    decisions = route!(create_message(space.id, author.id, "@[here] and @[Avery Off] please"))

    assert reasons_for(decisions, a_row) == [:mention]
    assert pushes_for(a.id) == ["chat_mention"]
  end

  # ── (e) ────────────────────────────────────────────────────────────────────

  test "(e) mention: plain gives nothing, a direct mention pushes, at-here gives :here" do
    {space, a, a_row, author} = setup_channel("mention")

    plain = route!(create_message(space.id, author.id, "plain update"))
    assert reasons_for(plain, a_row) == []
    assert pushes_for(a.id) == []

    mention = route!(create_message(space.id, author.id, "@[Avery Off] look"))
    assert reasons_for(mention, a_row) == [:mention]
    assert pushes_for(a.id) == ["chat_mention"]

    here = route!(create_message(space.id, author.id, "@[here] standup"))
    assert reasons_for(here, a_row) == [:here]
    assert pushes_for(a.id) == ["chat_message"]
  end

  # ── (f) ────────────────────────────────────────────────────────────────────

  test "(f) all: a plain message gives an :all push" do
    {space, a, a_row, author} = setup_channel("all")

    decisions = route!(create_message(space.id, author.id, "plain update"))

    assert reasons_for(decisions, a_row) == [:all]
    assert pushes_for(a.id) == ["chat_message"]
  end

  # ── (g) ────────────────────────────────────────────────────────────────────

  test "(g) Off beats the user level all: a plain message gives no push" do
    {space, a, a_row, author} = setup_channel("off")
    {:ok, _} = Platform.Accounts.put_notification_level(a.id, "all")

    # POSITIVE CONTROL: the same person in a "mention" space gets the floor.
    control_space = create_space(%{})
    control_row = join_space(control_space, a, "Avery Off", "mention")
    control_author = create_participant(control_space.id, %{display_name: "Blake Author"})

    control = route!(create_message(control_space.id, control_author.id, "plain update"))
    assert reasons_for(control, control_row) == [:all]
    assert pushes_for(a.id) == ["chat_message"]

    decisions = route!(create_message(space.id, author.id, "plain update"))

    assert reasons_for(decisions, a_row) == []
    assert pushes_for(a.id) == []
  end

  # ── (h) ────────────────────────────────────────────────────────────────────

  test "(h) Off in a DM: plain gives no push; a direct mention pushes" do
    {dm, a, a_row, author} = setup_channel("off", "dm")

    plain = route!(create_message(dm.id, author.id, "hi there"))
    assert reasons_for(plain, a_row) == []
    assert pushes_for(a.id) == []

    mention = route!(create_message(dm.id, author.id, "@[Avery Off] are you there"))
    assert reasons_for(mention, a_row) == [:mention]
    assert pushes_for(a.id) == ["chat_mention"]
  end

  # ── (i) ────────────────────────────────────────────────────────────────────

  test "(i) switching back from Off restores pushes as each mode describes" do
    {space, a, a_row, author} = setup_channel("off")

    off_plain = route!(create_message(space.id, author.id, "plain while off"))
    assert reasons_for(off_plain, a_row) == []
    assert pushes_for(a.id) == []

    a_row = set_mode!(a_row, "mention")
    mention = route!(create_message(space.id, author.id, "@[Avery Off] back?"))
    assert reasons_for(mention, a_row) == [:mention]
    assert pushes_for(a.id) == ["chat_mention"]

    a_row = set_mode!(a_row, "all")
    all_plain = route!(create_message(space.id, author.id, "plain while all"))
    assert reasons_for(all_plain, a_row) == [:all]
    assert pushes_for(a.id) == ["chat_message"]
  end

  # ── (j) ────────────────────────────────────────────────────────────────────

  test "(j) Off: nothing is queued for the heartbeat drain" do
    {space, a, a_row, author} = setup_channel("off")
    # POSITIVE CONTROL: a heartbeat-mode human in the same space is queued.
    h = insert_user("Harper Heartbeat")
    h_row = join_space(space, h, "Harper Heartbeat", "heartbeat")

    route!(create_message(space.id, author.id, "plain update"))

    assert AttentionRouter.pending(a_row.id) == []
    assert [_] = AttentionRouter.pending(h_row.id)
    assert pushes_for(a.id) == []
  end

  # ── (k) ────────────────────────────────────────────────────────────────────

  test "(k) Off: the unread count still counts the message" do
    {space, a, a_row, author} = setup_channel("off")

    decisions = route!(create_message(space.id, author.id, "plain update"))

    assert reasons_for(decisions, a_row) == []
    assert pushes_for(a.id) == []
    assert Chat.unread_counts_for_user(a.id)[space.id] == 1
  end

  # ── (l) ────────────────────────────────────────────────────────────────────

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

  # A channel whose principal agent holds the mutex, with human A in `mode`.
  # Returns the agent decisions for one plain message from a human author.
  defp agent_decisions_with(mode) do
    space = create_space(%{kind: "channel"})
    a = insert_user("Avery Off")
    a_row = join_space(space, a, "Avery Off", mode)
    author = create_participant(space.id, %{display_name: "Blake Author"})

    agent = create_agent("Helper")
    {:ok, holder} = Chat.add_agent_participant(space.id, agent, display_name: "Helper")
    Chat.add_space_agent(space.id, agent.id, role: "principal")
    ActiveAgentStore.set_active(space.id, holder.id)

    decisions = route!(create_message(space.id, author.id, "plain update"))
    _ = pushes_for(a.id)

    {decisions |> Enum.filter(&(&1.participant_id == holder.id)) |> Enum.map(& &1.reason),
     reasons_for(decisions, a_row)}
  end

  test "(l) the mutex holder's decision is the same whether a human is Off or not" do
    {control_agent, control_human} = agent_decisions_with("all")
    {off_agent, off_human} = agent_decisions_with("off")

    assert control_agent == [:active_agent]
    assert off_agent == control_agent
    # The human half differs, which proves the gate ran in the Off run.
    assert control_human == [:all]
    assert off_human == []
  end
end
