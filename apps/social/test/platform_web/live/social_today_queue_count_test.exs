defmodule PlatformWeb.SocialTodayQueueCountTest do
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.SocialFixtures
  import Platform.SocialStudioFixtures

  alias Platform.{Repo, Social}

  defp open(conn, user, query) do
    conn = Plug.Test.init_test_session(conn, current_user_id: user.id)
    {:ok, parent, _} = live(conn, "/m/social" <> query)
    {parent, find_live_child(parent, "ext-page-social")}
  end

  defp legacy!(org_id, account, status, n) do
    for _ <- 1..n//1 do
      {:ok, post} = Social.create_post(org_id, account, %{body: "Legacy #{unique()}"})
      assert post.flow == "legacy"
      Repo.update!(Ecto.Changeset.change(post, status: status))
    end
  end

  defp brand!(org_id, name) do
    {:ok, profile} = Social.create_profile(org_id, %{name: name})

    {:ok, account} =
      Social.create_account(org_id, profile, %{platform: "x", handle: "@#{unique()}"})

    {profile, account}
  end

  defp row(profile_id), do: "[data-role='today-queue-waiting'][data-profile-id='#{profile_id}']"
  @rows "[data-role='today-queue-waiting']"
  @heading "h2"

  test "approval-only shows the count and a Queue link that opens on that brand", %{conn: conn} do
    w = studio_world!()
    legacy!(w.org_id, w.tiktok, "needs_approval", 5)
    {_parent, view} = open(conn, w.approver, "?profile=#{w.profile.id}")

    assert has_element?(view, row(w.profile.id), "5 waiting for approval")
    refute has_element?(view, row(w.profile.id), "quality review")
    refute has_element?(view, row(w.profile.id), "need you")
    refute has_element?(view, row(w.profile.id), "waiting on you")
    assert has_element?(view, "h2", "Prepare and review (0)")

    href = "/m/social?profile=#{w.profile.id}&tab=queue"
    assert has_element?(view, "#{row(w.profile.id)} a[href='#{href}']", "Open Queue")

    {_p2, queue} = open(conn, w.approver, "?profile=#{w.profile.id}&tab=queue")
    assert has_element?(queue, "[data-role='social-tab-body'][data-tab='queue']")
  end

  test "the separator wraps with the Open Queue link, never alone at a line start", %{conn: conn} do
    w = studio_world!()
    legacy!(w.org_id, w.tiktok, "quality_review", 9)
    legacy!(w.org_id, w.tiktok, "needs_approval", 5)
    {_parent, view} = open(conn, w.approver, "?profile=#{w.profile.id}")

    href = "/m/social?profile=#{w.profile.id}&tab=queue"
    link = "#{row(w.profile.id)} [data-role='today-queue-open']"
    assert has_element?(view, "#{link}.whitespace-nowrap", "·")
    assert has_element?(view, "#{link}.whitespace-nowrap a[href='#{href}']", "Open Queue")
    refute has_element?(view, "#{row(w.profile.id)} > a")
  end

  test "quality-review-only never mentions approval; mixed shows both separated", %{conn: conn} do
    w = studio_world!()
    legacy!(w.org_id, w.tiktok, "quality_review", 9)
    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")

    assert has_element?(view, row(w.profile.id), "9 waiting for quality review")
    refute has_element?(view, row(w.profile.id), "approval")

    legacy!(w.org_id, w.x, "needs_approval", 5)
    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")

    assert has_element?(
             view,
             row(w.profile.id),
             "9 waiting for quality review · 5 waiting for approval"
           )
  end

  test "All brands lists each authorized brand with waiting posts and never an unseen one",
       %{conn: conn} do
    w = studio_world!()
    {second, second_account} = brand!(w.org_id, "Second brand")
    {_quiet, _} = brand!(w.org_id, "Quiet brand")
    {hidden, hidden_account} = brand!(w.other_org_id, "Hidden brand")

    legacy!(w.org_id, w.tiktok, "needs_approval", 2)
    legacy!(w.org_id, second_account, "quality_review", 3)
    legacy!(w.other_org_id, hidden_account, "needs_approval", 7)

    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")

    view
    |> Phoenix.LiveViewTest.form("#social-profile-switcher", %{profile_id: "all"})
    |> render_change()

    assert has_element?(view, row(w.profile.id), w.profile.name)
    assert has_element?(view, row(w.profile.id), "2 waiting for approval")
    assert has_element?(view, row(second.id), "Second brand")
    assert has_element?(view, row(second.id), "3 waiting for quality review")
    refute has_element?(view, row(second.id), "approval")
    refute has_element?(view, row(hidden.id))
    refute render(view) =~ "Hidden brand"

    assert view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(@rows) |> Enum.count() ==
             2
  end

  test "zero shows no row", %{conn: conn} do
    w = studio_world!()
    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")
    refute has_element?(view, @rows)
    assert has_element?(view, @heading, "Prepare and review (0)")
    assert render(view) =~ "Nothing to prepare or review yet."
  end

  test "the empty line is not shown while Queue posts are waiting", %{conn: conn} do
    w = studio_world!()
    legacy!(w.org_id, w.tiktok, "needs_approval", 3)
    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")

    assert has_element?(view, row(w.profile.id), "3 waiting for approval")
    refute render(view) =~ "Nothing to prepare or review yet."
  end

  test "Studio count is unchanged by legacy posts", %{conn: conn} do
    w = studio_world!()
    studio_post!(w, w.tiktok, "needs_approval", %{body: "Studio pending"})
    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")
    before = view |> element("h2", "Prepare and review") |> render()
    assert before =~ "Prepare and review (1)"

    legacy!(w.org_id, w.x, "needs_approval", 4)
    legacy!(w.org_id, w.x, "quality_review", 2)
    {_p, view} = open(conn, w.approver, "?profile=#{w.profile.id}")
    assert has_element?(view, "h2", "Prepare and review (1)")

    assert has_element?(
             view,
             row(w.profile.id),
             "2 waiting for quality review · 4 waiting for approval"
           )
  end
end
