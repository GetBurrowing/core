defmodule PlatformWeb.ChatLiveSharedChannelTest do
  @moduledoc """
  The "Shared with <install>" row in a channel's details and its sheet (task
  01a2b37e stage 3): whom mentions that arrive from the other install may
  notify. Stored values and audit rows are read through `Repo`, so a sheet
  that merely looks right cannot pass.
  """

  # async: false — one test adds a CHECK to a table for its own transaction.
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Platform.Chat
  alias Platform.ExternalUserFixtures
  alias Platform.Federation.Peers
  alias Platform.Federation.Peers.MentionList
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Federation.Peers.SharedSpaces
  alias Platform.FederationPeerFixtures
  alias Platform.Repo
  alias PlatformWeb.ChatLive.Partials.SharedChannelSheet

  @panel_row "#details-panel [data-role='details-shared-channel']"
  @phone_row "[data-role='space-sheet-shared-channel']"
  @popover "#shared-channel-popover"
  @sheet "#shared-channel-sheet"
  # What the fixture peer is called.
  @install "Remote"

  defp shared_channel!(opts \\ []) do
    space = ExternalUserFixtures.channel!(Keyword.get(opts, :channel, %{}))
    peer = FederationPeerFixtures.peer_for!(FederationPeerFixtures.remote_install())

    %SharedSpace{}
    |> SharedSpace.create_changeset(%{
      peer_id: peer.id,
      local_space_id: space.id,
      remote_space_id: Ecto.UUID.generate(),
      role: "owner"
    })
    |> Repo.insert!()

    %{space: space, peer: peer}
  end

  defp member!(space, role \\ "member") do
    user = ExternalUserFixtures.create_user!()

    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        role: role,
        joined_at: DateTime.utc_now()
      })

    user
  end

  defp open_details(conn, user, space) do
    {:ok, view, _html} =
      conn |> init_test_session(current_user_id: user.id) |> live(~p"/chat/#{space.slug}")

    render_click(view, "details_open", %{"page" => "space"})
    view
  end

  defp open_sheet(conn, user, space) do
    view = open_details(conn, user, space)
    view |> element(@panel_row) |> render_click()
    view
  end

  defp option(surface, value),
    do: "#{surface} [data-role='inbound-mentions-option'][data-value='#{value}']"

  defp checked?(view, value, surface \\ @popover),
    do: has_element?(view, option(surface, value) <> "[aria-checked='true']")

  defp choose(view, value), do: view |> element(option(@popover, value)) |> render_click()
  defp stored(space), do: SharedSpaces.get_by_local_space(space.id).inbound_mentions

  defp audit_count(space) do
    Repo.aggregate(
      from(e in Platform.Audit.Event,
        where:
          e.event_type == "federation.shared_space.inbound_mentions_changed" and
            e.resource_id == ^space.id
      ),
      :count
    )
  end

  defp text(view, selector), do: view |> element(selector) |> render() |> plain()

  defp plain(html),
    do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  # ── the row ──────────────────────────────────────────────────────────────

  describe "the row" do
    test "sits under Agents on both surfaces and names the install and the setting", ctx do
      %{space: space} = shared_channel!()
      user = member!(space)
      view = open_details(ctx.conn, user, space)

      assert text(view, @panel_row) == "Shared with Remote Mentions: off (not chosen)"
      assert view |> element(@panel_row) |> render() =~ "hero-globe-alt"

      render_click(view, "open_space_sheet", %{})
      render_click(view, "space_sheet_page", %{"page" => "space"})
      assert text(view, @phone_row) == "Shared with Remote Mentions: off (not chosen)"

      for {value, preview} <- [
            {"off", "Mentions: off"},
            {"people", "Mentions: people"},
            {"people_and_agents", "Mentions: people and agents"}
          ] do
        admin = member!(space, "admin")
        {:ok, _} = Peers.set_inbound_mentions(admin.id, space.id, value)
        assert text(view, @panel_row) == "Shared with Remote " <> preview
      end
    end

    test "is absent for an unshared channel and a revoked share", ctx do
      unshared = ExternalUserFixtures.channel!()
      user = member!(unshared)
      refute has_element?(open_details(ctx.conn, user, unshared), @panel_row)

      %{space: space, peer: peer} = shared_channel!()
      user = member!(space)
      # POSITIVE CONTROL before the revoke.
      assert has_element?(open_details(ctx.conn, user, space), @panel_row)
      SharedSpaces.revoke_for_peer(peer.id)
      refute has_element?(open_details(ctx.conn, user, space), @panel_row)
    end

    test "an external viewer has no row and cannot open the sheet", ctx do
      org = Platform.Tenancy.get_org_by_slug!("globex")
      %{space: space} = shared_channel!(channel: %{org_id: org.id})
      external = ExternalUserFixtures.external_user!(org)
      ExternalUserFixtures.add_user!(space.id, external.id)

      view = open_details(ctx.conn, external, space)
      refute render(view) =~ "Shared with"
      render_click(view, "shared_channel_open", %{})
      refute has_element?(view, @popover)
      assert :sys.get_state(view.pid).socket.assigns.shared_channel == nil

      # POSITIVE CONTROL: an internal member of the same channel has it.
      assert has_element?(open_details(ctx.conn, member!(space), space), @panel_row)
    end
  end

  # ── the sheet ────────────────────────────────────────────────────────────

  describe "the sheet" do
    test "carries every line on both surfaces; an admin's radios are enabled", ctx do
      %{space: space} = shared_channel!()
      view = open_sheet(ctx.conn, member!(space, "admin"), space)

      for surface <- [@popover, @sheet] do
        shown = text(view, surface)

        for line <-
              [:title, :scope, :undecided] |> Enum.map(&SharedChannelSheet.text(&1, @install)),
            do: assert(shown =~ line)

        for {value, label, meaning} <- SharedChannelSheet.options(@install) do
          row = text(view, option(surface, value))
          assert row =~ label
          assert row =~ meaning
          refute has_element?(view, option(surface, value) <> "[disabled]")
        end

        assert checked?(view, "off", surface)
        refute shown =~ SharedChannelSheet.text(:view_only, @install)
        refute shown =~ "will notify"
      end

      render_click(view, "shared_channel_close", %{})
      refute has_element?(view, @popover)
    end

    test "the undecided line is gone after the first choice, also after Off", ctx do
      %{space: space} = shared_channel!()
      view = open_sheet(ctx.conn, member!(space, "admin"), space)
      assert has_element?(view, "#{@popover} [data-role='shared-channel-undecided']")

      choose(view, "off")
      render_async(view)
      refute has_element?(view, "#{@popover} [data-role='shared-channel-undecided']")
      assert text(view, @panel_row) == "Shared with Remote Mentions: off"
      assert audit_count(space) == 1
    end

    test "a choice shows as saving, then as stored, here and in a second window", ctx do
      %{space: space} = shared_channel!()
      admin = member!(space, "admin")
      view = open_sheet(ctx.conn, admin, space)
      other = open_sheet(ctx.conn, member!(space), space)

      # The answer to the click: saving, and the mark has not moved yet.
      saving = view |> element(option(@popover, "people")) |> render_click()
      doc = LazyHTML.from_fragment(saving)

      assert doc |> LazyHTML.query(option(@popover, "people")) |> LazyHTML.text() =~ "Saving…"

      assert doc
             |> LazyHTML.query(option(@popover, "off") <> "[aria-checked='true']")
             |> Enum.count() == 1

      render_async(view)
      assert checked?(view, "people")
      refute has_element?(view, "[data-role='inbound-mentions-saving']")
      assert stored(space) == "people"
      assert audit_count(space) == 1

      assert checked?(other, "people")
      assert text(other, @panel_row) == "Shared with Remote Mentions: people"
    end

    test "a failed save keeps the old choice; Retry applies the attempted one", ctx do
      %{space: space} = shared_channel!()
      admin = member!(space, "admin")
      {:ok, _} = Peers.set_inbound_mentions(admin.id, space.id, "people")
      view = open_sheet(ctx.conn, admin, space)

      # A real failure of the write, rolled back with the test's transaction.
      Repo.query!("""
      ALTER TABLE federation_shared_spaces
        ADD CONSTRAINT refuse_for_test CHECK (inbound_mentions <> 'people_and_agents')
      """)

      capture_log(fn ->
        choose(view, "people_and_agents")
        render_async(view)
      end)

      failed = "#{@popover} [data-role='inbound-mentions-failed']"
      assert text(view, failed) =~ "Couldn't save. The setting hasn't changed."
      assert checked?(view, "people")
      refute checked?(view, "people_and_agents")
      assert stored(space) == "people"
      assert audit_count(space) == 1

      # Announced, and right above the attempted choice on both surfaces.
      for surface <- [@popover, @sheet] do
        assert has_element?(
                 view,
                 "#{surface} [data-role='inbound-mentions-failed'][role='alert']" <>
                   " + [data-value='people_and_agents']"
               )
      end

      Repo.query!("ALTER TABLE federation_shared_spaces DROP CONSTRAINT refuse_for_test")
      view |> element("#{@popover} [data-role='inbound-mentions-retry']") |> render_click()
      render_async(view)

      refute has_element?(view, failed)
      assert checked?(view, "people_and_agents")
      assert stored(space) == "people_and_agents"
      assert audit_count(space) == 2
    end

    test "a plain member sees the choice and cannot change it, forged event included", ctx do
      %{space: space} = shared_channel!()
      {:ok, _} = Peers.set_inbound_mentions(member!(space, "admin").id, space.id, "people")
      view = open_sheet(ctx.conn, member!(space), space)

      assert checked?(view, "people")

      for value <- ["off", "people", "people_and_agents"],
          do: assert(has_element?(view, option(@popover, value) <> "[disabled]"))

      assert text(view, "#{@popover} [data-role='shared-channel-view-only']") ==
               "Only channel admins can change this."

      render_click(view, "inbound_mentions_set", %{"setting" => "people_and_agents"})
      render_async(view)

      assert stored(space) == "people"
      assert audit_count(space) == 1
      assert checked?(view, "people")
      refute has_element?(view, "[data-role='inbound-mentions-retry']")
    end

    test "an unknown value and a malformed event change nothing", ctx do
      %{space: space} = shared_channel!()
      view = open_sheet(ctx.conn, member!(space, "admin"), space)

      render_click(view, "inbound_mentions_set", %{"setting" => "everyone"})
      render_async(view)
      render_click(view, "inbound_mentions_set", %{"setting" => %{"a" => "b"}})
      render_click(view, "inbound_mentions_set", %{})
      # What a browser sends for a key that is not `setting`.
      render_click(view, "inbound_mentions_set", %{"value" => "people"})
      render_async(view)

      assert stored(space) == "off"
      assert audit_count(space) == 0
      assert checked?(view, "off")
    end

    test "the space is the one on screen, never one the client names", ctx do
      %{space: space} = shared_channel!()
      %{space: other} = shared_channel!()
      admin = member!(space, "admin")

      {:ok, _} =
        Chat.add_participant(other.id, %{
          participant_type: "user",
          participant_id: admin.id,
          role: "admin",
          joined_at: DateTime.utc_now()
        })

      view = open_sheet(ctx.conn, admin, space)
      forged = %{"setting" => "people", "space_id" => other.id, "id" => other.id}
      render_click(view, "inbound_mentions_set", forged)
      render_async(view)

      assert stored(space) == "people"
      assert stored(other) == "off"
    end

    test "the install's name is rendered as text", ctx do
      %{space: space, peer: peer} = shared_channel!()
      Repo.update!(Ecto.Changeset.change(peer, display_name: "<b id=\"x\">Acme</b>"))
      view = open_sheet(ctx.conn, member!(space), space)

      refute has_element?(view, "b#x")
      assert text(view, @panel_row) =~ "Shared with <b id=\"x\">Acme</b>"
    end
  end

  # ── the at-sign list ─────────────────────────────────────────────────────

  describe "the other install's members in the composer" do
    @options "#compose-mention-list [role=option]"
    @notice "[data-role='mention-list-notice']"

    defp receive_list!(%{space: space, peer: peer}, mentions, members) do
      {:ok, _} =
        MentionList.accept(peer, %{
          "space_id" => space.id,
          "mentions" => mentions,
          "members" =>
            for(
              {name, kind} <- members,
              do: %{"ref" => Ecto.UUID.generate(), "name" => name, "kind" => kind}
            )
        })
    end

    defp type_at(view, query \\ "", source \\ "compose-form"),
      do: render_hook(view, "mention_query", %{"query" => query, "source" => source})

    defp open_channel(conn, user, space) do
      {:ok, view, _html} =
        conn |> init_test_session(current_user_id: user.id) |> live(~p"/chat/#{space.slug}")

      view
    end

    test "are offered with their install; an open window follows a new list", ctx do
      %{space: space} = shared = shared_channel!()
      receive_list!(shared, "people_and_agents", [{"Kim", "person"}, {"Nova", "agent"}])
      view = open_channel(ctx.conn, member!(space), space)

      type_at(view)
      assert has_element?(view, @options <> "[data-mention-name='Kim (via Remote)']", "On Remote")
      nova = @options <> "[data-mention-name='Nova (via Remote)']"
      assert text(view, nova) =~ "agent"
      refute has_element?(view, @notice)

      # A thread reply does not cross, so nobody over there is offered.
      refute type_at(view, "", "inline-thread-compose-form-#{Ecto.UUID.generate()}") =~
               "(via Remote)"

      receive_list!(shared, "off", [])
      type_at(view)
      refute has_element?(view, @options, "On Remote")
      assert text(view, @notice) == "Remote hasn't turned on mentions for this channel."
    end

    test "after a revoke nobody from there is offered, not even who has posted", ctx do
      %{space: space, peer: peer} = shared_channel!()

      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "system",
          participant_id: Ecto.UUID.generate(),
          display_name: "Pat (via Remote)",
          joined_at: DateTime.utc_now()
        })

      user = member!(space)
      view = open_channel(ctx.conn, user, space)
      pat = @options <> "[data-mention-name='Pat (via Remote)']"

      # POSITIVE CONTROL: no list was received, so who has posted is offered.
      type_at(view)
      assert has_element?(view, pat)

      {:ok, _} = Peers.revoke(peer, notify: false)

      for window <- [view, open_channel(ctx.conn, user, space)] do
        type_at(window)
        assert has_element?(window, @options)
        refute has_element?(window, pat)
        refute has_element?(window, @notice)
      end
    end

    test "before any list, and for a channel that is not shared, nothing is said", ctx do
      %{space: space} = shared_channel!()
      unshared = ExternalUserFixtures.channel!()

      for channel <- [space, unshared] do
        view = open_channel(ctx.conn, member!(channel), channel)
        type_at(view)
        assert has_element?(view, @options)
        refute has_element?(view, @options, "On Remote")
        refute has_element?(view, @notice)
      end
    end

    test "a list that arrives leaves a failed save's notice standing", ctx do
      %{space: space} = shared = shared_channel!()
      admin = member!(space, "admin")
      view = open_sheet(ctx.conn, admin, space)

      Repo.query!("""
      ALTER TABLE federation_shared_spaces
        ADD CONSTRAINT refuse_for_test CHECK (inbound_mentions <> 'people')
      """)

      capture_log(fn ->
        choose(view, "people")
        render_async(view)
      end)

      failed = "#{@popover} [data-role='inbound-mentions-failed']"
      assert has_element?(view, failed)
      receive_list!(shared, "people", [{"Kim", "person"}])
      _ = render(view)
      assert has_element?(view, failed)
    end
  end
end
