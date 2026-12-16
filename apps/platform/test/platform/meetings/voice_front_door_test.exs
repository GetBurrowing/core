defmodule Platform.Meetings.VoiceFrontDoorTest do
  @moduledoc """
  `Platform.Meetings.VoiceFrontDoor` (task 01a2239d stage 2): a text turn to
  the front door (`meeting-assistant`) is answered by the router or by the
  agent the router names, relayed into the user<->front door DM as the front
  door, and never left silent.

  The test plays the router and agent B: it waits for the hop message the
  front door posts as the user in the user's DM with that agent, then posts
  (or streams) the agent's reply there. Fixture names are generic.
  """

  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  require Logger

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Chat.{Message, ReplyFailure}
  alias Platform.Federation.RuntimePresence
  alias Platform.Meetings.{OnDeviceVoice, VoiceFrontDoor}
  alias Platform.Repo

  doctest Platform.Meetings.VoiceFrontDoor

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    pid = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Sandbox.allow(Repo, self(), pid)

    keys = [:voice_front_door_timeout_ms, :codex_auth_file]
    previous = Map.new(keys, &{&1, Application.fetch_env(:platform, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    Application.put_env(:platform, :voice_front_door_timeout_ms, 5_000)
    # Built-in agents are not answerable here: no provider credentials.
    Application.put_env(:platform, :codex_auth_file, Path.join(tmp_dir, "absent.json"))

    user = user!()
    front_door = front_door!()
    # "Bea" sorts before "Router": the router is picked by recent DM use,
    # not by name.
    bea = online_agent!("Bea", %{"description" => "owns the launch deck"})
    router = online_agent!("Router")
    {:ok, _} = said_before(user, router)

    {:ok, fd} = OnDeviceVoice.open(user, front_door)
    :ok = Chat.PubSub.subscribe(fd.space_id)

    {:ok, user: user, front_door: front_door, fd: fd, router: router, bea: bea, tmp_dir: tmp_dir}
  end

  test "the router answers directly: relayed as the front door, answered_by the router",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, origin} = ask(fd, front_door, "what time is the standup", "ct-1")
    fd = OnDeviceVoice.mark_turn(fd, origin)

    hop = hop!(user, router)
    assert hop.content == "what time is the standup"

    assert hop.metadata["front_door"]["hop"] == "route"
    assert hop.metadata["front_door"]["origin_message_id"] == origin.id
    assert router.id in hop.metadata["front_door"]["roster"]
    assert bea.id in hop.metadata["front_door"]["roster"]
    refute front_door.id in hop.metadata["front_door"]["roster"]
    assert hop.metadata["input"] == "on_device"
    assert hop.metadata["client_turn_id"] == "ct-1:fd"

    reply_as(user, router, "It is at nine.")
    done!(pid)

    [answer] = fd_replies(fd)
    assert answer.content == "It is at nine."
    assert answer.metadata["front_door"]["answered_by"] == router.id
    assert answer.metadata["front_door"]["hop_space_id"] == hop.space_id
    assert OnDeviceVoice.agent_reply?(fd, answer)
    assert dm_messages(user, bea) == []

    # The answer needs no SOUL/IDENTITY files (stage 3: a row the migration
    # inserted has none until ensure_agent/0 backfills them).
    assert Platform.Agents.MemoryContext.get_workspace_file(front_door.id, "SOUL.md") == nil
  end

  test "the stored hop holds only the words; the router is handed the roster and the rule",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, _origin} = ask(fd, front_door, "who owns the deck", "ct-2")
    hop = hop!(user, router)

    assert hop.content == "who owns the deck"
    refute hop.content =~ "route"

    body = OnDeviceVoice.agent_content(hop)
    assert String.starts_with?(body, "who owns the deck\n\n" <> OnDeviceVoice.instruction())
    assert body =~ "[[route:<agent_id>]]"
    assert body =~ "#{bea.id} · Bea · owns the launch deck"
    assert body =~ "#{router.id} · Router"

    reply_as(user, router, "Bea does.")
    done!(pid)
  end

  test "an explicit name skips the router: the words go straight to that agent",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, _origin} = ask(fd, front_door, "ask Bea if the deck is done", "ct-3")

    hop = hop!(user, bea)
    assert hop.metadata["front_door"]["hop"] == "forward"
    assert hop.content == "ask Bea if the deck is done"
    refute hop_in?(user, router)

    reply_as(user, bea, "It is done.")
    done!(pid)

    [answer] = fd_replies(fd)
    assert answer.content == "Asking Bea. From Bea: It is done."
    assert answer.metadata["front_door"]["answered_by"] == bea.id
  end

  test "an answer from the install's Burrow carries no Asking line and no From prefix",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    # Bea becomes the install's Burrow (slug burrow, install-managed runtime),
    # which the front door fronts (task 01a2239d, Moore's audit).
    bea = install_burrow!(bea)
    assert VoiceFrontDoor.install_burrow?(bea)
    refute VoiceFrontDoor.install_burrow?(router)

    {pid, _origin} = ask(fd, front_door, "ask Bea if the deck is done", "ct-ib")
    hop = hop!(user, bea)
    assert hop.metadata["front_door"]["hop"] == "forward"

    chunk_as(user, bea, "It is done. ")
    assert_receive {:agent_reply_chunk, %{text: "It is done. "}}, 2_000
    reply_as(user, bea, "It is done.")
    done!(pid)

    [answer] = fd_replies(fd)
    assert answer.content == "It is done."
    assert answer.metadata["front_door"]["answered_by"] == bea.id

    {:messages, mailbox} = Process.info(self(), :messages)

    refute Enum.any?(mailbox, fn
             {:agent_reply_chunk, %{text: text}} -> text =~ "Asking" or text =~ "From "
             _ -> false
           end)
  end

  test "a route marker forwards once: Asking first, then the attributed streamed answer",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, _origin} = ask(fd, front_door, "is the launch deck done", "ct-4")

    hop = hop!(user, router)
    # A marker streamed by the router is never relayed.
    chunk_as(user, router, "[[route:")
    reply_as(user, router, "[[route:#{bea.id}]]")

    assert_receive {:agent_reply_chunk, %{text: "Asking Bea. ", chunk_id: chunk_id} = first},
                   2_000

    assert first.participant_id == fd.agent_participant_id
    assert first.space_id == fd.space_id

    forwarded = hop!(user, bea)
    assert forwarded.content == "is the launch deck done"
    assert forwarded.metadata["front_door"]["hop"] == "forward"

    chunk_as(user, bea, "It is done. ")

    assert_receive {:agent_reply_chunk,
                    %{chunk_id: ^chunk_id, text: "Asking Bea. From Bea: It is done. "}},
                   2_000

    reply_as(user, bea, "It is done. Ship it.")
    done!(pid)

    [answer] = fd_replies(fd)
    assert answer.content == "Asking Bea. From Bea: It is done. Ship it."
    assert answer.metadata["front_door"]["answered_by"] == bea.id
    refute answer.content =~ "[[route"
    assert length(dm_messages(user, bea) |> Enum.filter(&VoiceFrontDoor.hop?/1)) == 1
    assert hop.space_id != forwarded.space_id

    {:messages, mailbox} = Process.info(self(), :messages)

    refute Enum.any?(mailbox, fn
             {:agent_reply_chunk, %{text: text}} -> text =~ "[["
             _ -> false
           end)
  end

  # Stage 6 (reviewer's note): people never see a route marker in any DM.
  test "the router's marker reply is hidden from its DM; words around a marker stay",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, _} = ask(fd, front_door, "is the launch deck done", "ct-hide-1")
    hop!(user, router)
    reply_as(user, router, "[[route:#{bea.id}]]")
    hop!(user, bea)
    reply_as(user, bea, "It is done.")
    done!(pid)

    {pid, _} = ask(fd, front_door, "and the slides", "ct-hide-2")
    wait_until(fn -> length(hops(user, router)) == 2 end)
    reply_as(user, router, "I think so. [[route:#{bea.id}]]")
    wait_until(fn -> length(hops(user, bea)) == 2 end)
    reply_as(user, bea, "Yes.")
    done!(pid)

    visible = user |> dm_messages(router) |> Enum.filter(&is_nil(&1.deleted_at))
    refute Enum.any?(visible, &(&1.content =~ "[["))
    assert Enum.any?(visible, &(&1.content == "I think so."))

    # The marker-only reply is kept, soft-deleted, not destroyed.
    assert Enum.any?(dm_messages(user, router), &(&1.deleted_at && &1.content =~ "[[route:"))
  end

  test "an unknown or malformed marker is stripped and taken as the router's own answer",
       %{fd: fd, user: user, router: router, front_door: front_door} do
    {pid, _} = ask(fd, front_door, "what is new", "ct-5")
    hop!(user, router)
    reply_as(user, router, "[[route:#{Ecto.UUID.generate()}]] Nothing much.")
    done!(pid)
    assert [%{content: "Nothing much."} = answer] = fd_replies(fd)
    assert answer.metadata["front_door"]["answered_by"] == router.id

    {pid, _} = ask(fd, front_door, "and now", "ct-6")
    Process.sleep(5)
    wait_until(fn -> length(hops(user, router)) == 2 end)
    reply_as(user, router, "Still quiet [[route:]].")
    done!(pid)
    assert List.last(fd_replies(fd)).content == "Still quiet ."
  end

  test "a second marker in the forward is NOT followed",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, _} = ask(fd, front_door, "the deck", "ct-7")
    hop!(user, router)
    reply_as(user, router, "[[route:#{bea.id}]]")
    hop!(user, bea)
    reply_as(user, bea, "[[route:#{router.id}]] It is done.")
    done!(pid)

    assert [%{content: "Asking Bea. From Bea: It is done."}] = fd_replies(fd)
    assert length(hops(user, router)) == 1
  end

  test "a forward that fails falls back to the router's own answer, else names the agent",
       %{fd: fd, user: user, router: router, bea: bea, front_door: front_door} do
    {pid, _} = ask(fd, front_door, "the deck", "ct-8")
    hop!(user, router)
    reply_as(user, router, "I think it is done. [[route:#{bea.id}]]")
    hop = hop!(user, bea)
    {:ok, _} = ReplyFailure.notify(%{agent: bea, message: hop}, :boom)
    done!(pid)
    assert [%{content: "I think it is done."} = a] = fd_replies(fd)
    assert a.metadata["front_door"]["answered_by"] == router.id

    {pid, _} = ask(fd, front_door, "the deck again", "ct-9")
    wait_until(fn -> length(hops(user, router)) == 2 end)
    reply_as(user, router, "[[route:#{bea.id}]]")
    wait_until(fn -> length(hops(user, bea)) == 2 end)
    hop = List.last(hops(user, bea))
    # A second notice for Bea inside the window: a hop is a Voice turn, so
    # it is claimed per message (stage 6).
    {:ok, _} = ReplyFailure.notify(%{agent: bea, message: hop}, :boom)
    done!(pid)

    assert List.last(fd_replies(fd)).content ==
             "Asking Bea. Bea couldn't answer, try picking an agent."
  end

  # Stage 6 (review finding 2): two people's forwards to the same agent fail
  # a second apart; the second is not swallowed by the per-agent window.
  test "two people's hops to the same agent fail a second apart: both get the line at once",
       %{fd: fd, user: user, bea: bea, front_door: front_door} do
    Application.put_env(:platform, :voice_front_door_timeout_ms, 45_000)
    other = user!()
    {:ok, other_fd} = OnDeviceVoice.open(other, front_door)

    for {u, c, n} <- [{user, fd, 1}, {other, other_fd, 2}] do
      if n == 2, do: Process.sleep(1_000)
      {pid, _} = ask(c, front_door, "ask Bea if the deck is done", "ct-two-#{n}")
      hop = hop!(u, bea)
      started = System.monotonic_time(:millisecond)
      assert {:ok, _} = ReplyFailure.notify(%{agent: bea, message: hop}, :boom)
      done!(pid)
      assert System.monotonic_time(:millisecond) - started < 2_000

      assert List.last(fd_replies(c)).content ==
               "Asking Bea. Bea couldn't answer, try picking an agent."
    end
  end

  test "a ReplyFailure on the router's hop posts one line at once, no 45 s wait",
       %{fd: fd, user: user, router: router, front_door: front_door} do
    Application.put_env(:platform, :voice_front_door_timeout_ms, 45_000)
    {pid, _} = ask(fd, front_door, "anything", "ct-10")
    hop = hop!(user, router)
    started = System.monotonic_time(:millisecond)
    {:ok, _} = ReplyFailure.notify(%{agent: router, message: hop}, :boom)
    done!(pid)
    assert System.monotonic_time(:millisecond) - started < 1_000

    assert [%{content: "Router couldn't answer, try picking an agent."}] = fd_replies(fd)
  end

  test "a silent router times out into one line", %{fd: fd, user: user, router: router} = ctx do
    Application.put_env(:platform, :voice_front_door_timeout_ms, 100)
    {pid, _} = ask(fd, ctx.front_door, "anything", "ct-11")
    hop!(user, router)
    done!(pid)
    assert [%{content: "Router couldn't answer, try picking an agent."}] = fd_replies(fd)
  end

  test "with no answerable agent, No agent here arrives within 1 s",
       %{fd: fd, router: router, bea: bea, front_door: front_door} do
    for agent <- [router, bea] do
      agent |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
    end

    # A built-in agent with no provider credentials is no router either.
    plain_agent!("Plain")
    started = System.monotonic_time(:millisecond)
    {pid, origin} = ask(fd, front_door, "hello", "ct-12")
    done!(pid)
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert fd_replies(fd) == []

    # Posted as the turn's failure notice (stage 3), so the tab declines and
    # the native poll fails at once.
    fd = OnDeviceVoice.mark_turn(fd, origin)
    notice = OnDeviceVoice.posted_reply(fd)
    assert OnDeviceVoice.reply_failure?(fd, notice)
    assert notice.content == "No agent here can answer yet."
    assert notice.metadata["cause"] == "no_agent"
    assert OnDeviceVoice.failure_line(notice) == "No agent here can answer yet."

    # A second dispatch of the same turn (the router and a direct respond/1,
    # or a redelivery) posts no second line.
    {:ok, again} =
      VoiceFrontDoor.answer(%{
        agent: front_door,
        agent_participant: %{id: fd.agent_participant_id},
        message: origin
      })

    done!(again)

    notices =
      from(m in Message, where: m.space_id == ^fd.space_id)
      |> Repo.all()
      |> Enum.filter(&Platform.Chat.ReplyFailure.notice?/1)
      |> Enum.filter(&(&1.metadata["message_id"] == origin.id))

    assert [_one] = notices
  end

  test "the most recent answerable DM agent is the router, not the first by name",
       %{user: user, router: router, bea: bea} do
    candidates = VoiceFrontDoor.candidates(user)
    assert VoiceFrontDoor.router(user, candidates).id == router.id
    {:ok, _} = said_before(user, bea)
    assert VoiceFrontDoor.router(user, candidates).id == bea.id
  end

  test "an agent the user cannot DM is never a target", %{user: user, bea: bea} do
    hidden = online_agent!("Hidden")
    hidden |> Ecto.Changeset.change(status: "paused") |> Repo.update!()
    candidates = VoiceFrontDoor.candidates(user)
    refute Enum.any?(candidates, &(&1.id == hidden.id))
    assert VoiceFrontDoor.named_agent("ask Hidden about it", candidates) == nil
    assert VoiceFrontDoor.named_agent("ask @[Bea] about it", candidates).id == bea.id
    assert VoiceFrontDoor.named_agent("ask Beatrice", candidates) == nil

    root = Platform.Tenancy.get_org_by_slug!(Platform.Tenancy.root_org_slug())
    external = Platform.ExternalUserFixtures.external_user!(root)
    assert VoiceFrontDoor.candidates(external) == []
    assert VoiceFrontDoor.router(external, []) == nil
  end

  test "a hop is never answered by the front door itself", %{front_door: front_door, fd: fd} do
    {:ok, _fd, hop} =
      OnDeviceVoice.send_turn(fd, "loop", "ct-loop", %{"front_door" => %{"hop" => "route"}})

    assert VoiceFrontDoor.answer(%{
             agent: front_door,
             agent_participant: %{id: fd.agent_participant_id},
             message: hop
           }) == :ok
  end

  test "no log line carries the words or a name", %{fd: fd, user: user, router: router} = ctx do
    Logger.put_module_level(VoiceFrontDoor, :info)
    on_exit(fn -> Logger.delete_module_level(VoiceFrontDoor) end)

    log =
      capture_log([level: :info], fn ->
        {pid, _} = ask(fd, ctx.front_door, "secret words about Bea", "ct-13")
        hop!(user, ctx.bea)
        reply_as(user, ctx.bea, "Private answer.")
        done!(pid)
      end)

    assert log =~ "[VoiceFrontDoor]"

    for word <- [
          "secret words",
          "Private answer",
          "Bea",
          "Router",
          ctx.front_door.name,
          user.name
        ],
        do: refute(log =~ word, "log carried #{inspect(word)}")

    _ = router
  end

  # ── the row (stage 3) ─────────────────────────────────────────────────

  # ── names route only among agents that can answer (task 01a23353 stage 2) ──

  test "a turn containing meetings goes to the answerable agent, never the sender agent",
       %{fd: fd, user: user, router: router, front_door: front_door, tmp_dir: tmp_dir} do
    # Credentials present, so the built-in clause alone would call the
    # sender agent answerable; it must still never be a name target.
    Platform.AgentCapabilityFixtures.put_credentials!(tmp_dir, :present)
    sender = Platform.AgentCapabilityFixtures.sender_agent!()
    assert sender.name == "Meetings"

    {pid, _origin} = ask(fd, front_door, "how do meetings work here", "ct-sender")

    hop = hop!(user, router)
    assert hop.metadata["front_door"]["hop"] == "route"
    refute sender.id in hop.metadata["front_door"]["roster"]

    reply_as(user, router, "Like this.")
    done!(pid)

    refute hop_in?(user, sender)
    [answer] = fd_replies(fd)
    assert answer.content == "Like this."
    refute Enum.any?(fd_replies(fd), &(&1.content =~ "Asking Meetings."))
  end

  test "naming a real answerable agent still relays with the Asking <Name>. prefix",
       %{fd: fd, user: user, bea: bea, front_door: front_door, tmp_dir: tmp_dir} do
    Platform.AgentCapabilityFixtures.put_credentials!(tmp_dir, :present)
    Platform.AgentCapabilityFixtures.sender_agent!()

    {pid, _origin} = ask(fd, front_door, "ask Bea about meetings", "ct-named")

    hop = hop!(user, bea)
    assert hop.metadata["front_door"]["hop"] == "forward"

    reply_as(user, bea, "Tuesdays.")
    done!(pid)

    [answer] = fd_replies(fd)
    assert answer.content == "Asking Bea. From Bea: Tuesdays."
  end

  test "naming an agent whose runtime is offline goes to the router instead",
       %{fd: fd, user: user, router: router, front_door: front_door} do
    otto = Platform.AgentCapabilityFixtures.external_agent!(name: "Otto", online: false)

    {pid, _origin} = ask(fd, front_door, "ask Otto about the deck", "ct-offline")

    hop = hop!(user, router)
    assert hop.metadata["front_door"]["hop"] == "route"

    reply_as(user, router, "Otto is away.")
    done!(pid)

    refute hop_in?(user, otto)
    [answer] = fd_replies(fd)
    assert answer.content == "Otto is away."
  end

  describe "ensure_agent/0" do
    setup do
      Repo.update_all(from(a in Agent, where: a.slug == "meeting-assistant"),
        set: [slug: "meeting-assistant-gone-#{System.unique_integer([:positive])}"]
      )

      :ok
    end

    test "creates the row and its files once; a rerun is a no-op" do
      assert {:ok, agent} = VoiceFrontDoor.ensure_agent()
      assert agent.slug == "meeting-assistant"
      assert agent.name == "Burrow"
      assert {agent.kind, agent.status, agent.accepts_chat} == {"native", "active", true}
      assert agent.runtime_type == "built_in"
      assert Platform.Federation.voice_runtimes_for_agent(agent) == []

      soul = Platform.Agents.MemoryContext.get_workspace_file(agent.id, "SOUL.md")
      identity = Platform.Agents.MemoryContext.get_workspace_file(agent.id, "IDENTITY.md")
      assert soul.content =~ "Burrow"
      assert identity.content =~ "Burrow"

      assert {:ok, again} = VoiceFrontDoor.ensure_agent()
      assert again.id == agent.id
      assert again.updated_at == agent.updated_at
      assert count_slug() == 1

      assert Platform.Agents.MemoryContext.get_workspace_file(agent.id, "SOUL.md").updated_at ==
               soul.updated_at
    end

    test "an existing row is never modified; a missing file is backfilled" do
      # The shape of an install's hand-seeded row: its own id, name and voice_config.
      seeded_id = "01a0db75-037c-7001-96ff-d2a14fdb707f"

      existing =
        Repo.insert!(%Agent{
          id: seeded_id,
          slug: "meeting-assistant",
          name: "Seeded voice",
          status: "active",
          voice_config: %{"provider" => "openai", "voice_id" => "af_heart"}
        })

      {:ok, _} =
        Platform.Agents.MemoryContext.upsert_workspace_file(seeded_id, "SOUL.md", "Edited soul.")

      assert {:ok, agent} = VoiceFrontDoor.ensure_agent()
      assert agent.id == seeded_id

      after_row = Repo.get!(Agent, seeded_id)
      assert after_row.name == "Seeded voice"
      assert after_row.voice_config == existing.voice_config
      assert after_row.updated_at == existing.updated_at

      assert Platform.Agents.MemoryContext.get_workspace_file(seeded_id, "SOUL.md").content ==
               "Edited soul."

      assert Platform.Agents.MemoryContext.get_workspace_file(seeded_id, "IDENTITY.md").content =~
               "Burrow"
    end
  end

  defp count_slug,
    do: Repo.aggregate(from(a in Agent, where: a.slug == "meeting-assistant"), :count)

  # ── rig ───────────────────────────────────────────────────────────────

  defp ask(fd, front_door, words, turn_id) do
    {:ok, _fd, origin} = OnDeviceVoice.send_turn(fd, words, turn_id)

    {:ok, pid} =
      VoiceFrontDoor.answer(%{
        agent: front_door,
        agent_participant: %{id: fd.agent_participant_id},
        message: origin
      })

    {pid, origin}
  end

  defp done!(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 8_000
  end

  defp fd_replies(fd) do
    from(m in Message,
      where: m.space_id == ^fd.space_id and m.participant_id == ^fd.agent_participant_id,
      order_by: [asc: m.inserted_at, asc: m.id]
    )
    |> Repo.all()
  end

  defp dm_messages(user, agent) do
    {:ok, conn} = OnDeviceVoice.open(user, agent)

    from(m in Message, where: m.space_id == ^conn.space_id, order_by: [asc: m.inserted_at])
    |> Repo.all()
  end

  defp hops(user, agent), do: user |> dm_messages(agent) |> Enum.filter(&VoiceFrontDoor.hop?/1)
  defp hop_in?(user, agent), do: hops(user, agent) != []

  # Waits for the hop the front door posts in the user's DM with `agent`.
  # Listen first, then read: a hop committed before the read is found by it,
  # one committed after arrives as its post-commit `message_posted` event
  # (emitted with the `{:new_message, _}` broadcast), so no hop is missed.
  # Never opens the DM: an open here races the front door's own
  # find-or-create and can make a second DM the hop never reaches. Bounded
  # by the front door's own timeout: past it no hop can arrive.
  @hop_margin_ms 2_000

  defp hop!(user, agent) do
    handler = {__MODULE__, :hop, make_ref()}
    event = [:platform, :chat, :message_posted]
    :ok = :telemetry.attach(handler, event, &__MODULE__.message_posted/4, self())

    try do
      case dm_hops(user, agent) do
        [] ->
          deadline = System.monotonic_time(:millisecond) + VoiceFrontDoor.timeout_ms()
          await_hop(user, agent, deadline + @hop_margin_ms)

        posted ->
          List.last(posted)
      end
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def message_posted(_event, _measurements, %{message_id: id}, test),
    do: send(test, {:message_posted, id})

  def message_posted(_event, _measurements, _metadata, _test), do: :ok

  defp await_hop(user, agent, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:message_posted, id} ->
        case Repo.get(Message, id) do
          %Message{} = message ->
            if VoiceFrontDoor.hop?(message) and message.space_id in dm_space_ids(user, agent),
              do: message,
              else: await_hop(user, agent, deadline)

          nil ->
            await_hop(user, agent, deadline)
        end
    after
      left ->
        flunk(
          "no front-door hop reached the DM with #{agent.name} within the front door's timeout"
        )
    end
  end

  # The user's DMs with `agent`, read without creating one.
  defp dm_space_ids(user, agent) do
    from(s in Platform.Chat.Space,
      join: u in Platform.Chat.Participant,
      on: u.space_id == s.id,
      join: a in Platform.Chat.Participant,
      on: a.space_id == s.id,
      where:
        s.kind == "dm" and s.is_direct == true and is_nil(s.archived_at) and
          u.participant_type == "user" and u.participant_id == ^user.id and
          a.participant_type == "agent" and a.participant_id == ^agent.id,
      select: s.id
    )
    |> Repo.all()
  end

  defp dm_hops(user, agent) do
    from(m in Message,
      where: m.space_id in ^dm_space_ids(user, agent),
      order_by: [asc: m.inserted_at, asc: m.id]
    )
    |> Repo.all()
    |> Enum.filter(&VoiceFrontDoor.hop?/1)
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  defp reply_as(user, agent, text) do
    {:ok, conn} = OnDeviceVoice.open(user, agent)

    {:ok, _} =
      Chat.post_message(%{
        space_id: conn.space_id,
        participant_id: conn.agent_participant_id,
        content_type: "text",
        content: text
      })
  end

  defp chunk_as(user, agent, text) do
    {:ok, conn} = OnDeviceVoice.open(user, agent)

    Chat.PubSub.broadcast(
      conn.space_id,
      {:agent_reply_chunk,
       %{
         space_id: conn.space_id,
         chunk_id: "c-#{System.unique_integer([:positive])}",
         text: text,
         done: false,
         participant_id: conn.agent_participant_id
       }}
    )
  end

  defp said_before(user, agent) do
    {:ok, conn} = OnDeviceVoice.open(user, agent)

    Chat.post_message(%{
      space_id: conn.space_id,
      participant_id: conn.user_participant_id,
      content_type: "text",
      content: "earlier"
    })
  end

  defp user! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        name: "Front door user #{n}",
        email: "front-door-#{n}@example.com",
        oidc_sub: "oidc-front-door-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })

    root = Platform.Tenancy.get_org_by_slug!(Platform.Tenancy.root_org_slug())

    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{
      user_id: user.id,
      org_id: root.id,
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp front_door! do
    from(a in Agent, where: a.slug == "meeting-assistant")
    |> Repo.update_all(
      set: [slug: "meeting-assistant-old-#{System.unique_integer([:positive])}", status: "paused"]
    )

    %Agent{}
    |> Agent.changeset(%{slug: "meeting-assistant", name: "Front Desk", status: "active"})
    |> Repo.insert!()
  end

  defp plain_agent!(name) do
    %Agent{}
    |> Agent.changeset(%{
      slug: "plain-#{System.unique_integer([:positive])}",
      name: name,
      status: "active"
    })
    |> Repo.insert!()
  end

  # An external agent whose runtime is online, so it can answer text.
  # Makes `agent` the install's Burrow: what `Platform.Agents.Burrow.get/0`
  # resolves (slug burrow, an install-managed runtime). Presence is kept.
  defp install_burrow!(agent) do
    AgentRuntime
    |> Repo.get!(agent.runtime_id)
    |> Ecto.Changeset.change(managed_by: "install", harness: "codex")
    |> Repo.update!()

    agent |> Ecto.Changeset.change(slug: "burrow") |> Repo.update!()
  end

  defp online_agent!(name, metadata \\ %{}) do
    n = System.unique_integer([:positive])
    owner = user!()

    runtime =
      Repo.insert!(%AgentRuntime{
        owner_user_id: owner.id,
        status: "active",
        runtime_id: "rt-front-door-#{n}",
        display_name: "front-door-rt"
      })

    RuntimePresence.track(runtime.runtime_id)
    on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "fd-agent-#{n}",
        name: name,
        status: "active",
        runtime_type: "external",
        runtime_id: runtime.id,
        metadata: metadata
      })
      |> Repo.insert!()

    Repo.update!(Ecto.Changeset.change(runtime, agent_id: agent.id))
    Repo.reload(agent)
  end
end
