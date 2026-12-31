defmodule PlatformWeb.ChatPeopleGroupE2eTest do
  @moduledoc """
  End-to-end cases for people-only group chats (task 01a2c911 stage 3).

  One test per e2e case of the stage, following its setup, actions and
  expected outcome as literally as a test can:

    * groups are made through `Chat.create_group_conversation/3`, the path
      the product uses;
    * choices are made by clicking the chat's Notifications picker in a
      connected `ChatLive`, which writes through `NotificationModeHooks`;
    * a member is "present" while a connected `ChatLive` of theirs tracks
      them in the space's presence, and "not present" once that is untracked;
    * routing is `AttentionRouter.route/1`; decisions are read from its
      return value AND from the `[:platform, :chat, :attention_routed]`
      telemetry;
    * pushes go through the real `Platform.Push.send_to_user/2` (archived
      gate, notification-level gate, unread stamp) to APNs, whose requests
      land in the `Req.Test` stub (`config/test.exs`). Every member has an
      APNs device, so a missing push is a decision, not a missing device.

  The only seam replaced is the notifications module: the router skips push
  in the test env under the default one, so this test's module forwards to
  `Platform.Push.send_to_user/2` unchanged.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, AttentionRouter, Message, Participant, Presence}
  alias Platform.Mobile.{ApnsDevice, AppSession}
  alias Platform.Push.APNs
  alias Platform.Repo

  @title "button[data-role='space-title']"
  @row "#space-sheet button[data-role='space-sheet-notifications']"
  @option "#space-sheet button[data-role='space-sheet-notifications-option']"
  @default "#space-sheet [data-role='space-sheet-notifications-default']"
  @reason "#space-sheet [data-role='space-sheet-notifications-default-reason']"
  @topic "org.example.chat"
  @apns_env ~w(APNS_KEY_ID APNS_TEAM_ID APNS_TOPIC APNS_AUTH_KEY)

  defmodule StubAgentChat do
    def chat(message, _opts) do
      {:ok, %{content: "reply: #{message}", model: "stub", usage: %{}}}
    end
  end

  # Forwards to the real push path. The router only calls a notifications
  # module other than `Platform.Notifications` in the test env.
  defmodule ForwardToPush do
    def fan_out_to_user(user_id, payload, _opts \\ []) do
      Platform.Push.send_to_user(user_id, payload)
    end

    def fan_out_to_humans(ids, payload, _opts \\ []) do
      Enum.each(ids, &Platform.Push.send_to_user(&1, payload))
    end
  end

  setup do
    previous_module = Application.get_env(:platform, :chat_agent_module)
    previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
    saved_env = Map.new(@apns_env, &{&1, System.get_env(&1)})
    saved_apns = Application.get_env(:platform, :apns)

    Application.put_env(:platform, :chat_agent_module, StubAgentChat)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    Application.put_env(:platform, :notifications_module, ForwardToPush)
    Enum.each(@apns_env, &System.delete_env/1)
    :persistent_term.erase({APNs, :provider_jwt})
    Application.put_env(:platform, :apns, apns_config())

    on_exit(fn ->
      Application.put_env(:platform, :chat_agent_module, previous_module)
      Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode)
      Application.delete_env(:platform, :notifications_module)

      Enum.each(saved_env, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      if saved_apns,
        do: Application.put_env(:platform, :apns, saved_apns),
        else: Application.delete_env(:platform, :apns)

      :persistent_term.erase({APNs, :provider_jwt})
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)

    store = Process.whereis(ActiveAgentStore) || start_supervised!({ActiveAgentStore, []})
    Sandbox.allow(Repo, self(), store)

    test_pid = self()

    Req.Test.stub(APNs, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      token = conn.request_path |> String.split("/") |> List.last()
      send(test_pid, {:apns_request, token, Jason.decode!(raw)})
      conn |> Plug.Conn.put_status(200) |> Req.Test.json(%{})
    end)

    Req.Test.allow(APNs, self(), router)

    handler_id = "people-group-e2e-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:platform, :chat, :attention_routed],
        fn _event, _measurements, meta, _cfg ->
          send(test_pid, {:routed, meta.message_id, meta.recipient_id, meta.reason})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok
  end

  # ── fixtures ──────────────────────────────────────────────────────────

  defp apns_config do
    ec_key = :public_key.generate_key({:namedCurve, :secp256r1})
    pem = :public_key.pem_encode([:public_key.pem_entry_encode(:PrivateKeyInfo, ec_key)])
    [key_id: "TESTKEY001", team_id: "TESTTEAM01", topic: @topic, auth_key: pem]
  end

  # A person with one registered APNs device; `token` names the device.
  defp person!(name) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        name: name,
        email: "people-e2e-#{n}@example.com",
        oidc_sub: "people-e2e-#{n}"
      })

    session =
      Repo.insert!(%AppSession{
        user_id: user.id,
        token_hash: :crypto.strong_rand_bytes(32),
        app_install_id: "install-#{n}"
      })

    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    Repo.insert!(%ApnsDevice{
      user_id: user.id,
      app_session_id: session.id,
      app_install_id: session.app_install_id,
      token: token,
      environment: "production",
      bundle_id: @topic,
      last_registered_at: DateTime.utc_now()
    })

    # The personal level is at its default.
    assert Platform.Accounts.notification_level(user.id) == "mentions"

    %{user: user, token: token}
  end

  defp agent! do
    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{
        slug: "people-e2e-agent-#{System.unique_integer([:positive])}",
        name: "Helper",
        status: "active",
        max_concurrent: 1,
        sandbox_mode: "off",
        model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
      })
      |> Repo.insert()

    agent
  end

  defp row!(space, user) do
    Repo.get_by!(Participant,
      space_id: space.id,
      participant_type: "user",
      participant_id: user.id
    )
  end

  defp stored(row), do: Repo.get!(Participant, row.id)

  # ── presence ──────────────────────────────────────────────────────────

  defp present?(space, user), do: Map.has_key?(Presence.list_space(space.id), user.id)

  defp await(fun, tries \\ 50) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("presence did not settle")

      true ->
        Process.sleep(20)
        await(fun, tries - 1)
    end
  end

  # The person opens the chat: a connected ChatLive, which tracks them.
  defp open_chat(person, space) do
    {:ok, view, _html} =
      build_conn()
      |> init_test_session(current_user_id: person.user.id)
      |> live(~p"/chat/#{Chat.space_path_segment(space)}")

    await(fn -> present?(space, person.user) end)
    view
  end

  # The person leaves: their presence in the space is dropped.
  defp leave(view, person, space) do
    :ok = Presence.untrack_in_space(view.pid, space.id, person.user.id)
    await(fn -> not present?(space, person.user) end)
  end

  # ── the picker ────────────────────────────────────────────────────────

  defp open_picker(view) do
    view |> element(@title) |> render_click()
    view |> element("#space-sheet button[data-seg='space']") |> render_click()
    view |> element(@row) |> render_click()
  end

  defp choose(view, mode) do
    open_picker(view)
    view |> element("#{@option}[data-mode='#{mode}']") |> render_click()
  end

  defp checked(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{@option}[aria-checked='true']")
    |> LazyHTML.attribute("data-mode")
  end

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  # ── messages, decisions and pushes ────────────────────────────────────

  defp post!(space, author_row, content) do
    {:ok, message} =
      %Message{}
      |> Message.changeset(%{
        space_id: space.id,
        participant_id: author_row.id,
        content_type: "text",
        content: content
      })
      |> Repo.insert()

    {:ok, decisions} = AttentionRouter.route(message)
    :ok = GenServer.call(AttentionRouter, :__drain__)

    %{message: message, decisions: decisions, telemetry: routed(message.id, [])}
  end

  defp routed(message_id, acc) do
    receive do
      {:routed, ^message_id, recipient, reason} ->
        routed(message_id, [{recipient, reason} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The reasons `row` got for this message. The router's return value and
  # its telemetry must agree.
  defp reasons(post, row) do
    returned = for %{participant_id: id, reason: r} <- post.decisions, id == row.id, do: r
    emitted = for {id, r} <- post.telemetry, id == row.id, do: r

    assert returned == emitted,
           "router returned #{inspect(returned)}, telemetry #{inspect(emitted)}"

    returned
  end

  # The kinds of the APNs pushes the person's device got for this message.
  defp pushes(post, person) do
    message_id = post.message.id
    token = person.token
    collect_pushes(message_id, token, [])
  end

  defp collect_pushes(message_id, token, acc) do
    receive do
      {:apns_request, ^token, %{"message_id" => ^message_id, "kind" => kind}} ->
        collect_pushes(message_id, token, [kind | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # Three people, A, B and C, in a group made the product's way.
  defp three_people do
    a = person!("Avery")
    b = person!("Blake")
    c = person!("Casey")

    {:ok, space} =
      Chat.create_group_conversation(a.user.id, [
        %{type: "user", id: b.user.id},
        %{type: "user", id: c.user.id}
      ])

    assert space.kind == "group"
    assert Chat.people_only_group?(space, Chat.list_participants(space.id))

    %{
      space: space,
      a: a,
      b: b,
      c: c,
      a_row: row!(space, a.user),
      b_row: row!(space, b.user),
      c_row: row!(space, c.user)
    }
  end

  defp at_defaults!(row) do
    s = stored(row)
    assert s.attention_mode == "mention"
    refute Participant.notification_mode_chosen?(s)
  end

  # ── case 1 (validation 01a2c918-e94c-7001) ────────────────────────────

  test "e2e 1: people-only group at defaults: C (away) gets :all and one push, B (present) gets :all and no push" do
    w = three_people()
    Enum.each([w.a_row, w.b_row, w.c_row], &at_defaults!/1)

    # B has the space open; C does not.
    _b_view = open_chat(w.b, w.space)
    refute present?(w.space, w.c.user)

    post = post!(w.space, w.a_row, "lunch at 1?")

    assert reasons(post, w.c_row) == [:all]
    assert pushes(post, w.c) == ["chat_message"]

    assert reasons(post, w.b_row) == [:all]
    assert pushes(post, w.b) == []

    assert reasons(post, w.a_row) == []
    assert pushes(post, w.a) == []

    # No data row was rewritten.
    at_defaults!(w.b_row)
    at_defaults!(w.c_row)
  end

  # Anti-vacuity for case 1's "no push because B is present": the same
  # member with the same device is pushed once they are away.
  test "e2e 1 control: B gets the push once B leaves the space" do
    w = three_people()
    b_view = open_chat(w.b, w.space)
    leave(b_view, w.b, w.space)

    post = post!(w.space, w.a_row, "lunch at 1?")

    assert reasons(post, w.b_row) == [:all]
    assert pushes(post, w.b) == ["chat_message"]
  end

  # ── case 2 (validation 01a2c918-e94c-7002) ────────────────────────────

  test "e2e 2: Off and an explicit Mentions win over the people-only default" do
    w = three_people()

    # C chooses Off in the picker; B chooses Mentions. Then both leave.
    c_view = open_chat(w.c, w.space)
    choose(c_view, "off")
    leave(c_view, w.c, w.space)

    b_view = open_chat(w.b, w.space)
    choose(b_view, "mention")
    leave(b_view, w.b, w.space)

    b = stored(w.b_row)
    assert b.attention_mode == "mention"
    assert Participant.notification_mode_chosen?(b)
    assert stored(w.c_row).attention_mode == "off"

    plain = post!(w.space, w.a_row, "lunch at 1?")
    assert reasons(plain, w.b_row) == []
    assert pushes(plain, w.b) == []
    assert reasons(plain, w.c_row) == []
    assert pushes(plain, w.c) == []

    here = post!(w.space, w.a_row, "@[here] leaving now")
    assert reasons(here, w.b_row) == [:here]
    assert pushes(here, w.b) == ["chat_message"]
    assert reasons(here, w.c_row) == []
    assert pushes(here, w.c) == []

    to_c = post!(w.space, w.a_row, "@[Casey] are you coming?")
    assert reasons(to_c, w.c_row) == [:mention]
    assert pushes(to_c, w.c) == ["chat_mention"]

    to_b = post!(w.space, w.a_row, "@[Blake] can you bring it?")
    assert reasons(to_b, w.b_row) == [:mention]
    assert pushes(to_b, w.b) == ["chat_mention"]
  end

  # ── case 3 (validation 01a2c918-e94c-7003) ────────────────────────────

  test "e2e 3: a group with an agent keeps mention-only; the DM rule is unchanged" do
    a = person!("Avery")
    b = person!("Blake")
    agent = agent!()

    {:ok, group} =
      Chat.create_group_conversation(a.user.id, [
        %{type: "user", id: b.user.id},
        %{type: "agent", id: agent.id}
      ])

    assert group.kind == "group"
    refute Chat.people_only_group?(group, Chat.list_participants(group.id))

    {:ok, dm} = Chat.find_or_create_dm(a.user.id, "user", b.user.id)
    assert dm.kind == "dm"

    a_row = row!(group, a.user)
    b_row = row!(group, b.user)
    at_defaults!(b_row)
    refute present?(group, b.user)
    refute present?(dm, b.user)

    plain = post!(group, a_row, "lunch at 1?")
    assert reasons(plain, b_row) == []
    assert pushes(plain, b) == []

    mention = post!(group, a_row, "@[Blake] can you bring it?")
    assert reasons(mention, b_row) == [:mention]
    assert pushes(mention, b) == ["chat_mention"]

    dm_plain = post!(dm, row!(dm, a.user), "lunch at 1?")
    assert reasons(dm_plain, row!(dm, b.user)) == [:all]
    assert pushes(dm_plain, b) == ["chat_message"]

    # B's picker in the group: Mentions, no Default marker or reason.
    view = open_chat(b, group)
    open_picker(view)
    assert checked(view) == ["mention"]
    refute has_element?(view, @default)
    refute has_element?(view, @reason)
  end

  # ── case 4 (validation 01a2c918-e94c-7004, amended setup) ─────────────

  test "e2e 4: an agent joining reverts default followers to mentions; explicit All persists; leaving restores" do
    w = three_people()

    # C chooses Mentions, then All, in the picker; then leaves.
    c_view = open_chat(w.c, w.space)
    choose(c_view, "mention")
    choose(c_view, "all")
    leave(c_view, w.c, w.space)

    c = stored(w.c_row)
    assert c.attention_mode == "all"
    assert Participant.notification_mode_chosen?(c)
    at_defaults!(w.b_row)

    # The agent joins.
    agent = agent!()
    {:ok, agent_row} = Chat.add_agent_participant(w.space.id, agent, display_name: "Helper")

    with_agent = post!(w.space, w.a_row, "lunch at 1?")
    assert reasons(with_agent, w.b_row) == []
    assert pushes(with_agent, w.b) == []
    assert reasons(with_agent, w.c_row) == [:all]
    assert pushes(with_agent, w.c) == ["chat_message"]

    b_view = open_chat(w.b, w.space)
    open_picker(b_view)
    assert checked(b_view) == ["mention"]
    refute has_element?(b_view, @default)
    refute has_element?(b_view, @reason)
    leave(b_view, w.b, w.space)

    # The agent leaves.
    {:ok, _} = Chat.remove_participant(agent_row)

    without_agent = post!(w.space, w.a_row, "lunch at 1?")
    assert reasons(without_agent, w.b_row) == [:all]
    assert pushes(without_agent, w.b) == ["chat_message"]

    b_view = open_chat(w.b, w.space)
    open_picker(b_view)
    assert checked(b_view) == ["all"]
    assert text(b_view, @default) == "Default"
    assert text(b_view, @reason) == "Default for groups of people"
    leave(b_view, w.b, w.space)

    # The membership changes wrote no mode.
    at_defaults!(w.b_row)
    c = stored(w.c_row)
    assert c.attention_mode == "all"
    assert Participant.notification_mode_chosen?(c)
  end
end
