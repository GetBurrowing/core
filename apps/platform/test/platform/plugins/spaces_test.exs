defmodule Platform.Plugins.SpacesTest do
  @moduledoc """
  `Platform.Plugins.Spaces` (task 01a246e2 stage 1): background spaces keyed
  by `(owner, owner_key)` for a generic Summaries plugin.

  Mutation probes this file is built to kill:

    * M1 - replacing the `INSERT ... ON CONFLICT DO NOTHING` in
      `get_or_create/3` with select-then-insert (and dropping the unique
      index): "20 concurrent callers get one row" goes red.
    * dropping the `"background"` clause of the un-mentioned route in
      `AttentionRouter` (or the kind default beside it): the attention
      assertions in the round trip go red.

  `async: false`: the concurrency test needs the sandbox in shared mode so
  its 20 tasks share the test's connection and genuinely interleave.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Chat
  alias Platform.Chat.{AttentionRouter, Participant, Space}
  alias Platform.CodeModeFixtures
  alias Platform.Plugins.Spaces
  alias Platform.Repo

  defp rows(owner, key) do
    Repo.one(
      from(s in Space, where: s.owner == ^owner and s.owner_key == ^key, select: count(s.id))
    )
  end

  describe "chat_spaces has no row-level security" do
    # A FORCE RLS policy would turn the archive/revive UPDATEs into silent
    # no-ops that still report a clean zero; read the catalogue before
    # trusting any count below.
    test "no policy and RLS off on chat_spaces" do
      assert %{rows: [[0]]} =
               Repo.query!("SELECT count(*) FROM pg_policies WHERE tablename = 'chat_spaces'")

      assert %{rows: [[false, false]]} =
               Repo.query!(
                 "SELECT relrowsecurity, relforcerowsecurity FROM pg_class WHERE relname = 'chat_spaces'"
               )
    end
  end

  describe "get_or_create/3" do
    test "20 concurrent callers for one key get exactly one row and the same id" do
      parent = self()

      tasks =
        for _ <- 1..20 do
          Task.async(fn ->
            send(parent, {:ready, self()})

            receive do
              :go -> Spaces.get_or_create("summaries", "doc-1")
            end
          end)
        end

      pids = for _ <- 1..20, do: receive(do: ({:ready, pid} -> pid))
      Enum.each(pids, &send(&1, :go))

      results = Task.await_many(tasks, 30_000)

      assert Enum.all?(results, &match?({:ok, %Space{}}, &1)), inspect(results)
      ids = results |> Enum.map(fn {:ok, s} -> s.id end) |> Enum.uniq()
      assert length(ids) == 1
      assert rows("plugin:summaries", "doc-1") == 1
    end

    test "creates a background space with the owner columns and no people side effects" do
      :ok = Phoenix.PubSub.subscribe(Platform.PubSub, Chat.PubSub.spaces_topic())

      assert {:ok, space} =
               Spaces.get_or_create("summaries", "doc-2",
                 name: "Doc two",
                 metadata: %{"doc" => "two"}
               )

      assert space.kind == "background"
      assert space.owner == "plugin:summaries"
      assert space.owner_key == "doc-2"
      assert space.name == "Doc two"
      assert space.metadata == %{"doc" => "two"}
      assert space.archived_at == nil

      # No historian, no creator admin seat, no space-created broadcast.
      assert Repo.all(from(p in Participant, where: p.space_id == ^space.id)) == []
      refute_received {:space_created, _}
    end

    test "returns the existing row as it is on a second call" do
      {:ok, first} = Spaces.get_or_create("summaries", "doc-3", name: "First")
      {:ok, again} = Spaces.get_or_create("summaries", "doc-3", name: "Second")
      assert again.id == first.id
      assert again.name == "First"
    end

    test "the same key under two plugins is two spaces" do
      {:ok, a} = Spaces.get_or_create("summaries", "shared")
      {:ok, b} = Spaces.get_or_create("digests", "shared")
      refute a.id == b.id
    end

    test "un-archives an archived row for the key and keeps its id and messages" do
      {:ok, space} = Spaces.get_or_create("summaries", "doc-4")
      {:ok, msg} = Spaces.post(space, "Summarise this doc")

      assert {:ok, %Space{archived_at: %DateTime{}}} = Spaces.archive("summaries", "doc-4")
      assert {:error, :space_archived} = Spaces.post(space, "while archived")

      assert {:ok, revived} = Spaces.get_or_create("summaries", "doc-4")
      assert revived.id == space.id
      assert revived.archived_at == nil
      assert [%{id: id}] = Spaces.messages(revived)
      assert id == msg.id
    end

    test "a module under the plugin's namespace names the plugin" do
      {:ok, a} = Spaces.get_or_create(Plugins.Summaries.Page, "doc-5")
      {:ok, b} = Spaces.get_or_create("summaries", "doc-5")
      assert a.id == b.id
      assert Spaces.plugin_name(Plugins.Summaries) == "summaries"
      assert_raise ArgumentError, fn -> Spaces.plugin_name(Platform.Chat) end
      assert_raise ArgumentError, fn -> Spaces.plugin_name("Not A Name") end
    end

    test "a key over 200 bytes or empty is refused" do
      assert {:error, %Ecto.Changeset{errors: errors}} =
               Spaces.get_or_create("summaries", String.duplicate("é", 101))

      assert Keyword.has_key?(errors, :owner_key)
      assert {:error, %Ecto.Changeset{}} = Spaces.get_or_create("summaries", "")
      assert {:ok, _} = Spaces.get_or_create("summaries", String.duplicate("a", 200))
    end
  end

  describe "Space changeset" do
    test "a background space needs owner and owner_key, which changeset/2 never casts" do
      changeset =
        Space.changeset(%Space{}, %{
          kind: "background",
          name: "x",
          owner: "plugin:summaries",
          owner_key: "k"
        })

      refute changeset.valid?
      assert Keyword.has_key?(changeset.errors, :owner)
      assert Keyword.has_key?(changeset.errors, :owner_key)
    end

    test "any other kind must leave owner and owner_key nil" do
      for kind <- ~w(channel dm group execution) do
        changeset =
          Space.changeset(%Space{owner: "plugin:summaries", owner_key: "k"}, %{
            kind: kind,
            name: "x",
            slug: "x-#{System.unique_integer([:positive])}"
          })

        refute changeset.valid?, kind
        assert Keyword.has_key?(changeset.errors, :owner), kind
      end
    end
  end

  describe "list/2" do
    test "keyset pages of 50 over 2,000 keys, stable cursor, using the owner key index" do
      keys = for i <- 1..2000, do: "k-" <> String.pad_leading(Integer.to_string(i), 4, "0")
      for key <- keys, do: {:ok, _} = Spaces.get_or_create("summaries", key)
      # Another plugin's rows must never leak into the walk.
      {:ok, _} = Spaces.get_or_create("digests", "k-0001")

      walked =
        Stream.unfold(:start, fn
          nil ->
            nil

          cursor ->
            opts = if cursor == :start, do: [], else: [after: cursor]
            %{spaces: page, next: next} = Spaces.list("summaries", opts)
            assert length(page) == 50 or next == nil
            {page, next}
        end)
        |> Enum.to_list()

      assert length(walked) == 40
      assert Enum.all?(walked, &(length(&1) == 50))
      assert walked |> List.flatten() |> Enum.map(& &1.owner_key) == keys

      # The same cursor gives the same page.
      %{next: cursor} = Spaces.list("summaries")
      assert Spaces.list("summaries", after: cursor) == Spaces.list("summaries", after: cursor)

      Repo.query!("ANALYZE chat_spaces")

      plan =
        Ecto.Adapters.SQL.explain(
          Repo,
          :all,
          from(q in Spaces.list_query("summaries", after: cursor), limit: 51)
        )

      assert plan =~ "chat_spaces_owner_key_index", plan
    end

    test "limit is capped at 200 and archived spaces are listed only on request" do
      for i <- 1..3, do: {:ok, _} = Spaces.get_or_create("summaries", "a-#{i}")
      {:ok, _} = Spaces.archive("summaries", "a-2")

      assert %{spaces: live, next: nil} = Spaces.list("summaries", limit: 1000)
      assert Enum.map(live, & &1.owner_key) == ["a-1", "a-3"]

      assert %{spaces: [%{owner_key: "a-2"}], next: nil} =
               Spaces.list("summaries", archived: true)

      assert %{spaces: [_], next: "a-1"} = Spaces.list("summaries", limit: 1)
    end
  end

  describe "get/2, archive/2, count/1, count_by_plugin/0" do
    test "count only live spaces, grouped per plugin in one query" do
      for k <- ~w(a b c), do: {:ok, _} = Spaces.get_or_create("summaries", k)
      {:ok, _} = Spaces.get_or_create("digests", "a")
      {:ok, _} = Spaces.archive("summaries", "c")

      assert Spaces.count("summaries") == 2
      assert Spaces.count("unused") == 0
      counts = Spaces.count_by_plugin()
      assert counts["summaries"] == 2
      assert counts["digests"] == 1
      refute Map.has_key?(counts, "unused")

      assert %Space{owner_key: "c", archived_at: %DateTime{}} = Spaces.get("summaries", "c")
      assert Spaces.get("summaries", "missing") == nil
      assert {:error, :not_found} = Spaces.archive("summaries", "missing")
    end
  end

  defmodule StubAgentChat do
    def chat(_message, _opts), do: {:ok, %{content: "stub", model: "stub", usage: %{}}}
  end

  describe "add_agent/2, post/3, messages/2, subscribe/1" do
    # The router setup of attention_router_test.exs: a stub agent module so a
    # routed message never reaches a real runtime.
    setup do
      previous_module = Application.get_env(:platform, :chat_agent_module)
      previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
      Application.put_env(:platform, :chat_agent_module, StubAgentChat)
      Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)

      on_exit(fn ->
        Application.put_env(:platform, :chat_agent_module, previous_module)
        Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode)
      end)

      router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), router)

      store =
        Process.whereis(Platform.Chat.ActiveAgentStore) ||
          start_supervised!({Platform.Chat.ActiveAgentStore, []})

      Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), store)
      :ok
    end

    test "round trip: the agent hears an un-mentioned request and its reply comes back in order" do
      agent = CodeModeFixtures.insert_agent!()
      {:ok, space} = Spaces.get_or_create("summaries", "doc-rt")

      assert {:ok, %Participant{participant_type: "agent", attention_mode: "all"} = seat} =
               Spaces.add_agent(space, agent.id)

      assert {:ok, %Participant{id: same}} = Spaces.add_agent(space, agent.id)
      assert same == seat.id

      assert AttentionRouter.resolve_attention_mode(space, nil) == "directed"

      :ok = Spaces.subscribe(space)

      {:ok, request} = Spaces.post(space, "Summarise this doc")
      request_id = request.id
      assert_receive {:new_message, %{id: ^request_id, content: "Summarise this doc"}}

      # The posted request named nobody, and the router dispatched it to the
      # seated agent anyway: the stub agent's answer comes back into the space.
      assert_receive {:new_message, %{author_participant_type: "agent", content: "stub"}}, 5_000

      # Every seated agent hears an un-mentioned request.
      other = CodeModeFixtures.insert_agent!()
      {:ok, other_seat} = Spaces.add_agent(space, other.id)
      assert {:ok, decisions} = AttentionRouter.route(request)

      assert decisions |> Enum.map(& &1.participant_id) |> Enum.sort() ==
               Enum.sort([seat.id, other_seat.id]),
             inspect(decisions)

      {:ok, reply} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: seat.id,
          content_type: "text",
          content: "A three-line summary."
        })

      reply_id = reply.id
      assert_receive {:new_message, %{id: ^reply_id}}

      # An agent's un-mentioned reply does not wake the other seated agent.
      assert {:ok, []} = AttentionRouter.route(reply)

      # Newest last, request before reply. Ids, not positions: the stub's
      # answers land in the same space.
      all = Spaces.messages(space)
      ids = Enum.map(all, & &1.id)
      assert Enum.find_index(ids, &(&1 == request_id)) < Enum.find_index(ids, &(&1 == reply_id))

      assert Enum.map(all, & &1.inserted_at) ==
               Enum.sort(Enum.map(all, & &1.inserted_at), DateTime)

      assert [_] = Spaces.messages(space, limit: 1)

      # The plugin posts as one system participant per space, named after it.
      {:ok, _} = Spaces.post(space, "Thanks")

      assert [%Participant{display_name: "Summaries"}] =
               Repo.all(
                 from(p in Participant,
                   where: p.space_id == ^space.id and p.participant_type == "system"
                 )
               )
    end
  end
end
