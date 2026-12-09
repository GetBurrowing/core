defmodule Platform.Meetings.MeetingSlugTest do
  @moduledoc """
  A new meeting's URL slug is its own id (task 01a23daf stage 1).

  `Meetings.create_meeting/1` used to slugify the name and append `-2`,
  `-3`, ... after a check-then-insert read of `get_meeting_by_slug/2`. The
  slug is now the bare meeting id, minted inside the insert transaction:
  unique across projects by construction, untouched by a rename, and
  independent of whatever the meeting is called. The explicit `:slug` attr
  survives only to build legacy-shape fixtures.

  async: false: test (c) runs concurrent creates, which needs DataCase's
  shared sandbox mode.
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.Meetings
  alias Platform.Meetings.GuestInvite
  alias Platform.Mobile.AppEntities
  alias Platform.Tenancy.OrgMembership

  defp project! do
    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Meeting Slug Project #{System.unique_integer([:positive])}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    project
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        name: "Slug Member #{n}",
        email: "meeting-slug-#{n}@example.com",
        oidc_sub: "meeting-slug-#{n}"
      })
      |> Repo.insert!()

    Repo.insert!(%OrgMembership{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })

    user
  end

  defp window do
    start =
      DateTime.utc_now()
      |> DateTime.truncate(:second)
      |> DateTime.add(2 * 86_400, :second)

    {start, DateTime.add(start, 1800, :second)}
  end

  describe "create_meeting/1 without an explicit slug" do
    # (a)
    test "the slug is the meeting's own id" do
      project = project!()

      assert {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: "Kickoff"})

      assert meeting.slug == meeting.id
      refute meeting.slug =~ "kickoff"
    end

    # (b)
    test "two same-named meetings in one project both succeed with distinct id slugs" do
      project = project!()

      assert {:ok, m1} = Meetings.create_meeting(%{project_id: project.id, name: "Standup"})
      assert {:ok, m2} = Meetings.create_meeting(%{project_id: project.id, name: "Standup"})

      assert m1.slug == m1.id
      assert m2.slug == m2.id
      assert m1.slug != m2.slug
    end

    # (c)
    test "concurrent same-named creates in one project all succeed" do
      # A SMOKE test, not the guard. Five racing creates did not reliably
      # collide even under the old check-then-insert dedupe, so a green run
      # here proves little on its own. The deterministic guard is test (a)
      # (the slug is the id, so no two rows can pick the same candidate)
      # together with `create_meeting/1` doing no pre-insert slug read at all.
      # `async: false` puts DataCase's sandbox in shared mode, so the
      # `Task.async_stream` workers share this test's connection owner.
      project = project!()

      results =
        1..5
        |> Task.async_stream(
          fn _ -> Meetings.create_meeting(%{project_id: project.id, name: "Standup"}) end,
          max_concurrency: 5,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)

      meetings = Enum.map(results, fn {:ok, meeting} -> meeting end)
      assert Enum.all?(meetings, &(&1.slug == &1.id))
      assert meetings |> Enum.map(& &1.slug) |> Enum.uniq() |> length() == 5
    end

    # (d)
    test "meetings named after reserved or routed words get id slugs and working guest links" do
      project = project!()
      expires_at = DateTime.utc_now() |> DateTime.to_unix() |> Kernel.+(3600)

      for name <- ["G", "g", "Meetings"] do
        assert {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: name})
        assert meeting.slug == meeting.id

        token = GuestInvite.sign(meeting.slug, expires_at, nil, meeting_id: meeting.id)

        assert {:ok, %{state: :name_entry, meeting: resolved}} =
                 Meetings.resolve_guest_invite(meeting.id, token)

        assert resolved.id == meeting.id
      end
    end

    # (e)
    test "renaming a new meeting leaves its slug equal to its id" do
      host = member!()
      project = project!()
      {start, finish} = window()

      {:ok, meeting} =
        Meetings.create_meeting(%{
          project_id: project.id,
          name: "Planning",
          scheduled_start_at: start,
          scheduled_end_at: finish,
          created_by_user_id: host.id
        })

      assert {:ok, %{meeting: renamed}} =
               Meetings.update_meeting_for_user(meeting.id, %{name: "Planning v2 Q4"}, host)

      assert renamed.name == "Planning v2 Q4"
      assert renamed.slug == meeting.id
      assert Repo.reload!(meeting).slug == meeting.id
    end
  end

  describe "create_meeting/1 with an explicit slug (fixtures only)" do
    # (f)
    test "an explicit slug is still honoured, and a reserved one is still refused" do
      project = project!()

      assert {:ok, legacy} =
               Meetings.create_meeting(%{project_id: project.id, name: "Retro", slug: "retro"})

      assert legacy.slug == "retro"

      assert {:error, %Ecto.Changeset{} = changeset} =
               Meetings.create_meeting(%{project_id: project.id, name: "G", slug: "g"})

      assert {"is reserved", _} = changeset.errors[:slug]
    end
  end

  describe "AppEntities.meeting_json/1" do
    # (g)
    test "the path of a meeting from the app API is /meetings/<id>" do
      user = member!()
      project = project!()

      assert {:ok, meeting} = AppEntities.create_meeting(user, project_id: project.id)

      json = AppEntities.meeting_json(meeting)
      assert json.slug == meeting.id
      assert json.path == "/meetings/#{meeting.id}"
    end
  end

  # Task 01a23daf stage 3 widened `/meetings/<segment>` to fall back to the
  # meeting id. The guest ingress is deliberately NOT widened: a token for a
  # legacy name-slug meeting resolves at its own slug and its short code, and
  # the slug tamper guard still refuses the same token under the meeting id.
  describe "guest links for a legacy name-slug meeting" do
    test "resolve at /<slug>/<token> and /g/<code>, and are refused at /<id>/<token>" do
      project = project!()

      {:ok, legacy} =
        Meetings.create_meeting(%{project_id: project.id, name: "Quick Sync", slug: "quick-sync"})

      refute legacy.slug == legacy.id

      assert {:ok, %{token: token, invite: invite}} =
               Meetings.invite_guest(legacy, %{display_name: "Legacy Guest"})

      assert {:ok, %{meeting: by_slug}} = Meetings.resolve_guest_invite(legacy.slug, token)
      assert by_slug.id == legacy.id

      assert {:ok, %{meeting: by_code}} = Meetings.resolve_guest_short_code(invite.short_code)
      assert by_code.id == legacy.id

      assert {:error, :invalid} = Meetings.resolve_guest_invite(legacy.id, token)
    end
  end
end
