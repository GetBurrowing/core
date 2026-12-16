defmodule Platform.Meetings.DmCallKindTest do
  @moduledoc """
  Pins the `dm_call` meeting kind (task 01a2391c stage 1, ADR 0067): the
  database shape, the changeset, and the exclusion of a DM call from every
  meeting surface.

  Every "absent" assertion has a positive control on the same fixture and the
  same function: a real meeting the same viewer DOES see. A listing that
  returns `[]` for everyone would otherwise pass every refute here.

  Users get `@example.com` addresses: a `@acme.test` address would make
  `Tenancy.derive_role_from_email/1` return `:admin` and bypass the filters.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.CompletionRun
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Repo
  alias Platform.Tasks.Project
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  # ── Fixtures ──────────────────────────────────────────────────────────────

  defp user!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "dm_call_kind_#{n}@example.com",
      name: name,
      oidc_sub: "oidc-dm-call-kind-#{n}"
    })
  end

  defp member!(user, org_id, opts \\ []) do
    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: org_id,
      role: Keyword.get(opts, :role, "member"),
      external: Keyword.get(opts, :external, false)
    })
    |> Repo.insert!()

    user
  end

  defp project!(org_id) do
    name = "DM Call Kind Project #{System.unique_integer([:positive])}"

    %Project{}
    |> Project.changeset(%{
      name: name,
      slug: name |> String.downcase() |> String.replace(" ", "-"),
      org_id: org_id
    })
    |> Repo.insert!()
  end

  defp meeting!(org_id, attrs \\ %{}) do
    project = project!(org_id)
    name = "Real Meeting #{System.unique_integer([:positive])}"

    {:ok, meeting} =
      Meetings.create_meeting(Map.merge(%{project_id: project.id, name: name}, attrs))

    meeting
  end

  defp dm!(a, b) do
    {:ok, space} = Chat.find_or_create_dm(a.id, "user", b.id)
    space
  end

  defp dm_call_attrs(space, caller, extra \\ %{}) do
    Map.merge(
      %{
        chat_space_id: space.id,
        name: "Call with someone",
        livekit_room_name: "meeting-#{Ecto.UUID.generate()}",
        status: "live",
        started_at: DateTime.utc_now(),
        started_by_user_id: caller.id
      },
      extra
    )
  end

  defp dm_call!(space, caller, extra \\ %{}) do
    %Meeting{}
    |> Meeting.dm_call_changeset(dm_call_attrs(space, caller, extra))
    |> Repo.insert!()
  end

  defp invite!(meeting, user) do
    %Invite{}
    |> Invite.changeset(%{meeting_id: meeting.id, display_name: "Invitee", user_id: user.id})
    |> Repo.insert!()
  end

  defp ids(user), do: user |> Meetings.list_meetings_for_user() |> Enum.map(& &1.id)

  setup do
    acme = Platform.TenancyFixtures.acme_org_id()
    org_a = Platform.TenancyFixtures.tenant_org_id("initech")

    alice = user!("Alice Caller") |> member!(acme)
    bob = user!("Bob Callee") |> member!(acme)
    space = dm!(alice, bob)
    call = dm_call!(space, alice)

    %{acme: acme, org_a: org_a, alice: alice, bob: bob, space: space, call: call}
  end

  # ── Database shape ────────────────────────────────────────────────────────

  describe "the meetings table" do
    test "refuses a kind meeting row with a NULL project_id", %{space: space} do
      id = Ecto.UUID.generate()

      changeset =
        Ecto.Changeset.change(%Meeting{}, %{
          kind: "meeting",
          project_id: nil,
          chat_space_id: space.id,
          slug: id,
          name: "No project",
          livekit_room_name: "meeting-#{id}"
        })

      assert_raise Ecto.ConstraintError, ~r/meetings_project_required_for_meeting/, fn ->
        Repo.insert(changeset)
      end
    end

    test "accepts a dm_call with a NULL project_id, slugged with its own id", %{call: call} do
      stored = Repo.get!(Meeting, call.id)
      assert stored.kind == "dm_call"
      assert stored.project_id == nil
      assert stored.slug == stored.id
    end

    test "refuses a dm_call that names a project", %{space: space, alice: alice, acme: acme} do
      project = project!(acme)
      id = Ecto.UUID.generate()

      changeset =
        Ecto.Changeset.change(%Meeting{}, %{
          kind: "dm_call",
          project_id: project.id,
          chat_space_id: space.id,
          slug: id,
          name: "Call",
          livekit_room_name: "meeting-#{id}",
          started_by_user_id: alice.id
        })

      assert_raise Ecto.ConstraintError, ~r/meetings_dm_call_has_no_project/, fn ->
        Repo.insert(changeset)
      end
    end

    test "refuses an unknown kind", %{space: space, acme: acme} do
      id = Ecto.UUID.generate()
      project = project!(acme)

      changeset =
        Ecto.Changeset.change(%Meeting{}, %{
          kind: "webinar",
          project_id: project.id,
          chat_space_id: space.id,
          slug: id,
          name: "Nope",
          livekit_room_name: "meeting-#{id}"
        })

      assert_raise Ecto.ConstraintError, ~r/meetings_kind_check/, fn -> Repo.insert(changeset) end
    end

    test "two live dm_calls on one space violate the partial unique index", ctx do
      assert {:error, changeset} =
               %Meeting{}
               |> Meeting.dm_call_changeset(dm_call_attrs(ctx.space, ctx.bob))
               |> Repo.insert()

      assert {"has already been taken", _} = changeset.errors[:chat_space_id]

      # Once the first call ends, the next one is allowed: the index is on
      # LIVE dm_calls only.
      {:ok, _ended} = Meetings.end_meeting(ctx.call)
      assert %Meeting{} = dm_call!(ctx.space, ctx.bob)
    end

    test "dm_call_changeset ignores a project_id, kind or slug in attrs", ctx do
      {:ok, _} = Meetings.end_meeting(ctx.call)
      project = project!(ctx.acme)

      changeset =
        Meeting.dm_call_changeset(
          %Meeting{},
          dm_call_attrs(ctx.space, ctx.alice, %{
            project_id: project.id,
            kind: "meeting",
            slug: "chosen"
          })
        )

      assert changeset.valid?
      call = Repo.insert!(changeset)
      assert call.project_id == nil
      assert call.kind == "dm_call"
      assert call.slug == call.id
    end

    test "changeset/2 still requires a project for a meeting", %{space: space} do
      changeset =
        Meeting.changeset(%Meeting{}, %{
          chat_space_id: space.id,
          slug: "x",
          name: "x",
          livekit_room_name: "meeting-x"
        })

      refute changeset.valid?
      assert {"can't be blank", _} = changeset.errors[:project_id]
    end
  end

  # ── Listings ──────────────────────────────────────────────────────────────

  describe "list_meetings_for_user/1 never lists a dm_call" do
    test "for a root admin", ctx do
      admin = user!("Root Admin") |> member!(ctx.acme, role: "admin")
      assert Tenancy.root_admin?(admin)
      real = meeting!(ctx.org_a)

      listed = ids(admin)
      assert real.id in listed, "positive control: the admin bypass lists other orgs"
      refute ctx.call.id in listed
    end

    test "for an internal member, the caller and the callee included", ctx do
      real = meeting!(ctx.acme)

      for viewer <- [ctx.alice, ctx.bob] do
        listed = ids(viewer)
        assert real.id in listed, "positive control: their org's meeting is listed"
        refute ctx.call.id in listed
      end
    end

    test "for an external user holding an invite to it", ctx do
      external = user!("External Guest") |> member!(ctx.org_a, external: true)
      assert Tenancy.external_user?(external)
      real = meeting!(ctx.org_a)
      invite!(real, external)
      invite!(ctx.call, external)

      listed = ids(external)
      assert real.id in listed, "positive control: the invited meeting is listed"
      refute ctx.call.id in listed
    end
  end

  describe "list_meetings_in_range_for_user/4 never lists a dm_call" do
    test "even one carrying an intended time inside the window", ctx do
      admin = user!("Root Admin") |> member!(ctx.acme, role: "admin")
      from = ~U[2032-04-01 00:00:00Z]
      to = DateTime.add(from, 7 * 24 * 3600, :second)
      start = DateTime.add(from, 3600, :second)

      # A real dm_call never has an intended time; one is forced onto the row
      # so only the kind predicate can keep it out of the window.
      from(m in Meeting, where: m.id == ^ctx.call.id)
      |> Repo.update_all(
        set: [scheduled_start_at: start, scheduled_end_at: DateTime.add(start, 1800, :second)]
      )

      real =
        meeting!(ctx.acme, %{
          scheduled_start_at: start,
          scheduled_end_at: DateTime.add(start, 1800, :second)
        })

      listed = admin |> Meetings.list_meetings_in_range_for_user(from, to) |> Enum.map(& &1.id)
      assert real.id in listed, "positive control: the window holds the real meeting"
      refute ctx.call.id in listed

      unscoped = from |> Meetings.list_meetings_in_range(to) |> Enum.map(& &1.id)
      assert real.id in unscoped
      refute ctx.call.id in unscoped
    end
  end

  describe "fetch_meeting_for_user/2 (the /meetings/<slug> route)" do
    test "answers not_found for a dm_call's slug and id, for an admin and a member", ctx do
      admin = user!("Root Admin") |> member!(ctx.acme, role: "admin")
      real = meeting!(ctx.acme)

      for viewer <- [admin, ctx.alice] do
        assert {:ok, %Meeting{id: id}} = Meetings.fetch_meeting_for_user(viewer, real.slug)
        assert id == real.id, "positive control"
        assert {:error, :not_found} = Meetings.fetch_meeting_for_user(viewer, ctx.call.slug)
        assert {:error, :not_found} = Meetings.fetch_meeting_for_user(viewer, ctx.call.id)
      end
    end
  end

  # ── Space bridges ─────────────────────────────────────────────────────────

  describe "the DM space while a dm_call is live" do
    test "get_live_meeting_for_space/1 is nil; get_live_dm_call_for_space/1 finds it", ctx do
      assert Meetings.get_live_meeting_for_space(ctx.space.id) == nil
      assert %Meeting{id: id} = Meetings.get_live_dm_call_for_space(ctx.space.id)
      assert id == ctx.call.id

      real = meeting!(ctx.acme)
      {:ok, _} = Meetings.start_meeting(real)
      assert %Meeting{id: real_id} = Meetings.get_live_meeting_for_space(real.chat_space_id)
      assert real_id == real.id, "positive control: a real live meeting is found"
      assert Meetings.get_live_dm_call_for_space(real.chat_space_id) == nil
    end

    test "meeting_id_for_space/2 is nil, so a DM transcript keeps meeting_id nil", ctx do
      assert Meetings.meeting_id_for_space(ctx.space.id) == nil
      assert Meetings.meeting_id_for_space(ctx.space.id, DateTime.utc_now()) == nil

      real = meeting!(ctx.acme)
      {:ok, _} = Meetings.start_meeting(real)
      assert Meetings.meeting_id_for_space(real.chat_space_id) == real.id, "positive control"
    end
  end

  # ── The one visibility clause ─────────────────────────────────────────────

  describe "get_meeting_for_user/2 (the native app's by-id read)" do
    test "finds a dm_call for each member of its DM", ctx do
      for member <- [ctx.alice, ctx.bob] do
        assert {:ok, %Meeting{id: id}} = Meetings.get_meeting_for_user(member, ctx.call.id)
        assert id == ctx.call.id
      end
    end

    test "is not_found for a non-member in the same org, and for a root admin", ctx do
      carol = user!("Carol Outsider") |> member!(ctx.acme)
      admin = user!("Root Admin") |> member!(ctx.acme, role: "admin")
      real = meeting!(ctx.acme)

      for viewer <- [carol, admin] do
        assert {:ok, _} = Meetings.get_meeting_for_user(viewer, real.id), "positive control"
        assert {:error, :not_found} = Meetings.get_meeting_for_user(viewer, ctx.call.id)
      end
    end

    test "is not_found once the dm_call is soft-deleted", ctx do
      from(m in Meeting, where: m.id == ^ctx.call.id)
      |> Repo.update_all(set: [deleted_at: DateTime.utc_now()])

      assert {:error, :not_found} = Meetings.get_meeting_for_user(ctx.alice, ctx.call.id)
    end
  end

  # ── Lifecycle: no project topic, no completion ────────────────────────────

  describe "end_meeting/1 on a dm_call" do
    test "broadcasts nothing on a project topic and opens no completion run", ctx do
      # A dm_call has no project; `project_meetings_topic(nil)` is the topic a
      # broadcast keyed on its project_id would land on.
      Phoenix.PubSub.subscribe(Platform.PubSub, Meetings.project_meetings_topic(nil))

      assert {:ok, ended} = Meetings.end_meeting(ctx.call)
      assert ended.status == "ended"
      refute_receive {:meeting_ended, _}, 100

      assert Repo.aggregate(from(r in CompletionRun, where: r.meeting_id == ^ctx.call.id), :count) ==
               0

      # Completion's own entry points refuse it too.
      assert {:error, :meeting_not_ended} = Platform.Meetings.Completion.resume(ctx.call.id)
      assert :ok = Platform.Meetings.Completion.capture_finished_for_space(ctx.space.id)

      assert Repo.aggregate(from(r in CompletionRun, where: r.meeting_id == ^ctx.call.id), :count) ==
               0
    end

    test "positive control: a real meeting's end does broadcast on its project topic", ctx do
      real = meeting!(ctx.acme)
      {:ok, live} = Meetings.start_meeting(real)
      Meetings.subscribe_to_project_meetings(real.project_id)

      assert {:ok, _} = Meetings.end_meeting(live)
      assert_receive {:meeting_ended, %Meeting{id: id}}, 1_000
      assert id == real.id
    end
  end

  # ── Project move ──────────────────────────────────────────────────────────

  describe "the project move never touches a dm_call" do
    test "move_meeting_for_user/3, can_move_meeting?/2 and commit_move/2 all refuse", ctx do
      admin = user!("Root Admin") |> member!(ctx.acme, role: "admin")
      target = project!(ctx.acme)

      refute Meetings.can_move_meeting?(ctx.call, admin)
      assert Meetings.move_targets_for_user(ctx.call, admin) == []

      assert {:error, :not_found} =
               Meetings.move_meeting_for_user(ctx.call.id, target.id, admin)

      assert {:error, :not_found} = Meetings.commit_move(ctx.call, target.id)

      stored = Repo.get!(Meeting, ctx.call.id)
      assert stored.project_id == nil
      assert stored.kind == "dm_call"
    end

    test "positive control: a real meeting does move", ctx do
      admin = user!("Root Admin") |> member!(ctx.acme, role: "admin")
      real = meeting!(ctx.acme)
      target_id = project!(ctx.acme).id

      assert Meetings.can_move_meeting?(real, admin)

      assert {:ok, %{meeting: %Meeting{project_id: ^target_id}}} =
               Meetings.commit_move(real, target_id)
    end
  end
end
