defmodule Platform.NavigationTest do
  @moduledoc """
  `Platform.Navigation`: a person's own navigation order (task 01a2522a
  stage 3). The rule is pure (`resolve/2`), so most of this needs no
  database; the save tests write `users.preferences["nav"]`.

  Each rule of the feature is one test, named after the rule.
  """
  use Platform.DataCase, async: true

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Navigation
  alias Platform.Repo

  # Stand-ins for destinations: `resolve/2` reads only `:key`.
  @core ~w(chat calendar inbox tasks voice email files games agents skills context locations
           changelog)a

  defp dests(keys), do: Enum.map(keys, &%{key: &1, label: to_string(&1)})
  defp everything, do: dests(@core ++ [:ext_one, :ext_two])
  defp keys(list), do: Enum.map(list, & &1.key)
  defp drawn(result), do: keys(result.four ++ result.rest)

  defp insert_user(prefs \\ %{}) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "nav_#{n}@example.com",
      name: "Nav Test #{n}",
      oidc_sub: "oidc-nav-#{n}",
      preferences: prefs
    })
  end

  describe "resolve/2" do
    test "nothing saved gives the default" do
      for stored <- [nil, %{}, %{"nav" => nil}, %User{preferences: nil}, "garbage", 7] do
        result = Navigation.resolve(everything(), stored)

        assert keys(result.four) == [:chat, :calendar, :inbox, :tasks]

        assert keys(result.rest) ==
                 [:voice, :ext_one, :ext_two] ++
                   [:email, :files, :agents, :skills, :context, :locations, :changelog]

        assert result.hidden == []
      end

      assert Navigation.default_four() == [:chat, :calendar, :inbox, :tasks]
    end

    test "Games is off until a person turns it on" do
      off = Navigation.resolve(everything(), nil)
      refute :games in drawn(off)
      assert :games in keys(off.available)

      on = Navigation.resolve(everything(), %{"shown" => ["games"]})
      # Its place with nothing else saved is the default's: after Files.
      assert Enum.drop_while(drawn(on), &(&1 != :files)) |> Enum.take(2) == [:files, :games]

      # Naming it in the order is not turning it on.
      ordered = Navigation.resolve(everything(), %{"order" => ["games", "chat"]})
      refute :games in drawn(ordered)

      # Hidden wins over shown.
      both = Navigation.resolve(everything(), %{"shown" => ["games"], "hidden" => ["games"]})
      refute :games in drawn(both)
    end

    test "the first four are the bar" do
      stored = %{"order" => ["files", "ext_two", "chat", "skills", "tasks"]}
      result = Navigation.resolve(everything(), stored)

      # An extension's item can be among the four.
      assert keys(result.four) == [:files, :ext_two, :chat, :skills]
      assert hd(keys(result.rest)) == :tasks
      assert drawn(result) -- keys(result.four) == keys(result.rest)

      # Fewer than four visible items: fewer tabs, no gap, nothing in the rest.
      few = Navigation.resolve(dests([:chat, :files]), stored)
      assert keys(few.four) == [:files, :chat]
      assert few.rest == []

      # Hiding one of the four pulls the next one up.
      pulled = Navigation.resolve(everything(), Map.put(stored, "hidden", ["ext_two"]))
      assert keys(pulled.four) == [:files, :chat, :skills, :tasks]
    end

    test "a new item appears for everybody" do
      # A person who arranged everything they could see at the time.
      stored = %{"order" => ["tasks", "chat", "inbox", "calendar", "changelog"]}
      before = Navigation.resolve(dests([:chat, :calendar, :inbox, :tasks, :changelog]), stored)
      assert drawn(before) == [:tasks, :chat, :inbox, :calendar, :changelog]

      # Then Voice, Files and an extension's item become visible to them.
      later =
        Navigation.resolve(
          dests([:chat, :calendar, :inbox, :tasks, :changelog, :files, :ext_new, :voice]),
          stored
        )

      # After their saved ones, in the default's order (Voice, extensions, Files).
      assert drawn(later) ==
               [:tasks, :chat, :inbox, :calendar, :changelog, :voice, :ext_new, :files]

      # And for a person with nothing saved.
      assert :ext_new in drawn(Navigation.resolve(dests([:chat, :ext_new]), nil))
    end

    test "a module's item that is new to a person with their own order goes to the end" do
      # A person who arranged every core item, before any module was there.
      own =
        ~w(files chat tasks inbox calendar changelog voice email agents skills context locations)

      stored = %{"order" => own}
      core_only = Navigation.resolve(dests(@core), stored)
      assert Enum.map(drawn(core_only), &to_string/1) == own

      # Two modules arrive. Their items stand after everything the person
      # placed, in the modules' own order, and nothing the person placed moves.
      with_modules = Navigation.resolve(dests(@core ++ [:ext_one, :ext_two]), stored)
      assert Enum.map(drawn(with_modules), &to_string/1) == own ++ ~w(ext_one ext_two)
      assert keys(with_modules.four) == keys(core_only.four)

      # With nothing saved the same two take the default's slot after Voice.
      fresh = drawn(Navigation.resolve(dests(@core ++ [:ext_one, :ext_two]), nil))
      assert [:voice, :ext_one, :ext_two] == fresh |> Enum.drop(4) |> Enum.take(3)
    end

    test "an item that no longer exists is skipped silently" do
      stored = %{
        "order" => ["gone_plugin", "tasks", "", "chat", "another gone one"],
        "hidden" => ["never_existed"],
        "shown" => ["neither_did_this"]
      }

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          result = Navigation.resolve(dests([:chat, :tasks, :files]), stored)
          assert drawn(result) == [:tasks, :chat, :files]
          assert result.hidden == []
        end)

      assert log == ""

      # Reading does not rewrite the stored value: the keys are still there.
      user = insert_user(%{"nav" => stored})
      _ = Navigation.resolve(dests([:chat]), Accounts.get_user(user.id))
      assert Accounts.get_user(user.id).preferences["nav"] == stored
    end

    test "a stored key is never turned into an atom" do
      name = "nav_never_an_atom_#{System.unique_integer([:positive])}"
      stored = %{"order" => [name, "chat"], "hidden" => [name], "shown" => [name]}

      assert drawn(Navigation.resolve(dests([:chat, :files]), stored)) == [:chat, :files]
      assert {:ok, _} = Navigation.apply_change(dests([:chat, :files]), stored, {:hide, :files})

      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end

      # And the source does not reach for either conversion.
      source = File.read!("lib/platform/navigation.ex")
      refute source =~ "String.to_atom"
      refute source =~ "to_existing_atom"
      refute source =~ "binary_to_atom"
    end

    test "who may see an item is decided as today" do
      # Everything the person ever saved, shown and ordered first.
      stored = %{
        "order" => ["agents", "email", "games", "chat"],
        "shown" => ["games", "agents", "email"]
      }

      # They may now see only Chat and Files.
      result = Navigation.resolve(dests([:chat, :files]), stored)

      assert drawn(result) == [:chat, :files]
      assert keys(result.available) == [:chat, :files]
      assert result.hidden == []
    end

    test "hiding is not a permission" do
      stored = %{"hidden" => ["inbox", "files", "ext_one"]}
      result = Navigation.resolve(everything(), stored)

      for key <- [:inbox, :files, :ext_one] do
        refute key in drawn(result)
        assert key in keys(result.hidden)
        assert key in keys(result.available)
      end

      assert keys(result.four) == [:chat, :calendar, :tasks, :voice]
    end

    test "for any saved value: no duplicate, nothing unseen, every drawable item once" do
      :rand.seed(:exsss, {2522, 3, 17})
      pool = Enum.map(@core ++ [:ext_one, :ext_two], &to_string/1) ++ ["gone", "", "x y"]

      for _ <- 1..300 do
        visible_keys =
          Enum.filter(@core ++ [:ext_one, :ext_two], fn _ -> :rand.uniform() < 0.7 end)

        pick = fn -> for _ <- 1..:rand.uniform(12), do: Enum.random(pool) end
        stored = %{"order" => pick.(), "hidden" => pick.(), "shown" => pick.()}

        stored =
          if :rand.uniform() < 0.1, do: Map.put(stored, "order", "not a list"), else: stored

        result = Navigation.resolve(dests(visible_keys), stored)
        drawn = drawn(result)

        assert drawn == Enum.uniq(drawn)
        assert drawn -- visible_keys == []
        assert length(result.four) <= 4
        assert result.rest == [] or length(result.four) == 4
        assert Enum.sort(keys(result.available)) == Enum.sort(visible_keys)

        hidden = if is_list(stored["hidden"]), do: stored["hidden"], else: []
        shown = stored["shown"]

        expected =
          Enum.filter(visible_keys, fn key ->
            name = to_string(key)
            name not in hidden and (key not in Navigation.default_off() or name in shown)
          end)

        assert Enum.sort(drawn) == Enum.sort(expected)
        expected_hidden = Enum.filter(visible_keys, &(to_string(&1) in hidden))
        assert Enum.sort(keys(result.hidden)) == Enum.sort(expected_hidden)
      end
    end
  end

  describe "stored on the server, per person" do
    test "stored on the server, per person" do
      user = insert_user(%{"chat_section_order" => ["a", "b"], "meeting_ring" => false})
      nav = %{"order" => ["files", "chat"], "hidden" => ["voice"], "shown" => ["games"]}

      assert {:ok, %User{} = saved} = Navigation.put(user.id, nav)

      # One key, `nav`, in users.preferences; the sibling keys are untouched.
      assert saved.preferences == %{
               "chat_section_order" => ["a", "b"],
               "meeting_ring" => false,
               "nav" => nav
             }

      # Read back from the row, on any device.
      reread = Accounts.get_user(user.id)
      assert Navigation.get(reread) == nav
      assert Navigation.key() == "nav"

      result = Navigation.resolve(everything(), reread)
      assert Enum.take(drawn(result), 2) == [:files, :chat]
      assert :games in drawn(result)
      refute :voice in drawn(result)
    end

    test "another person's order is unaffected" do
      one = insert_user()
      other = insert_user()

      {:ok, _} = Navigation.put(one.id, %{"order" => ["files"], "hidden" => ["chat"]})

      assert Accounts.get_user(other.id).preferences == %{}
      assert Navigation.get(Accounts.get_user(other.id)) == Navigation.get(nil)

      mine = Navigation.resolve(everything(), Accounts.get_user(one.id))
      theirs = Navigation.resolve(everything(), Accounts.get_user(other.id))

      assert hd(drawn(mine)) == :files
      refute :chat in drawn(mine)
      assert keys(theirs.four) == [:chat, :calendar, :inbox, :tasks]

      # And a change to one never writes the other's row.
      {:ok, _} = Navigation.change(other.id, everything(), {:hide, :tasks})
      assert Navigation.get(Accounts.get_user(one.id))["hidden"] == ["chat"]
      assert Navigation.get(Accounts.get_user(other.id))["hidden"] == ["tasks"]
    end

    test "put/2 refuses a malformed value and writes nothing" do
      user = insert_user(%{"nav" => %{"order" => ["chat"]}})
      long = String.duplicate("k", 101)

      for bad <- [
            nil,
            "chat",
            ["chat"],
            %{"order" => "chat"},
            %{"order" => [:chat]},
            %{"order" => [1]},
            %{"order" => [long]},
            %{"order" => [""]},
            %{"hidden" => Enum.map(1..201, &"k#{&1}")},
            %{"order" => [], "extra" => []}
          ] do
        assert Navigation.put(user.id, bad) == {:error, :invalid}
      end

      assert Accounts.get_user(user.id).preferences["nav"] == %{"order" => ["chat"]}

      # The edges that are allowed.
      edge = %{"order" => [String.duplicate("k", 100)], "hidden" => Enum.map(1..200, &"k#{&1}")}
      assert {:ok, _} = Navigation.put(user.id, edge)

      assert Navigation.put(Ecto.UUID.generate(), %{}) == {:error, :not_found}
      assert Navigation.put("not-a-uuid", %{}) == {:error, :not_found}
      assert Navigation.put(nil, %{}) == {:error, :not_found}
    end
  end

  describe "change/3" do
    test "a move works on the whole resolved order, for somebody who saved nothing" do
      user = insert_user()
      visible = dests([:chat, :calendar, :inbox, :tasks, :voice, :files])

      assert {:ok, saved} = Navigation.change(user.id, visible, {:move, :files, {:before, :chat}})

      assert drawn(Navigation.resolve(visible, saved)) ==
               [:files, :chat, :calendar, :inbox, :tasks, :voice]

      assert {:ok, saved} = Navigation.change(user.id, visible, {:move, :chat, :last})

      assert drawn(Navigation.resolve(visible, saved)) ==
               [:files, :calendar, :inbox, :tasks, :voice, :chat]

      # A key that is not one of the person's destinations is refused.
      assert Navigation.change(user.id, visible, {:move, :agents, :last}) == {:error, :invalid}

      assert Navigation.change(user.id, visible, {:move, :chat, {:before, :agents}}) ==
               {:error, :invalid}

      assert Navigation.change(user.id, visible, {:hide, :agents}) == {:error, :invalid}
      assert Navigation.change(user.id, visible, :nonsense) == {:error, :invalid}
    end

    test "hide, show and reset" do
      user = insert_user()
      visible = dests([:chat, :files, :games])

      {:ok, saved} = Navigation.change(user.id, visible, {:hide, :files})
      assert drawn(Navigation.resolve(visible, saved)) == [:chat]

      {:ok, saved} = Navigation.change(user.id, visible, {:show, :files})
      assert drawn(Navigation.resolve(visible, saved)) == [:chat, :files]

      {:ok, saved} = Navigation.change(user.id, visible, {:show, :games})
      assert drawn(Navigation.resolve(visible, saved)) == [:chat, :files, :games]

      {:ok, saved} = Navigation.change(user.id, visible, {:hide, :games})
      assert drawn(Navigation.resolve(visible, saved)) == [:chat, :files]

      {:ok, saved} = Navigation.change(user.id, visible, :reset)
      assert saved.preferences["nav"] == %{"order" => [], "hidden" => [], "shown" => []}
    end

    test "a stored key without an item keeps its place through a save" do
      # The plugin is off today; its key sits between Chat and Files.
      stored = %{
        "order" => ["chat", "plugin_off_today", "files", "tasks"],
        "hidden" => ["plugin_off_today"]
      }

      user = insert_user(%{"nav" => stored})
      visible = dests([:chat, :files, :tasks])

      {:ok, saved} = Navigation.change(user.id, visible, {:move, :tasks, {:before, :chat}})

      assert saved.preferences["nav"]["order"] == ["tasks", "chat", "plugin_off_today", "files"]
      assert saved.preferences["nav"]["hidden"] == ["plugin_off_today"]

      # Back tomorrow: still hidden, and still after Chat.
      back = dests([:chat, :files, :tasks, :plugin_off_today])
      result = Navigation.resolve(back, saved)
      assert keys(result.available) == [:tasks, :chat, :plugin_off_today, :files]
      assert keys(result.hidden) == [:plugin_off_today]
    end

    test "one person, two windows, one move in each: both are kept" do
      user = insert_user()
      visible = dests([:chat, :calendar, :inbox, :tasks, :voice, :files])

      # Both windows opened on the default order and still show it. Window
      # one moves Files to the front; window two, which has not re-rendered,
      # moves Voice to the front. Each move is applied to the order stored
      # at that moment, so the second does not undo the first.
      {:ok, _} = Navigation.change(user.id, visible, {:move, :files, {:before, :chat}})
      {:ok, saved} = Navigation.change(user.id, visible, {:move, :voice, {:before, :chat}})

      assert drawn(Navigation.resolve(visible, saved)) ==
               [:files, :voice, :chat, :calendar, :inbox, :tasks]
    end
  end
end

defmodule Platform.NavigationConcurrentSaveTest do
  @moduledoc """
  Two writers on two database connections at the same moment (task 01a2522a
  stage 3): the second waits for the first's row lock and then works on what
  the first stored, so neither move is lost.

  Outside the SQL sandbox (`Sandbox.mode(Repo, :auto)`), because inside it
  every process shares one connection and a row lock cannot be contended.
  The test deletes its own row. NOT async.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Navigation
  alias Platform.Repo

  test "two windows saving at the same moment: both moves are kept" do
    Sandbox.mode(Repo, :auto)
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "nav-race-#{n}@example.com",
        oidc_sub: "nav-race-#{n}",
        name: "Nav race"
      })

    visible = Enum.map(~w(chat calendar inbox tasks voice files)a, &%{key: &1})
    parent = self()

    try do
      # Window one takes the row lock and holds it until told to go on.
      first =
        Task.async(fn ->
          Accounts.update_nav_preference(user.id, fn stored ->
            send(parent, {:first_holds_the_lock, self()})

            receive do
              :go_on ->
                Navigation.apply_change(visible, stored, {:move, :files, {:before, :chat}})
            after
              10_000 -> {:error, :never_released}
            end
          end)
        end)

      assert_receive {:first_holds_the_lock, first_pid}, 5_000

      # Window two starts while the lock is held. It read nothing yet.
      second =
        Task.async(fn ->
          send(parent, :second_started)

          Accounts.update_nav_preference(user.id, fn stored ->
            send(parent, {:second_read, stored})
            Navigation.apply_change(visible, stored, {:move, :voice, {:before, :chat}})
          end)
        end)

      assert_receive :second_started, 5_000
      # The second writer must be waiting on the lock: it has not read.
      refute_receive {:second_read, _}, 500

      send(first_pid, :go_on)
      assert {:ok, _} = Task.await(first, 15_000)
      assert {:ok, saved} = Task.await(second, 15_000)

      # What the second read is what the first stored, not the empty value
      # both windows started from.
      assert_receive {:second_read, %{"order" => ["files" | _]}}

      order = Navigation.resolve(visible, saved) |> Map.fetch!(:available) |> Enum.map(& &1.key)
      assert order == [:files, :voice, :chat, :calendar, :inbox, :tasks]
    after
      Repo.delete!(user)
      Sandbox.mode(Repo, :manual)
    end
  end
end
