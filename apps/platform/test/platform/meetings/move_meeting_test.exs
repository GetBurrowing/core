defmodule Platform.Meetings.MoveMeetingTest do
  @moduledoc """
  Pins `Meetings.can_move_meeting?/2`, `Meetings.move_targets_for_user/2`
  and `Meetings.move_meeting_for_user/3` (task 01a23c2b stage 2): a move
  between two projects of the same org keeps the slug, the chat space and
  the LiveKit room, re-homes the chat space's `metadata["project_id"]` and
  the linked Calendar event, bumps no SEQUENCE, sends no email, and tells
  BOTH project topics plus the meta-topic.

  Every refusal is paired, on the same fixture, with a caller or target
  that IS allowed, so a rule that refuses everything fails a named test.

  Users are seeded with `@example.com` addresses: a `@acme.test` address
  would make `Tenancy.derive_role_from_email/1` return `:admin`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Calendar.Event
  alias Platform.Chat
  alias Platform.Mail.Account
  alias Platform.Mail.Delivery
  alias Platform.Mail.Sender
  alias Platform.Meetings
  alias Platform.Meetings.GuestInvite
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.MeetingNotifier
  alias Platform.Repo
  alias Platform.Tasks.Project
  alias Platform.Tenancy.OrgMembership

  defmodule Quiet do
    @moduledoc "Inbox and notifications stand-in: only email is observed here."
    def emit(attrs), do: {:ok, attrs}
    def fan_out_to_user(_user_id, _payload, _opts \\ []), do: :ok
    def fan_out_to_humans(_ids, _payload, _opts \\ []), do: :ok
  end

  # ── Fixtures ──────────────────────────────────────────────────────────────

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "meeting_move_#{n}@example.com",
      name: "Meeting Move User #{n}",
      oidc_sub: "oidc-meeting-move-#{n}"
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
    name = "Meeting Move Project #{System.unique_integer([:positive])}"

    Repo.insert!(%Project{
      name: name,
      slug: name |> String.downcase() |> String.replace(" ", "-"),
      org_id: org_id
    })
  end

  defp meeting!(project, attrs) do
    name = "Move Meeting #{System.unique_integer([:positive])}"

    {:ok, meeting} =
      Meetings.create_meeting(Map.merge(%{project_id: project.id, name: name}, attrs))

    meeting
  end

  defp linked_event!(meeting, owner, project_id) do
    Repo.insert!(%Event{
      owner_id: owner.id,
      project_id: project_id,
      meeting_id: meeting.id,
      title: meeting.name,
      starts_at: ~U[2026-12-10 15:00:00.000000Z],
      ends_at: ~U[2026-12-10 15:30:00.000000Z],
      time_zone: "Etc/UTC",
      sequence: 3
    })
  end

  defp reload(%Meeting{id: id}), do: Repo.get!(Meeting, id)

  # `delete_meeting_for_user/2` only deletes cancelled or past meetings; the
  # row state is what matters here, so stamp it directly.
  defp soft_delete!(meeting) do
    Repo.update!(Ecto.Changeset.change(meeting, deleted_at: DateTime.utc_now()))
  end

  defp space_project_id(meeting), do: Chat.get_space(meeting.chat_space_id).metadata["project_id"]

  setup do
    org = Platform.TenancyFixtures.tenant_org_id("initech")
    other_org = Platform.TenancyFixtures.tenant_org_id("vandelay_ind")

    alpha = project!(org)
    beta = project!(org)
    creator = member!(user!(), org)

    %{
      org: org,
      other_org: other_org,
      alpha: alpha,
      beta: beta,
      creator: creator,
      meeting: meeting!(alpha, %{created_by_user_id: creator.id})
    }
  end

  # ── Happy path ────────────────────────────────────────────────────────────

  describe "move_meeting_for_user/3" do
    test "moves the meeting, its space metadata and linked event; keeps slug, space and room",
         ctx do
      event = linked_event!(ctx.meeting, ctx.creator, ctx.alpha.id)
      before = reload(ctx.meeting)
      assert space_project_id(before) == ctx.alpha.id

      assert {:ok, moved} = Meetings.move_meeting_for_user(before.id, ctx.beta.id, ctx.creator)

      after_move = reload(before)
      assert moved.project_id == ctx.beta.id
      assert after_move.project_id == ctx.beta.id
      assert after_move.slug == before.slug
      assert after_move.chat_space_id == before.chat_space_id
      assert after_move.livekit_room_name == before.livekit_room_name
      assert after_move.ical_sequence == before.ical_sequence
      assert space_project_id(after_move) == ctx.beta.id

      moved_event = Repo.get!(Event, event.id)
      assert moved_event.project_id == ctx.beta.id
      assert moved_event.sequence == 3
      assert moved_event.title == event.title
      assert moved_event.starts_at == event.starts_at
    end

    test "a live meeting moves and stays live", ctx do
      {:ok, live} = Meetings.start_meeting(ctx.meeting)
      assert live.status == "live"

      assert {:ok, moved} = Meetings.move_meeting_for_user(live.id, ctx.beta.id, ctx.creator)
      assert moved.status == "live"
      assert moved.livekit_room_name == live.livekit_room_name
    end

    test "moving back restores the project, the space metadata and the linked event", ctx do
      event = linked_event!(ctx.meeting, ctx.creator, ctx.alpha.id)

      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      assert {:ok, back} =
               Meetings.move_meeting_for_user(ctx.meeting.id, ctx.alpha.id, ctx.creator)

      assert back.project_id == ctx.alpha.id
      assert back.slug == ctx.meeting.slug
      assert space_project_id(back) == ctx.alpha.id
      assert Repo.get!(Event, event.id).project_id == ctx.alpha.id
    end

    test "a guest link minted before the move still resolves after it", ctx do
      expires_at = DateTime.utc_now() |> DateTime.to_unix() |> Kernel.+(3600)
      slug_token = GuestInvite.sign(ctx.meeting.slug, expires_at, "Guest One")

      id_token =
        GuestInvite.sign(ctx.meeting.slug, expires_at, "Guest Two", meeting_id: ctx.meeting.id)

      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      for token <- [slug_token, id_token] do
        assert {:ok, %{state: :in_meeting, meeting: resolved}} =
                 Meetings.resolve_guest_invite(ctx.meeting.slug, token)

        assert resolved.id == ctx.meeting.id
        assert resolved.project_id == ctx.beta.id
      end
    end
  end

  # ── Broadcasts ────────────────────────────────────────────────────────────

  describe "broadcasts" do
    test "a subscriber of the OLD project and one of the NEW project each hear :meeting_moved",
         ctx do
      parent = self()

      for {tag, project} <- [old: ctx.alpha, new: ctx.beta] do
        spawn_link(fn ->
          :ok = Meetings.subscribe_to_project_meetings(project.id)
          send(parent, {:subscribed, tag})

          receive do
            {:meeting_moved, _meeting, _info} = msg -> send(parent, {tag, msg})
          after
            2_000 -> send(parent, {tag, :nothing})
          end
        end)
      end

      assert_receive {:subscribed, :old}
      assert_receive {:subscribed, :new}

      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      creator_id = ctx.creator.id
      alpha_id = ctx.alpha.id
      beta_id = ctx.beta.id
      meeting_id = ctx.meeting.id

      for tag <- [:old, :new] do
        assert_receive {^tag,
                        {:meeting_moved, %Meeting{id: ^meeting_id, project_id: ^beta_id},
                         %{
                           from_project_id: ^alpha_id,
                           to_project_id: ^beta_id,
                           by_user_id: ^creator_id
                         }}}
      end
    end

    test "the meta-topic announces the target project", ctx do
      :ok = Meetings.subscribe_to_project_meetings_meta()
      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      beta_id = ctx.beta.id
      assert_receive {:project_meetings_topic_added, ^beta_id}
    end

    test "a refused move broadcasts nothing", ctx do
      :ok = Meetings.subscribe_to_project_meetings(ctx.alpha.id)
      plain = member!(user!(), ctx.org)

      assert {:error, :forbidden} =
               Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, plain)

      refute_receive {:meeting_moved, _, _}, 100
    end
  end

  # ── No email ──────────────────────────────────────────────────────────────

  describe "email" do
    setup do
      keys = [:meetings_enabled, :mail_enabled, :inbox_module, :notifications_module]
      prior = for key <- keys, into: %{}, do: {key, Application.fetch_env(:platform, key)}

      Application.put_env(:platform, :meetings_enabled, true)
      Application.put_env(:platform, :mail_enabled, true)
      Application.put_env(:platform, :inbox_module, Quiet)
      Application.put_env(:platform, :notifications_module, Quiet)

      on_exit(fn ->
        for {key, value} <- prior do
          case value do
            {:ok, v} -> Application.put_env(:platform, key, v)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)

      :ok
    end

    test "a move with the notifier running sends no mail to an invitee", ctx do
      account =
        Repo.insert!(%Account{
          org_id: ctx.org,
          name: "meetings-#{System.unique_integer([:positive])}",
          smtp_host: "smtp.example.com",
          smtp_port: 2525,
          smtp_tls: "none",
          internal_only: false
        })

      Repo.insert!(%Sender{
        account_id: account.id,
        key: "meetings",
        address: "meetings@example.com",
        display_name: "Example Org"
      })

      {:ok, scheduled} =
        Meetings.create_meeting(%{
          project_id: ctx.alpha.id,
          name: "Roadmap review",
          scheduled_start_at: ~U[2026-12-11 14:00:00.000000Z],
          scheduled_end_at: ~U[2026-12-11 14:30:00.000000Z],
          created_by_user_id: ctx.creator.id
        })

      invitee = member!(user!(), ctx.org)
      {:ok, _} = Meetings.invite_user(scheduled, invitee.id, inviter_user_id: ctx.creator.id)

      # Positive control: mail does go out on this rig (the invitation).
      before = Repo.aggregate(from(d in Delivery), :count)
      assert before >= 1

      notifier = start_supervised!({MeetingNotifier, []})

      assert {:ok, moved} =
               Meetings.move_meeting_for_user(scheduled.id, ctx.beta.id, ctx.creator)

      # The notifier has drained its mailbox (both topic copies included).
      _ = :sys.get_state(notifier)
      Process.sleep(50)
      _ = :sys.get_state(notifier)

      assert Repo.aggregate(from(d in Delivery), :count) == before
      assert moved.ical_sequence == scheduled.ical_sequence
      assert [%Invite{}] = Repo.all(from(i in Invite, where: i.meeting_id == ^scheduled.id))
    end
  end

  # ── Who may move ──────────────────────────────────────────────────────────

  describe "permission" do
    test "the creator, the host and an org admin may; a plain member may not", ctx do
      plain = member!(user!(), ctx.org)
      admin = member!(user!(), ctx.org, role: "admin")

      refute Meetings.can_move_meeting?(ctx.meeting, plain)
      assert Meetings.can_move_meeting?(ctx.meeting, ctx.creator)
      assert Meetings.can_move_meeting?(ctx.meeting, admin)

      assert {:error, :forbidden} =
               Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, plain)

      assert reload(ctx.meeting).project_id == ctx.alpha.id

      host = member!(user!(), ctx.org)

      {:ok, participant} =
        Chat.add_participant(ctx.meeting.chat_space_id, %{
          participant_type: "user",
          participant_id: host.id,
          joined_at: DateTime.utc_now()
        })

      Repo.update!(Ecto.Changeset.change(ctx.meeting, host_participant_id: participant.id))
      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, host)
      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.alpha.id, admin)
    end

    test "an external invitee is :forbidden even as the creator", ctx do
      external = member!(user!(), ctx.org, external: true)
      meeting = meeting!(ctx.alpha, %{created_by_user_id: external.id})

      %Invite{}
      |> Invite.changeset(%{meeting_id: meeting.id, display_name: "Ext", user_id: external.id})
      |> Repo.insert!()

      refute Meetings.can_move_meeting?(meeting, external)

      assert {:error, :forbidden} =
               Meetings.move_meeting_for_user(meeting.id, ctx.beta.id, external)

      assert reload(meeting).project_id == ctx.alpha.id
    end

    test "cancelled or deleted meetings cannot be moved", ctx do
      {:ok, cancelled} = Meetings.cancel_meeting(ctx.meeting, nil)
      refute Meetings.can_move_meeting?(cancelled, ctx.creator)

      assert {:error, :forbidden} =
               Meetings.move_meeting_for_user(cancelled.id, ctx.beta.id, ctx.creator)

      other = meeting!(ctx.alpha, %{created_by_user_id: ctx.creator.id})
      deleted = soft_delete!(other)
      refute Meetings.can_move_meeting?(deleted, ctx.creator)

      assert {:error, :not_found} =
               Meetings.move_meeting_for_user(deleted.id, ctx.beta.id, ctx.creator)
    end
  end

  # ── Targets ───────────────────────────────────────────────────────────────

  describe "targets" do
    test "same-org projects only, minus the current one; a cross-org project is :not_a_target",
         ctx do
      member!(ctx.creator, ctx.other_org)
      delta = project!(ctx.other_org)

      # The viewer CAN see Delta: only the same-org rule keeps it out.
      assert delta.id in Enum.map(Platform.Tasks.list_projects_for_user(ctx.creator), & &1.id)

      ids = ctx.meeting |> Meetings.move_targets_for_user(ctx.creator) |> Enum.map(& &1.id)
      assert ctx.beta.id in ids
      refute ctx.alpha.id in ids
      refute delta.id in ids

      assert {:error, :not_a_target} =
               Meetings.move_meeting_for_user(ctx.meeting.id, delta.id, ctx.creator)

      assert reload(ctx.meeting).project_id == ctx.alpha.id
    end

    # `projects.org_id` is NOT NULL, so a nil-org project cannot exist; what
    # remains of the rule is a meeting whose project does not resolve to an
    # org (no project, or a project id that names no row).
    test "a meeting whose project resolves to no org has no targets", ctx do
      assert Meetings.move_targets_for_user(%Meeting{project_id: nil}, ctx.creator) == []

      assert Meetings.move_targets_for_user(
               %Meeting{project_id: Ecto.UUID.generate()},
               ctx.creator
             ) == []

      # Paired: the same viewer on a real meeting does have targets.
      assert Meetings.move_targets_for_user(ctx.meeting, ctx.creator) != []
    end

    test "an archived target is refused", ctx do
      Repo.update!(Ecto.Changeset.change(ctx.beta, archived_at: DateTime.utc_now()))

      assert {:error, reason} =
               Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      assert reason in [:project_archived, :not_a_target]
      assert reload(ctx.meeting).project_id == ctx.alpha.id
    end
  end

  # ── Link and concurrency ──────────────────────────────────────────────────

  describe "link_taken and conflict" do
    test "the target already holding the slug is :link_taken; the slug never changes", ctx do
      clash = meeting!(ctx.beta, %{slug: ctx.meeting.slug, created_by_user_id: ctx.creator.id})
      assert clash.slug == ctx.meeting.slug

      assert {:error, :link_taken} =
               Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      after_refusal = reload(ctx.meeting)
      assert after_refusal.project_id == ctx.alpha.id
      assert after_refusal.slug == ctx.meeting.slug
    end

    test "a SOFT-DELETED same-slug meeting in the target still takes the link", ctx do
      clash = meeting!(ctx.beta, %{slug: ctx.meeting.slug, created_by_user_id: ctx.creator.id})
      soft_delete!(clash)
      refute is_nil(reload(clash).deleted_at)

      assert {:error, :link_taken} =
               Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      assert reload(ctx.meeting).project_id == ctx.alpha.id
    end

    test "a concurrent move that already changed the project is :conflict", ctx do
      gamma = project!(ctx.org)
      stale = reload(ctx.meeting)

      # Someone else's move lands between the load and the guarded UPDATE:
      # simulated by moving the row under a struct that still names Alpha.
      {1, _} =
        from(m in Meeting, where: m.id == ^stale.id)
        |> Repo.update_all(set: [project_id: gamma.id])

      assert {:error, :conflict} = Meetings.commit_move(stale, ctx.beta.id)
      assert reload(stale).project_id == gamma.id
      assert space_project_id(stale) == ctx.alpha.id
    end
  end
end
