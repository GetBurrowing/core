defmodule Platform.Plugins.InboxTest do
  @moduledoc """
  The plugin inbox publish API (`Platform.Plugins.Inbox`; task 01a25b38
  stage 3), over the generic `digest` fixture, which declares `digest_ready`
  (no push) and `digest_alert` (push unless `:digest_fixture_alert_push` is
  false), and a page whose title (the display name) a test can set with
  `:digest_fixture_title`. Push is observed through a Recorder double
  injected via `:notifications_module`.

  Mutations this file is built to kill:

    1. plugin kinds captured in the compile-time `@push_kinds` attribute
       (rather than read per call): "a plugin that stops pushing, or is
       switched off, pushes nothing more" fails;
    2. dropping the external filter on recipients: the role fan-out case
       writes 3 rows;
    3. a kind check that accepts any registered kind: "another plugin's kind
       or a core kind is refused" fails;
    4. checking the reserved names case-sensitively or without folding
       spaces: the spaced, lower-cased install name case publishes.

  NOT async: the plugin registry and the notifications module are
  node-wide.
  """
  use Platform.DataCase, async: false

  import Platform.TenancyFixtures

  alias Platform.Accounts.User
  alias Platform.Access.Roles
  alias Platform.Inbox.Item
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Inbox, Loader, Registry}
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  defmodule Recorder do
    @moduledoc "Records `fan_out_to_user/3` as `{:notif, user_id, payload}`."
    def install(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)

    def fan_out_to_user(user_id, payload, _opts \\ []) do
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        owner -> send(owner, {:notif, user_id, payload})
      end

      :ok
    end
  end

  defmodule Raiser do
    @moduledoc "A notifications module whose fan-out raises."
    def fan_out_to_user(_user_id, _payload, _opts \\ []), do: raise("push transport down")
  end

  @digest Plugins.Digest.Extension

  setup do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "digest")
    {:ok, @digest} = Loader.load(root, "digest")

    Application.put_env(:platform, :notifications_module, Recorder)
    Recorder.install(self())

    on_exit(fn ->
      Application.delete_env(:platform, :notifications_module)
      Application.delete_env(:platform, :digest_fixture_alert_push)
      Application.delete_env(:platform, :digest_fixture_title)
      :persistent_term.erase({Recorder, :owner})
    end)

    %{root: root, alice: user!("alice"), bob: user!("bob")}
  end

  defp user!(tag) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "plugin-inbox-#{tag}-#{n}@example.com",
      name: "Plugin Inbox #{tag} #{n}",
      oidc_sub: "plugin-inbox-#{tag}-#{n}"
    })
  end

  defp member!(org_id) do
    user = user!("member")

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: "member"})
    |> Repo.insert!()

    user
  end

  defp rows(kind \\ nil) do
    query = from(i in Item, where: i.source_type == "plugin:digest", order_by: i.inserted_at)
    query = if kind, do: where(query, [i], i.kind == ^kind), else: query
    Repo.all(query)
  end

  defp publish(attrs), do: Inbox.publish(@digest, attrs)

  defp ready(to, key \\ "issue-1", title \\ "Three tasks closed overnight"),
    do: publish(%{kind: "digest_ready", key: key, to: to, title: title})

  describe "publishing" do
    test "to one user writes one row named for the plugin, keyed by a UUIDv5 of the key",
         %{alice: alice} do
      assert {:ok, %{delivered: 1}} = ready({:user, alice.id})

      assert [row] = rows()
      assert row.user_id == alice.id
      assert row.kind == "digest_ready"
      assert row.source_type == "plugin:digest"
      assert row.source_id == Inbox.source_id("digest", "digest_ready", "issue-1")

      # A version-5, RFC 4122 UUID, stable for the same inputs and distinct per input.
      assert <<_::binary-size(14), "5", _::binary-size(4), variant, _::binary>> = row.source_id
      assert variant in ~c"89ab"
      assert Inbox.source_id("digest", "digest_ready", "issue-1") == row.source_id
      refute Inbox.source_id("digest", "digest_ready", "issue-2") == row.source_id
      refute Inbox.source_id("digest", "digest_alert", "issue-1") == row.source_id
      refute Inbox.source_id("other", "digest_ready", "issue-1") == row.source_id

      # Publishing the same key again inserts a fresh row (Platform.Inbox: no dedup).
      assert {:ok, %{delivered: 1}} = ready({:user, alice.id})
      assert [first, second] = rows()
      assert first.source_id == second.source_id
      refute first.id == second.id
    end

    test "a 300-character title is stored at 255 with the ellipsis", %{alice: alice} do
      assert {:ok, %{delivered: 1}} = ready({:user, alice.id}, "long", String.duplicate("a", 300))
      assert [%{title: title}] = rows()
      assert String.length(title) == 255
      assert String.ends_with?(title, "…")
    end

    test "update, dismiss and delete find the item by its key, for one user and for all",
         %{alice: alice, bob: bob} do
      assert {:ok, %{delivered: 2}} = ready([alice.id, bob.id])

      assert {:ok, 2} = Inbox.update(@digest, "digest_ready", "issue-1", %{title: "Four closed"})
      assert Enum.map(rows(), & &1.title) == ["Four closed", "Four closed"]

      assert {:ok, 1} = Inbox.dismiss(@digest, "digest_ready", "issue-1", alice.id)
      assert %{dismissed_at: %DateTime{}} = Enum.find(rows(), &(&1.user_id == alice.id))
      assert %{dismissed_at: nil} = Enum.find(rows(), &(&1.user_id == bob.id))

      assert {:ok, 1} = Inbox.dismiss(@digest, "digest_ready", "issue-1", :all)
      assert Enum.all?(rows(), &match?(%DateTime{}, &1.dismissed_at))

      assert {:ok, 1} = Inbox.delete(@digest, "digest_ready", "issue-1", bob.id)
      assert [%{user_id: user_id}] = rows()
      assert user_id == alice.id

      assert {:ok, 1} = Inbox.delete(@digest, "digest_ready", "issue-1", :all)
      assert rows() == []
    end
  end

  describe "recipients" do
    test "a role reaches its current holders, never an external user" do
      n = System.unique_integer([:positive])
      org = acme_org_id()
      other_org = tenant_org_id("plugin_inbox_b_#{n}")

      {:ok, role} =
        Roles.create_custom_role(org, %{
          name: "Digest readers #{n}",
          permissions: %{"tasks.promote" => "membership_org"}
        })

      [one, two, three] = for _ <- 1..3, do: member!(org)
      for user <- [one, two, three], do: {:ok, _} = Roles.assign(%{principal: user, role: role})

      # The third holder is also an external member elsewhere: an external user.
      {:ok, _} = Tenancy.mark_membership_external(%{user_id: three.id, org_id: other_org})
      assert Enum.sort([one.id, two.id, three.id]) == Roles.user_ids_holding(org, role.key)

      assert {:ok, %{delivered: 2}} = ready({:role, role.key})
      assert rows() |> Enum.map(& &1.user_id) |> Enum.sort() == Enum.sort([one.id, two.id])
    end

    test "a role is the root org's: a holder of the same role in another org gets nothing" do
      root_org = acme_org_id()
      child_org = tenant_org_id("plugin_inbox_child_#{System.unique_integer([:positive])}")
      root_holder = member!(root_org)
      child_holder = member!(child_org)

      assert {:ok, %{delivered: delivered}} = ready({:role, "member"})
      assert delivered >= 1
      reached = MapSet.new(rows(), & &1.user_id)
      assert MapSet.member?(reached, root_holder.id)
      refute MapSet.member?(reached, child_holder.id)
    end

    test "more than 500 recipients is refused and writes nothing" do
      ids = for _ <- 1..501, do: Ecto.UUID.generate()
      assert {:error, "Too many recipients: 501; at most 500 per call."} = ready(ids)
      assert rows() == []
    end

    test "agents and ids that are not people are refused", %{alice: alice} do
      assert {:error, "Agents cannot receive a plugin's inbox items."} =
               ready({:agent, Ecto.UUID.generate()})

      stranger = Ecto.UUID.generate()
      assert {:error, "Not a person: " <> _} = ready([alice.id, stranger])
      assert rows() == []
    end
  end

  describe "push" do
    test "a push: true kind pushes once, titled with the plugin's name", %{alice: alice} do
      assert {:ok, %{delivered: 1}} =
               publish(%{kind: "digest_alert", key: "a1", to: {:user, alice.id}, title: "Ready"})

      alice_id = alice.id
      assert_receive {:notif, ^alice_id, %{title: "Digest", body: "Ready"}}
      refute_receive {:notif, _, _}
    end

    test "a kind without push sends none", %{alice: alice} do
      assert {:ok, %{delivered: 1}} = ready({:user, alice.id})
      refute_receive {:notif, _, _}
    end

    test "a raising push transport still writes the row", %{alice: alice} do
      Application.put_env(:platform, :notifications_module, Raiser)

      assert {:ok, %{delivered: 1}} =
               publish(%{kind: "digest_alert", key: "a2", to: {:user, alice.id}, title: "Ready"})

      assert [%{kind: "digest_alert"}] = rows()
    end

    test "a plugin that stops pushing, or is switched off, pushes nothing more",
         %{alice: alice} do
      assert "digest_alert" in Platform.Inbox.push_kinds()

      Application.put_env(:platform, :digest_fixture_alert_push, false)
      refute "digest_alert" in Platform.Inbox.push_kinds()

      assert {:ok, %{delivered: 1}} =
               publish(%{kind: "digest_alert", key: "a3", to: {:user, alice.id}, title: "Quiet"})

      refute_receive {:notif, _, _}

      Application.delete_env(:platform, :digest_fixture_alert_push)
      Loader.unload("digest")
      refute "digest_alert" in Platform.Inbox.push_kinds()

      # Off: the plugin cannot publish, and its items stay, readable.
      assert {:error, "Not a plugin that is on"} =
               publish(%{kind: "digest_alert", key: "a4", to: {:user, alice.id}, title: "Off"})

      assert [%{title: "Quiet", source_type: "plugin:digest"}] = rows()
    end
  end

  describe "kinds" do
    test "another plugin's kind or a core kind is refused, and nothing is written",
         %{root: root, alice: alice} do
      PluginFixtures.write_plugin!(root, "notes_other", [
        {"lib/notes_other/extension.ex",
         """
         defmodule Plugins.NotesOther.Extension do
           @moduledoc false
           @behaviour Platform.Extension

           @impl true
           def inbox_kinds do
             [%{kind: "other_note", source_type: "other", label: "Note", icon: "hero-bell",
                stays_listed_on_open: false}]
           end

           @impl true
           def canvas_kinds, do: []
           @impl true
           def mcp_tool_bundles, do: []
           @impl true
           def runtime_channel_events, do: []
           @impl true
           def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
           @impl true
           def runtime_disconnected(_runtime_id), do: :ok
           @impl true
           def live_hooks, do: []
           @impl true
           def experiment_surfaces, do: []
           @impl true
           def experiment_metrics, do: %{}
           @impl true
           def migrations_path, do: nil
         end
         """}
      ])

      assert {:ok, _} = Loader.load(root, "notes_other")

      for kind <- ["other_note", "chat_mention", "task_plan_review"] do
        assert {:error, "Not your inbox kind"} =
                 publish(%{kind: kind, key: "k", to: {:user, alice.id}, title: "Hi"})
      end

      assert Repo.aggregate(from(i in Item, where: i.user_id == ^alice.id), :count) == 0

      # The other plugin's kind is stamped with ITS name, whatever it declared.
      assert %{source_type: "plugin:notes_other", plugin: "notes_other"} =
               Platform.Extensions.inbox_kind("other_note")

      assert %{source_type: "plugin:digest", plugin: "digest"} =
               Platform.Extensions.inbox_kind("digest_ready")
    end

    test "a module that is not a plugin that is on is refused", %{alice: alice} do
      assert {:error, "Not a plugin that is on"} =
               Inbox.publish(Platform.Extension, %{
                 kind: "digest_ready",
                 key: "k",
                 to: {:user, alice.id},
                 title: "Hi"
               })
    end
  end

  describe "the plugin's name on its items" do
    test "a reserved or over-long display name is refused at publish; the plugin stays on",
         %{alice: alice} do
      # The install's own name, spaced out and in another case: folded before
      # the comparison.
      acme_org_id()
      install = Platform.Tenancy.get_root_org().name

      spaced =
        " " <> (install |> String.downcase() |> String.graphemes() |> Enum.join(" ")) <> " "

      for title <- ["Inbox", " inbox ", "Up dates", spaced, String.duplicate("a", 25)] do
        Application.put_env(:platform, :digest_fixture_title, title)
        assert {:error, reason} = ready({:user, alice.id})
        assert reason =~ "The plugin's name"
      end

      assert rows() == []
      assert Registry.status("digest").status == :on

      Application.put_env(:platform, :digest_fixture_title, String.duplicate("a", 24))
      assert {:ok, %{delivered: 1}} = ready({:user, alice.id})
    end

    test "reserved_names/0 lists core's surfaces, this install's name and configured names" do
      acme_org_id()
      Application.put_env(:platform, :plugins_reserved_names, ["Headquarters"])
      on_exit(fn -> Application.delete_env(:platform, :plugins_reserved_names) end)
      names = Inbox.reserved_names()

      for name <-
            ~w(Burrow Inbox Approvals Chat Tasks Goals Social Meetings Admin Updates Plugins Calendar Agents),
          do: assert(name in names)

      assert Platform.Tenancy.get_root_org().name in names
      assert "Headquarters" in names
    end
  end
end
