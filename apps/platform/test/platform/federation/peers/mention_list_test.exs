defmodule Platform.Federation.Peers.MentionListTest.Inbox do
  @moduledoc """
  A peer inbox on a loopback socket. Reports every envelope to the test and
  answers what the test's Agent holds for its type: `{:ok, delay_ms}` or
  `{:error, status, reason}`; anything not set is a plain 200.
  """

  @behaviour Plug

  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, %{test: test, answers: answers, name: name}) do
    {:ok, raw, conn} = read_body(conn)
    envelope = Jason.decode!(raw)

    {status, body} =
      case Agent.get(answers, &Map.get(&1, {name, envelope["type"]}, {:ok, 0})) do
        {:ok, delay} ->
          Process.sleep(delay)
          {200, %{ok: true, data: %{"message_id" => Ecto.UUID.generate()}}}

        {:error, status, reason} ->
          {status, %{error: reason}}
      end

    send(test, {:inbox, name, envelope["type"], envelope["payload"], status})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end

defmodule Platform.Federation.Peers.MentionListTest do
  @moduledoc """
  Task 01a2b37e stage 4 (ADR 0054, "Mentions between installs"): the list of
  members an install lets the other one mention. What it holds, that it is sent
  apart from the message queue, and what a received one may write.
  """

  # async: false — flips global app env; the connections and the sync run in
  # processes of their own (shared sandbox).
  use Platform.DataCase, async: false

  import Platform.FederationPeerFixtures

  alias Platform.Agents.Agent, as: AgentRow
  alias Platform.Chat
  alias Platform.ExternalUserFixtures
  alias Platform.Federation.Peers
  alias Platform.Federation.Peers.Envelope
  alias Platform.Federation.Peers.Inbound
  alias Platform.Federation.Peers.InboundMentions
  alias Platform.Federation.Peers.InstallIdentity
  alias Platform.Federation.Peers.MentionLimit
  alias Platform.Federation.Peers.MentionList
  alias Platform.Federation.Peers.MentionListSync
  alias Platform.Federation.Peers.NonceCache
  alias Platform.Federation.Peers.PeerConnection
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Federation.Peers.Supervisor, as: PeerSupervisor
  alias PlatformWeb.ChatLive.MentionsHooks

  @list "space.mentionables"

  setup do
    enable_federation!(allow_http: true)
    put_env_restored(:peer_federation_req_options, [])

    for reset <- [&NonceCache.reset/0, &MentionLimit.reset/0] do
      reset.()
      on_exit(reset)
    end

    InstallIdentity.ensure!()
    answers = start_supervised!({Agent, fn -> %{} end}, id: :answers)
    %{answers: answers}
  end

  # ── fixtures ─────────────────────────────────────────────────────────────

  # A peer whose inbox is a real loopback server named `name`.
  defp peer!(ctx, name \\ :one) do
    port = free_port()

    start_supervised!(
      {Bandit,
       plug: {__MODULE__.Inbox, %{test: self(), answers: ctx.answers, name: name}},
       scheme: :http,
       ip: {127, 0, 0, 1},
       port: port,
       startup_log: false},
      id: {:inbox, name}
    )

    remote = remote_install(%{base_url: "http://127.0.0.1:#{port}"})
    {remote, peer_for!(remote)}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp answer!(ctx, name \\ :one, type, answer),
    do: Agent.update(ctx.answers, &Map.put(&1, {name, type}, answer))

  defp share!(peer, setting \\ "off") do
    space = ExternalUserFixtures.channel!()

    %SharedSpace{}
    |> SharedSpace.create_changeset(%{
      peer_id: peer.id,
      local_space_id: space.id,
      remote_space_id: Ecto.UUID.generate(),
      role: "owner"
    })
    |> Ecto.Changeset.put_change(:inbound_mentions, setting)
    |> Repo.insert!()
  end

  defp setting!(shared, value),
    do: shared |> reload() |> Ecto.Changeset.change(inbound_mentions: value) |> Repo.update!()

  defp reload(shared), do: Repo.get!(SharedSpace, shared.id)

  defp person!(shared, name, role \\ "member") do
    user = ExternalUserFixtures.create_user!(%{name: name})

    {:ok, participant} =
      Chat.add_participant(shared.local_space_id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: name,
        role: role,
        joined_at: DateTime.utc_now()
      })

    {user, participant}
  end

  defp agent!(shared, name) do
    n = System.unique_integer([:positive])
    agent = Repo.insert!(%AgentRow{slug: "listed-#{n}", name: name, status: "active"})

    {:ok, participant} =
      Chat.add_agent_participant(shared.local_space_id, agent, display_name: name)

    Chat.add_space_agent(shared.local_space_id, agent.id, role: "member")
    {agent, participant}
  end

  defp entry(name, kind \\ "person"),
    do: %{"ref" => Ecto.UUID.generate(), "name" => name, "kind" => kind}

  defp listed(payload), do: for(m <- payload["members"], do: {m["name"], m["kind"]})

  defp start_sync!(opts \\ []),
    do: start_supervised!({MentionListSync, [interval: 3_600_000] ++ opts})

  # A signed envelope from `remote`, through the real verifier and dispatch.
  defp deliver(remote, type \\ @list, payload) do
    {raw, headers} = envelope(remote, type, payload, ts: System.system_time(:millisecond))
    {:ok, verified} = Envelope.verify(raw, headers, System.system_time(:millisecond))
    Inbound.handle(verified)
  end

  defp list(shared, members, mentions \\ "people_and_agents"),
    do: %{"space_id" => shared.local_space_id, "mentions" => mentions, "members" => members}

  # ── what a list holds ────────────────────────────────────────────────────

  describe "payload/1" do
    test "off names nobody, people only people, people_and_agents both", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer)
      person!(shared, "Kim")
      agent!(shared, "Nova")

      off = MentionList.payload(shared)
      assert off["members"] == []
      assert off["mentions"] == "off"
      assert off["space_id"] == shared.remote_space_id

      people = shared |> setting!("people") |> MentionList.payload()
      assert listed(people) == [{"Kim", "person"}]
      assert people["mentions"] == "people"

      both = shared |> setting!("people_and_agents") |> MentionList.payload()
      assert listed(both) == [{"Kim", "person"}, {"Nova", "agent"}]
      assert both["mentions"] == "people_and_agents"
    end

    test "nothing but name, kind and ref leaves: no email and no local id", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer, "people_and_agents")
      {user, user_p} = person!(shared, "Kim")
      {agent, agent_p} = agent!(shared, "Nova")

      payload = MentionList.payload(shared)
      assert Enum.sort(Map.keys(payload)) == ~w(members mentions space_id)
      for m <- payload["members"], do: assert(Enum.sort(Map.keys(m)) == ~w(kind name ref))

      json = Jason.encode!(payload)

      for secret <-
            [user.email, user.id, user_p.id, agent.id, agent_p.id, agent.slug] ++
              [shared.id, shared.local_space_id],
          do: refute(json =~ secret)

      # The same member keeps its ref, so an unchanged list is the same list.
      assert MentionList.payload(shared) == payload
    end

    test "left out: shared names, brackets, email addresses, whoever cannot be meant", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer, "people_and_agents")
      person!(shared, "Kim")
      person!(shared, "kim")
      person!(shared, "Lee [ops]")
      person!(shared, "sam@example.com")
      {gone, _} = person!(shared, "Gone")
      Repo.update!(Ecto.Changeset.change(gone, archived_at: DateTime.utc_now()))
      {_, off_roster} = agent!(shared, "Off Roster")
      {:ok, _} = Chat.update_participant(off_roster, %{role: "observer"})

      {:ok, _} =
        Chat.add_participant(shared.local_space_id, %{
          participant_type: "system",
          participant_id: Ecto.UUID.generate(),
          display_name: "Pat (via Remote)",
          joined_at: DateTime.utc_now()
        })

      # POSITIVE CONTROL: one member who can be mentioned.
      person!(shared, "Robin")
      assert listed(MentionList.payload(shared)) == [{"Robin", "person"}]
    end

    test "an archived channel names nobody and gives no reason", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer, "people")
      person!(shared, "Kim")
      {:ok, _} = shared.local_space_id |> Chat.get_space() |> Chat.archive_space()

      assert MentionList.payload(shared) ==
               %{"space_id" => shared.remote_space_id, "members" => []}
    end
  end

  # ── sending ──────────────────────────────────────────────────────────────

  describe "MentionListSync" do
    test "sends each channel's list once, and again only when it changed", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer, "people")
      person!(shared, "Kim")
      start_sync!()
      :ok = MentionListSync.sync()

      assert_received {:inbox, :one, @list, payload, 200}
      assert payload["space_id"] == shared.remote_space_id
      assert listed(payload) == [{"Kim", "person"}]

      :ok = MentionListSync.sync()
      refute_received {:inbox, _, @list, _, _}

      person!(shared, "Lee")
      :ok = MentionListSync.sync()
      assert_received {:inbox, :one, @list, payload, 200}
      assert listed(payload) == [{"Kim", "person"}, {"Lee", "person"}]
    end

    test "a change of the setting is sent at once: off empties the other side", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer)
      {admin, _} = person!(shared, "Kim", "admin")
      start_sync!()
      :ok = MentionListSync.sync()
      assert_received {:inbox, :one, @list, %{"mentions" => "off", "members" => []}, 200}

      {:ok, _} = Peers.set_inbound_mentions(admin.id, shared.local_space_id, "people")
      assert_receive {:inbox, :one, @list, %{"mentions" => "people"} = payload, 200}, 5_000
      assert listed(payload) == [{"Kim", "person"}]

      {:ok, _} = Peers.set_inbound_mentions(admin.id, shared.local_space_id, "off")
      assert_receive {:inbox, :one, @list, %{"mentions" => "off", "members" => []}, 200}, 5_000
    end

    test "a refusal never reaches the message queue: a message still arrives", ctx do
      {_remote, peer} = peer!(ctx)
      answer!(ctx, @list, {:error, 400, "unsupported_type"})
      shared = share!(peer, "people")
      {_, author} = person!(shared, "Kim")

      # A threshold of one: a single refusal in the queue would open it.
      {:ok, _} =
        PeerSupervisor.start_peer(peer, failure_threshold: 1, base_backoff_ms: 60_000)

      on_exit(fn -> PeerSupervisor.stop_peer(peer.id) end)
      {:ok, _} = PeerConnection.status(peer.id)

      start_sync!()
      :ok = MentionListSync.sync()
      assert_receive {:inbox, :one, @list, _payload, 400}, 5_000

      assert {:ok, %{breaker: :closed, consecutive_failures: 0, queue_len: 0}} =
               PeerConnection.status(peer.id)

      {:ok, message} =
        Chat.post_message(%{
          space_id: shared.local_space_id,
          participant_id: author.id,
          content_type: "text",
          content: "still here"
        })

      id = message.id
      assert_receive {:inbox, :one, "message.replicate", %{"message_id" => ^id}, 200}, 5_000
    end

    test "after unsupported_type the peer is left alone until the hold is over", ctx do
      {_remote, peer} = peer!(ctx)
      answer!(ctx, @list, {:error, 400, "unsupported_type"})
      share!(peer, "people")
      share!(peer, "people")
      start_sync!(unsupported_hold: 400)
      :ok = MentionListSync.sync()
      # Two channels, one refusal: the peer does not know the type.
      assert_received {:inbox, :one, @list, _, 400}
      :ok = MentionListSync.sync()
      refute_received {:inbox, _, @list, _, _}

      answer!(ctx, @list, {:ok, 0})
      Process.sleep(450)
      :ok = MentionListSync.sync()
      assert_received {:inbox, :one, @list, _, 200}
      assert_received {:inbox, :one, @list, _, 200}
    end

    test "after a failure the last acknowledged list is sent again", ctx do
      {_remote, peer} = peer!(ctx)
      shared = share!(peer, "off")
      person!(shared, "Kim")
      start_sync!()
      :ok = MentionListSync.sync()
      assert_received {:inbox, :one, @list, %{"mentions" => "off"}, 200}

      # The peer may have stored this one although we heard an error.
      answer!(ctx, @list, {:error, 503, "unavailable"})
      setting!(shared, "people")
      :ok = MentionListSync.sync()
      assert_received {:inbox, :one, @list, %{"mentions" => "people"}, 503}

      answer!(ctx, @list, {:ok, 0})
      setting!(shared, "off")
      :ok = MentionListSync.sync()
      assert_received {:inbox, :one, @list, %{"mentions" => "off", "members" => []}, 200}
    end

    test "a slow peer does not delay another", ctx do
      {_remote, slow} = peer!(ctx, :slow)
      {_remote, quick} = peer!(ctx, :quick)
      answer!(ctx, :slow, @list, {:ok, 1_500})
      share!(slow, "people")
      share!(quick, "people")

      start_sync!()
      assert_receive {:inbox, first, @list, _, 200}, 5_000
      assert first == :quick
      refute_received {:inbox, :slow, _, _, _}
      # POSITIVE CONTROL: the slow one was asked in the same round.
      assert_receive {:inbox, :slow, @list, _, 200}, 5_000
      :ok = MentionListSync.sync()
    end

    test "federation off: nothing starts" do
      put_env_restored(:peer_federation_enabled, false)
      assert MentionListSync.start_link(interval: 3_600_000) == :ignore
      assert MentionListSync.peer_changed(Ecto.UUID.generate()) == :ok
    end
  end

  # ── receiving ────────────────────────────────────────────────────────────

  describe "a received list" do
    test "replaces the stored one, tells open windows, adds and notifies nobody", ctx do
      {remote, peer} = peer!(ctx)
      shared = share!(peer)
      space_id = shared.local_space_id
      before = Chat.list_participants(space_id)
      :ok = Chat.PubSub.subscribe(space_id)

      kim = entry("Kim")

      assert deliver(remote, list(shared, [kim, entry("Nova", "agent")])) ==
               {:ok, :mentionables_stored}

      assert_receive {:shared_space_changed, ^space_id}
      row = reload(shared)
      assert Enum.map(row.peer_mentionables, & &1["name"]) == ["Kim", "Nova"]
      assert %DateTime{} = row.peer_mentionables_at
      assert row.peer_inbound_mentions == "people_and_agents"
      # This install's own setting is not the peer's to choose.
      assert row.inbound_mentions == "off"
      assert Chat.list_participants(space_id) == before

      # The same list again changes nothing a window shows.
      {:ok, _} = deliver(remote, list(shared, row.peer_mentionables))
      refute_receive {:shared_space_changed, _}, 50

      {:ok, _} = deliver(remote, list(shared, [], "off"))
      assert %{peer_mentionables: [], peer_inbound_mentions: "off"} = reload(shared)
      assert_receive {:shared_space_changed, ^space_id}
    end

    test "off stores nobody, whatever else it carries", ctx do
      {remote, peer} = peer!(ctx)
      shared = share!(peer)
      {:ok, _} = deliver(remote, list(shared, [entry("Kim")], "off"))
      assert reload(shared).peer_mentionables == []
    end

    test "an unknown or missing setting is stored as unknown, not as off", ctx do
      {remote, peer} = peer!(ctx)
      shared = share!(peer)

      for payload <- [
            list(shared, [], "everyone"),
            list(shared, [], %{"off" => true}),
            Map.delete(list(shared, []), "mentions")
          ] do
        {:ok, _} = deliver(remote, payload)
        row = reload(shared)
        assert row.peer_inbound_mentions == nil
        assert %DateTime{} = row.peer_mentionables_at
      end
    end

    test "another peer's channel is refused and stays as it was", ctx do
      {_remote, peer} = peer!(ctx)
      other = remote_install()
      peer_for!(other)
      shared = share!(peer)

      assert deliver(other, list(shared, [entry("Mallory")])) == {:error, :unknown_shared_space}
      assert %{peer_mentionables: [], peer_mentionables_at: nil} = reload(shared)
    end

    test "a list of 201, one that is no list and a malformed channel are refused", ctx do
      {remote, peer} = peer!(ctx)
      shared = share!(peer)
      many = for n <- 1..201, do: entry("Member #{n}")

      for payload <- [
            list(shared, many),
            list(shared, %{"0" => entry("Kim")}),
            Map.delete(list(shared, []), "members"),
            %{list(shared, []) | "space_id" => "not-a-uuid"}
          ],
          do: assert(deliver(remote, payload) == {:error, :invalid_payload})

      assert reload(shared).peer_mentionables_at == nil

      # POSITIVE CONTROL: 200 are taken.
      {:ok, _} = deliver(remote, list(shared, Enum.take(many, 200)))
      assert length(reload(shared).peer_mentionables) == 200
    end

    test "bad entries are dropped, names cleaned as an author's, extra keys ignored", ctx do
      {remote, peer} = peer!(ctx)
      shared = share!(peer)

      bad = [
        "Kim",
        %{entry("No Ref") | "ref" => "x"},
        entry("Robot", "system"),
        %{entry("x") | "name" => 7},
        entry("  "),
        entry("Lee [ops]"),
        entry("Nul\0l"),
        Map.delete(entry("No Kind"), "kind")
      ]

      good = Map.put(entry(" Kim\nLane "), "email", "kim@example.com")
      {:ok, _} = deliver(remote, list(shared, bad ++ [good, entry("KIM LANE")]))
      assert [stored] = reload(shared).peer_mentionables
      assert %{"name" => "Kim Lane", "kind" => "person"} = stored
      assert Enum.sort(Map.keys(stored)) == ~w(kind name ref)
    end

    test "a revoke empties it, and a list that comes after is refused", ctx do
      {remote, peer} = peer!(ctx)
      shared = share!(peer)
      space_id = shared.local_space_id
      {:ok, _} = deliver(remote, list(shared, [entry("Kim")]))
      assert [_] = reload(shared).peer_mentionables

      :ok = Chat.PubSub.subscribe(space_id)
      # The peer revoked us: its notice arrives here.
      assert deliver(remote, "relationship.revoke", %{}) == {:ok, :revoked}

      assert %{
               status: "revoked",
               peer_mentionables: [],
               peer_mentionables_at: nil,
               peer_inbound_mentions: nil
             } = reload(shared)

      assert_receive {:shared_space_changed, ^space_id}

      # Past the verifier, which refuses a revoked peer altogether.
      assert MentionList.accept(peer, list(shared, [entry("Kim")])) ==
               {:error, :unknown_shared_space}
    end
  end

  # ── there and back ───────────────────────────────────────────────────────

  test "what one install lists, the other offers, and the picked mention resolves", ctx do
    {remote, peer} = peer!(ctx)
    # `here` is the listing install's channel, `there` stands for the copy the
    # other install keeps of it.
    here = share!(peer, "people_and_agents")
    {_, kim} = person!(here, "Kim (Ops)")
    {_, nova} = agent!(here, "Nova")
    there = share!(peer)

    members = MentionList.payload(here)["members"]
    {:ok, _} = deliver(remote, list(there, members))

    shared = there.local_space_id |> Chat.get_space() |> Peers.shared_channel(nil)
    peer_opt = %{install: shared.install, members: shared.peer_members, off?: shared.peer_off?}

    picked =
      for %{on_install: _} = s <- MentionsHooks.build_suggestions("", %{}, peer: peer_opt),
          do: "@" <> "[" <> s.name <> "]"

    assert length(picked) == 2

    fields = %{
      content: Enum.join(picked, " "),
      author_kind: "person",
      author_key: "remote-author-1"
    }

    space = Chat.get_space(here.local_space_id)

    assert Enum.sort(InboundMentions.resolve(peer, here, space, fields)) ==
             Enum.sort([kim.id, nova.id])
  end
end
