defmodule PlatformWeb.AdminMeetingCohostLiveTest do
  @moduledoc """
  `/admin/meeting-cohost` (task 01a22de1 stage 3): a root admin sets, edits
  or removes the install's single meeting cohost profile. Admin-only by the
  `:admin` live_session; `CohostProfiles.put/2` and `remove/1` re-check root
  admin on the actor.

  Neutral fixtures only ("Studio"): no install's persona text in tests.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.InsightFixtures, only: [person!: 1]
  import Platform.TenancyFixtures, only: [root_admin!: 0, acme_org_id: 0]

  alias Platform.Chat
  alias Platform.Design.WcagContrast, as: W
  alias Platform.Meetings.CohostProfiles
  alias Platform.Meetings.CohostProfiles.Profile
  alias Platform.Meetings.Meeting
  alias Platform.Accounts.User
  alias Platform.Repo
  alias Platform.Tasks.Project
  alias Platform.Tenancy.OrgMembership
  alias Platform.Theming.ContrastPairs
  alias Platform.Theming.Presets
  alias PlatformWeb.AdminMeetingCohostLive

  @form "#admin-meeting-cohost-form"
  @preview ~s([data-role="cohost-preview"])
  @meeting_button ~s([data-role="show-cohost-mode"])
  @studio %{"name" => "Studio", "persona" => "Studio persona.", "briefing" => "Studio briefing."}

  defp conn_for(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  defp admin_view(conn) do
    {:ok, view, html} = conn |> conn_for(root_admin!()) |> live(~p"/admin/meeting-cohost")
    {view, html}
  end

  # ── Meeting fixtures (mirrors meeting_live_agent_invite_test.exs) ────────

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "cohost-admin-member-#{n}@example.com",
        name: "Cohost Admin Member #{n}",
        oidc_sub: "oidc-cohost-admin-member-#{n}"
      })

    Repo.insert!(
      OrgMembership.changeset(%OrgMembership{}, %{
        user_id: user.id,
        org_id: acme_org_id(),
        role: "member"
      })
    )

    user
  end

  defp meeting_with_member! do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{
        name: "Cohost Admin Space #{n}",
        slug: "cohost-admin-space-#{n}",
        kind: "channel"
      })

    project =
      Repo.insert!(
        Project.changeset(%Project{}, %{
          name: "Cohost Admin Project #{n}",
          slug: "cohost-admin-project-#{n}",
          org_id: acme_org_id()
        })
      )

    meeting_id = Platform.Types.UUIDv7.generate()

    {:ok, meeting} =
      %Meeting{id: meeting_id}
      |> Meeting.changeset(%{
        project_id: project.id,
        chat_space_id: space.id,
        slug: "cohost-admin-meeting-#{n}",
        name: "Cohost Admin Meeting #{n}",
        livekit_room_name: "meeting-#{meeting_id}"
      })
      |> Repo.insert()

    member = member!()

    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: member.id,
        joined_at: DateTime.utc_now()
      })

    {meeting, member}
  end

  defp open_meeting(conn, {meeting, member}) do
    {:ok, view, _} = conn |> conn_for(member) |> live(~p"/meetings/#{meeting.slug}")
    view
  end

  defp class_of(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("class")
    |> hd()
    |> String.split()
    |> Enum.sort()
  end

  # ── Route gate ───────────────────────────────────────────────────────────

  test "a non-admin mount is redirected by the :admin live_session", %{conn: conn} do
    assert {:error, {_, %{to: "/access-denied?module=admin"}}} =
             conn |> conn_for(person!("member")) |> live(~p"/admin/meeting-cohost")

    # Control: a root admin mounts the page.
    {_view, html} = admin_view(conn)
    assert html =~ "An agent people can invite into a meeting."
  end

  test "the admin index links here", %{conn: conn} do
    {:ok, view, _html} = conn |> conn_for(root_admin!()) |> live(~p"/admin")

    assert has_element?(
             view,
             ~s(a[data-role="admin-meeting-cohost-link"][href="/admin/meeting-cohost"])
           )
  end

  # ── Empty state and the form ─────────────────────────────────────────────

  test "with no profile the page shows the empty state, and setup opens the form", %{conn: conn} do
    {view, html} = admin_view(conn)

    assert html =~ "Cohost"
    assert html =~ "No cohost set up. Meetings don&#39;t offer one."
    assert has_element?(view, ~s([data-role="cohost-setup"]), "Set up a cohost")
    refute has_element?(view, @form)
    refute has_element?(view, ~s([data-role="cohost-remove"]))

    view |> element(~s([data-role="cohost-setup"])) |> render_click()

    assert has_element?(view, ~s(#{@form} input[name="profile[name]"][placeholder="e.g. Studio"]))
    assert has_element?(view, ~s(#{@form} input[name="profile[name]"][maxlength="40"]))
    assert has_element?(view, ~s(#{@form} textarea[name="profile[persona]"]))
    assert has_element?(view, ~s(#{@form} textarea[name="profile[briefing]"]))
    assert render(view) =~ "required"
    # No profile yet, so nothing to remove.
    refute has_element?(view, ~s([data-role="cohost-remove"]))
    refute CohostProfiles.get()
  end

  test "typing a name updates the preview button and its screen-reader line", %{conn: conn} do
    {view, _} = admin_view(conn)
    view |> element(~s([data-role="cohost-setup"])) |> render_click()

    refute has_element?(view, @preview)

    view |> form(@form, profile: %{name: "Studio"}) |> render_change()

    assert view |> element(~s([data-role="cohost-preview-button"])) |> render() =~
             ~r/Studio cohost\s+off/

    assert view |> element(~s([data-role="cohost-preview-sr"])) |> render() =~
             ~r/Participants will see: Studio cohost/

    view |> form(@form, profile: %{name: "Lab"}) |> render_change()
    assert view |> element(~s([data-role="cohost-preview-button"])) |> render() =~ "Lab cohost"
    refute render(view) =~ "Studio cohost"
    refute CohostProfiles.get()
  end

  test "the preview is inert: aria-hidden, no phx-click, not focusable", %{conn: conn} do
    {view, _} = admin_view(conn)
    view |> element(~s([data-role="cohost-setup"])) |> render_click()
    view |> form(@form, profile: %{name: "Studio"}) |> render_change()

    assert has_element?(view, ~s(#{@preview}[aria-hidden="true"][inert]))

    preview = view |> element(@preview) |> render()
    refute preview =~ "phx-click"
    refute preview =~ "<button"
    refute preview =~ "tabindex"
    refute preview =~ "<a "
  end

  test "the preview wears the meeting button's classes", %{conn: conn} do
    {:ok, _} = CohostProfiles.put(root_admin!(), @studio)
    {view, _} = admin_view(conn)
    meeting = open_meeting(conn, meeting_with_member!())

    assert class_of(view, ~s([data-role="cohost-preview-button"])) ==
             class_of(meeting, @meeting_button)
  end

  # ── Save ─────────────────────────────────────────────────────────────────

  test "save persists the profile and an open meeting re-renders with the button",
       %{conn: conn} do
    meeting = open_meeting(conn, meeting_with_member!())
    refute has_element?(meeting, @meeting_button)

    {view, _} = admin_view(conn)
    view |> element(~s([data-role="cohost-setup"])) |> render_click()
    html = view |> form(@form, profile: @studio) |> render_submit()

    assert html =~ "Cohost saved."

    assert %Profile{name: "Studio", persona: "Studio persona.", briefing: "Studio briefing."} =
             CohostProfiles.get()

    assert has_element?(view, ~s([data-role="cohost-remove"]), "Remove cohost")

    _ = :sys.get_state(meeting.pid)

    assert meeting
           |> element(~s(#{@meeting_button}[aria-label="Studio cohost"]))
           |> render() =~ ~r/Studio cohost\s+off/
  end

  test "editing an existing profile replaces it", %{conn: conn} do
    {:ok, _} = CohostProfiles.put(root_admin!(), @studio)
    {view, html} = admin_view(conn)

    assert html =~ "Studio persona."
    view |> form(@form, profile: %{name: "Lab"}) |> render_submit()
    assert %Profile{name: "Lab", persona: "Studio persona."} = CohostProfiles.get()
  end

  test "a name containing \"cohost\" is refused inline and nothing is saved", %{conn: conn} do
    {view, _} = admin_view(conn)
    view |> element(~s([data-role="cohost-setup"])) |> render_click()

    html = view |> form(@form, profile: Map.put(@studio, "name", "My cohost")) |> render_submit()

    assert view |> element(~s([data-role="cohost-field-error"])) |> render() =~
             "Leave out “cohost”; it&#39;s added for you"

    assert has_element?(view, ~s([data-role="cohost-field-error"]))
    refute html =~ "Cohost saved."
    assert CohostProfiles.get() == nil
  end

  test "blank persona and briefing are refused", %{conn: conn} do
    {view, _} = admin_view(conn)
    view |> element(~s([data-role="cohost-setup"])) |> render_click()

    view
    |> form(@form, profile: %{name: "Studio", persona: " ", briefing: ""})
    |> render_submit()

    errors =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-role="cohost-field-error"]))
      |> Enum.count()

    assert errors == 2
    assert CohostProfiles.get() == nil
  end

  # ── Remove ───────────────────────────────────────────────────────────────

  test "Remove asks once: Cancel keeps the row, Remove deletes it and the meeting button goes",
       %{conn: conn} do
    {:ok, _} = CohostProfiles.put(root_admin!(), @studio)
    meeting = open_meeting(conn, meeting_with_member!())
    assert has_element?(meeting, @meeting_button)

    {view, _} = admin_view(conn)

    view |> element(~s([data-role="cohost-remove"])) |> render_click()

    assert view |> element(~s([data-role="cohost-remove-confirm"])) |> render() =~
             "Remove cohost? It disappears from every meeting on this install."

    assert has_element?(view, ~s([data-role="cohost-remove-cancel"]), "Cancel")
    assert has_element?(view, ~s([data-role="cohost-remove-confirm-button"]), "Remove")
    # The first click deleted nothing.
    assert %Profile{name: "Studio"} = CohostProfiles.get()

    view |> element(~s([data-role="cohost-remove-cancel"])) |> render_click()
    refute has_element?(view, ~s([data-role="cohost-remove-confirm"]))
    assert %Profile{name: "Studio"} = CohostProfiles.get()

    view |> element(~s([data-role="cohost-remove"])) |> render_click()
    html = view |> element(~s([data-role="cohost-remove-confirm-button"])) |> render_click()

    assert html =~ "Cohost removed."
    assert html =~ "No cohost set up. Meetings don&#39;t offer one."
    assert CohostProfiles.get() == nil

    _ = :sys.get_state(meeting.pid)
    refute has_element?(meeting, @meeting_button)
  end

  test "an actor who is not a root admin cannot write through the page's context calls" do
    member = person!("member")
    assert {:error, :unauthorized} = CohostProfiles.put(member, @studio)
    assert {:error, :unauthorized} = CohostProfiles.remove(member)
    assert CohostProfiles.get() == nil
  end

  # ── Copy rule ────────────────────────────────────────────────────────────

  test "the page's copy names no show, person or brand beyond the neutral example" do
    source =
      File.read!(
        Path.expand("../../../lib/platform_web/live/admin_meeting_cohost_live.html.heex", __DIR__)
      )

    refute source =~ ~r/how[ _-]?to[ _-]?computer/i
    assert source =~ ~s(placeholder="e.g. Studio")
    assert AdminMeetingCohostLive.button_class() =~ "btn-outline"
  end

  # ── Contrast ─────────────────────────────────────────────────────────────

  # The page's two measured pairs: quiet text (`text-secondary`) on the page
  # ground, and the preview's text on its `base-200` fill. Every shipped
  # preset, light and dark. If a pair fails, the slot changes, never the floor.
  test "secondary on base-100 and base-content on base-200 clear 4.5:1 in every variant" do
    floor = ContrastPairs.aa_text()

    rows =
      for preset <- Presets.all(), mode <- ["light", "dark"] do
        v = Map.fetch!(preset.variants, mode)
        c = fn slot -> v.colors |> Map.fetch!(slot) |> W.hex() end

        {"#{preset.id} #{mode}", W.contrast(c.("--color-secondary"), c.("--color-base-100")),
         W.contrast(c.("--color-base-content"), c.("--color-base-200"))}
      end

    IO.puts(
      "\nCohost admin page contrast (WCAG 2.x):\n" <>
        "| Variant | secondary / base-100 | base-content / base-200 |\n" <>
        Enum.map_join(rows, "\n", fn {name, a, b} ->
          "| #{name} | #{:erlang.float_to_binary(a / 1, decimals: 2)} | " <>
            "#{:erlang.float_to_binary(b / 1, decimals: 2)} |"
        end)
    )

    assert length(rows) >= 2
    failures = for {name, a, b} <- rows, r <- [a, b], r < floor, do: {name, r}
    assert failures == []

    source =
      File.read!(
        Path.expand("../../../lib/platform_web/live/admin_meeting_cohost_live.html.heex", __DIR__)
      )

    # Anti-vacuity: the page paints exactly the slots measured above.
    for slot <- ~w(text-secondary bg-base-100 bg-base-200 text-base-content) do
      assert source =~ slot, "the page no longer paints #{slot}; update this test"
    end
  end
end
