defmodule Platform.Meetings.Synthesis.PassTest do
  use Platform.DataCase, async: false
  import Ecto.Query
  import Platform.TenancyFixtures
  alias Platform.{Repo, Meetings, Tasks}

  alias Platform.Meetings.{
    Completion,
    CompletionRun,
    MeetingBriefings,
    Participant,
    Room,
    SynthesisFindings,
    Transcript
  }

  alias Platform.Meetings.Synthesis
  alias Platform.Meetings.Synthesis.Parser

  defmodule Provider do
    def chat(credentials, [%{content: content}], opts) do
      send(Application.fetch_env!(:platform, :synthesis_test_pid), {:provider, content, opts})

      send(
        Application.fetch_env!(:platform, :synthesis_test_pid),
        {:provider_credentials, credentials}
      )

      if Application.get_env(:platform, :synthesis_test_mode) == :raise, do: raise("stub failure")

      payload = Jason.decode!(content)

      summaries =
        payload["sources"]
        |> Enum.filter(&String.starts_with?(&1["ref"], "meeting_briefing:"))

      refs = Enum.map(summaries, & &1["ref"])

      refs =
        case Application.get_env(:platform, :synthesis_test_mode) do
          :unknown -> ["meeting_briefing:unknown" | refs]
          :one_side -> Enum.take(refs, 1)
          :unrelated -> Enum.reject(refs, &(&1 == "meeting_briefing:" <> payload["meeting_id"]))
          _ -> refs
        end

      cites = Enum.map_join(refs, "", &"<cite ref=\"#{&1}\"/>")

      kind =
        if Application.get_env(:platform, :synthesis_test_mode) == :unrelated,
          do: "depends_on",
          else: "conflicts_with"

      {:ok,
       %{
         content:
           "<meeting-finding kind=\"#{kind}\" confidence=\"high\">Friday conflicts with Monday.#{cites}</meeting-finding>"
       }}
    end
  end

  setup do
    keys = [
      :meetings_summary,
      :meeting_synthesis_provider,
      :synthesis_test_pid,
      :synthesis_test_mode
    ]

    old = Map.new(keys, &{&1, Application.fetch_env(:platform, &1)})

    on_exit(fn ->
      Enum.each(old, fn {k, v} ->
        case v do
          {:ok, value} -> Application.put_env(:platform, k, value)
          :error -> Application.delete_env(:platform, k)
        end
      end)
    end)

    Application.put_env(:platform, :meetings_summary, %{provider: :openai})
    Application.put_env(:platform, :meeting_synthesis_provider, Provider)
    Application.put_env(:platform, :synthesis_test_pid, self())
    Application.delete_env(:platform, :synthesis_test_mode)
    Platform.Orchestration.PromptTemplates.seed_defaults()
    n = System.unique_integer([:positive])

    u =
      Repo.insert!(%Platform.Accounts.User{
        email: "synthpass-#{n}@example.com",
        name: "Reader",
        oidc_sub: "synthpass-#{n}"
      })

    Repo.insert!(
      Platform.Tenancy.OrgMembership.changeset(%Platform.Tenancy.OrgMembership{}, %{
        user_id: u.id,
        org_id: acme_org_id(),
        role: "member"
      })
    )

    {:ok, project} = Tasks.create_project(%{name: "Synthesis pass #{n}", org_id: acme_org_id()})
    a = meeting!(project, u, "Release Friday")
    b = meeting!(project, u, "Release Monday")
    %{a: a, b: b, user: u}
  end

  defp meeting!(project, u, title) do
    now = DateTime.utc_now()
    {:ok, m} = Meetings.create_meeting(%{project_id: project.id, name: title})

    m =
      Repo.update!(
        Ecto.Changeset.change(m,
          status: "ended",
          started_at: DateTime.add(now, -600),
          ended_at: DateTime.add(now, -10)
        )
      )

    room =
      Repo.insert!(
        Room.changeset(%Room{}, %{space_id: m.chat_space_id, livekit_room_name: "synth-#{m.id}"})
      )

    Repo.insert!(
      Participant.changeset(%Participant{}, %{
        room_id: room.id,
        user_id: u.id,
        display_name: u.name,
        joined_at: DateTime.add(now, -500)
      })
    )

    {:ok, _} =
      Platform.Chat.add_participant(m.chat_space_id, %{
        participant_type: "user",
        participant_id: u.id,
        display_name: u.name,
        joined_at: now
      })

    t =
      Repo.insert!(%Transcript{
        space_id: m.chat_space_id,
        meeting_id: m.id,
        room_id: m.livekit_room_name,
        started_at: DateTime.add(now, -500),
        status: "complete",
        summary: title,
        segments: [%{"id" => Ecto.UUID.generate(), "text" => title, "start_time" => 1}]
      })

    Repo.update!(Ecto.Changeset.change(t, summary_input_hash: Transcript.summary_fingerprint(t)))
    {:ok, snap, _} = Completion.snapshot(m)

    r = %CompletionRun{
      meeting_id: m.id,
      transcript_id: t.id,
      capture_finished_at: now,
      status: "filed",
      snapshot: snap
    }

    hash = Completion.snapshot_hash(r, snap)

    r =
      Repo.insert!(%{
        r
        | snapshot_hash: hash,
          synthesis: %{"snapshot_hash" => hash, "status" => "pending"}
      })

    {:ok, _, _} = MeetingBriefings.build(m)
    {m, r}
  end

  test "conflicting meetings persist one grounded finding and intersect recipients", %{
    a: {a, r},
    user: u
  } do
    assert {:ok, [_]} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    assert [f] = SynthesisFindings.list_for_meeting(a.id)
    assert f.kind == "conflicts_with"
    assert length(f.citations) == 2
    assert f.recipient_user_ids == [u.id]
    assert Repo.get!(CompletionRun, r.id).synthesis["status"] == "complete"
    assert_receive {:provider, content, opts}
    refute Keyword.has_key?(opts, :tools)
    refute String.contains?(content, "reader_ids")
    assert {:error, :stale_or_claimed} = Synthesis.run(a.id, r.id, r.snapshot_hash)
  end

  test "stage 4: the pass places its finding in both named briefings and files no task", %{
    a: {a, r},
    b: {b, _},
    user: u
  } do
    count_tasks = fn -> Repo.aggregate(Platform.Tasks.Task, :count) end
    meeting_tasks = fn m -> Repo.aggregate(Meetings.meeting_tasks_query(m), :count) end
    before = {count_tasks.(), meeting_tasks.(a), meeting_tasks.(b)}

    assert {:ok, [f]} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    assert Enum.sort(f.meeting_ids) == Enum.sort([a.id, b.id])
    {key, _} = SynthesisFindings.item(f)

    for m <- [a, b] do
      briefing = MeetingBriefings.get_for_attendee(m.id, u.id)
      assert %{"kind" => "finding"} = briefing.items[key]
      view = MeetingBriefings.view(briefing, Platform.Access.Scope.for_user(u))
      assert Enum.any?(view.open, &(&1.key == key))
    end

    assert {count_tasks.(), meeting_tasks.(a), meeting_tasks.(b)} == before
  end

  for mode <- [:unknown, :one_side, :unrelated] do
    test "drops #{mode} output", %{a: {a, r}} do
      Application.put_env(:platform, :synthesis_test_mode, unquote(mode))
      assert {:ok, []} = Synthesis.run(a.id, r.id, r.snapshot_hash)
      assert SynthesisFindings.list_for_meeting(a.id) == []
      assert Repo.get!(CompletionRun, r.id).synthesis["status"] == "complete"
    end
  end

  test "provider none skips and releases delivery", %{a: {a, r}, user: u} do
    Application.put_env(:platform, :meetings_summary, %{provider: :none})
    assert "synthesis" in MeetingBriefings.readiness(a).missing
    assert {:ok, :pending} = MeetingBriefings.deliver(a)
    briefing = MeetingBriefings.get_for_attendee(a.id, u.id)
    refute Platform.Inbox.active_source_row?(u.id, "meeting_briefing", briefing.id)
    assert {:ok, :skipped} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    refute_receive {:provider, _, _}
    assert MeetingBriefings.readiness(a).ready?
    assert {:ok, %{created: _}} = MeetingBriefings.deliver(a)
    assert SynthesisFindings.list_for_meeting(a.id) == []
    assert Platform.Inbox.active_source_row?(u.id, "meeting_briefing", briefing.id)
  end

  test "raising provider marks complete and delivers", %{a: {a, r}, user: u} do
    Application.put_env(:platform, :synthesis_test_mode, :raise)
    refute MeetingBriefings.readiness(a).ready?
    assert {:error, :synthesis_failed} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    assert Repo.get!(CompletionRun, r.id).synthesis["status"] == "complete"
    assert MeetingBriefings.readiness(a).ready?
    assert {:ok, %{created: _}} = MeetingBriefings.deliver(a)
    briefing = MeetingBriefings.get_for_attendee(a.id, u.id)
    assert Platform.Inbox.active_source_row?(u.id, "meeting_briefing", briefing.id)
  end

  test "resolution metric counts judged findings once and distinguishes no data", %{a: {a, r}} do
    metric = Platform.Experiments.Metrics.MeetingSynthesisResolutionRate

    {:ok, experiment} =
      Platform.Experiments.create_experiment(%{
        slug: "meeting-metric-#{System.unique_integer([:positive])}",
        name: "Meeting metric",
        status: "draft"
      })

    Repo.insert!(%Platform.Experiments.Assignment{
      experiment_id: experiment.id,
      subject_type: "meeting",
      subject_id: a.id,
      variant_slug: "control",
      assigned_at: DateTime.utc_now()
    })

    assert :insufficient_data = metric.compute(experiment.id, "control")
    assert {:ok, [f]} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    assert :insufficient_data = metric.compute(experiment.id, "control")
    Repo.update!(Ecto.Changeset.change(f, receipt: %{"verb" => "confirmed"}))
    assert {:ok, %{value: 1.0, n: 1, unit: :ratio}} = metric.compute(experiment.id, "control")
    f = Repo.get!(Platform.Meetings.SynthesisFinding, f.id)
    Repo.update!(Ecto.Changeset.change(f, receipt: %{"verb" => "dismissed"}))
    assert {:ok, %{value: 0.0, n: 1}} = metric.compute(experiment.id, "control")
  end

  test "project-scoped experiment chooses a sticky meeting model", %{a: {a, r}} do
    {:ok, experiment} =
      Platform.Experiments.create_experiment(%{
        slug: "meeting-arm-#{System.unique_integer([:positive])}",
        name: "Meeting model",
        project_id: a.project_id,
        surface_key: "meetings.brief_synthesis",
        surface_target: "meetings.brief_synthesis"
      })

    {:ok, _} =
      Platform.Experiments.add_variant(experiment, %{
        slug: "treatment",
        weight: 1,
        payload: %{"provider" => "openai", "model" => "scoped-model"}
      })

    {:ok, running} = Platform.Experiments.start(experiment, root_admin!())

    Repo.update_all(
      from(v in Platform.Experiments.Variant,
        where: v.experiment_id == ^running.id and v.slug == "control"
      ),
      set: [weight: 0]
    )

    assert {:ok, [_]} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    assert_receive {:provider, _, opts}
    assert opts[:model] == "scoped-model"

    assert [%{subject_type: "meeting", subject_id: id}] =
             Repo.all(
               from(x in Platform.Experiments.Assignment, where: x.experiment_id == ^running.id)
             )

    assert id == a.id
  end

  test "org-promoted default reaches the native provider and bounds context around its origin", %{
    b: {a, r}
  } do
    Repo.insert!(
      Platform.Experiments.SurfaceDefault.changeset(%Platform.Experiments.SurfaceDefault{}, %{
        surface_key: "meetings.brief_synthesis",
        surface_target: "meetings.brief_synthesis",
        org_id: acme_org_id(),
        seq: 1,
        kind: "promote",
        payload: %{"provider" => "openai", "model" => "org-default-model", "max_sources" => 1}
      })
    )

    assert {:ok, []} = Synthesis.run(a.id, r.id, r.snapshot_hash)
    assert_receive {:provider, content, opts}
    assert opts[:model] == "org-default-model"
    assert [%{"meeting_ids" => [id]}] = Jason.decode!(content)["sources"]
    assert id == a.id
  end

  test "a conflict can have an independent task side, but two citations from one meeting are one side" do
    a = Ecto.UUID.generate()
    task_id = Ecto.UUID.generate()
    summary = %{ref: {:meeting_briefing, a}, text: "Release Friday", meeting_ids: [a]}
    task = %{ref: {:task, task_id}, text: "Release Monday", meeting_ids: []}

    text =
      "<meeting-finding kind=\"conflicts_with\" confidence=\"high\" meetings=\"#{a}\">The release dates conflict.<cite ref=\"meeting_briefing:#{a}\"/><cite ref=\"task:#{task_id}\"/></meeting-finding>"

    assert [_] = Parser.parse(text, [summary, task])
    assert [] = Parser.parse(text, [summary, %{task | meeting_ids: [a]}])
  end

  test "parser requires named sides and minimum confidence" do
    a = Ecto.UUID.generate()
    b = Ecto.UUID.generate()
    s = %{ref: {:meeting_briefing, a}, text: "Friday", meeting_ids: [a], reader_ids: []}

    text =
      "<meeting-finding kind=\"depends_on\" confidence=\"medium\" meetings=\"#{a}\">Grounded.<cite ref=\"meeting_briefing:#{a}\"/></meeting-finding>"

    assert [_] = Parser.parse(text, [s])
    assert [] = Parser.parse(text, [s], "high")

    assert [] =
             Parser.parse(String.replace(text, "meetings=\"#{a}\"", "meetings=\"#{a},#{b}\""), [s])
  end

  # Task 01a2b8da stage 2: a choice saved on /admin/models wins over the
  # arm. A promoted default naming another provider makes no call.
  describe "a saved meeting-summaries choice" do
    defp compat_row! do
      secret = Platform.InstallModelsFixtures.shared_secret!("sk-synth-row-not-real")

      Platform.InstallModelsFixtures.raw_row!("meetings_summary", %{
        provider: "openai_compatible",
        model: "row-model",
        base_url: "http://row-endpoint.test:8080/v1",
        credential_id: secret.id
      })

      :ok =
        Platform.Vault.Shared.grant_system(
          Platform.VaultFixtures.admin!(),
          secret.id,
          "install_models.meetings_summary"
        )
    end

    defp promote_synthesis!(payload) do
      %Platform.Experiments.SurfaceDefault{}
      |> Platform.Experiments.SurfaceDefault.changeset(%{
        surface_key: "meetings.brief_synthesis",
        surface_target: "meetings.brief_synthesis",
        seq: 1,
        kind: "promote",
        payload: payload
      })
      |> Repo.insert!()
    end

    test "a promoted default naming anthropic gives :arm_provider_conflict and no call", %{
      a: {a, r}
    } do
      compat_row!()
      promote_synthesis!(%{"provider" => "anthropic", "model" => "claude-x"})

      assert {:error, _} = Synthesis.run(a.id, r.id, r.snapshot_hash)
      refute_received {:provider, _, _}
    end

    # Moore, stage 3: a control snapshotted while a page choice is saved
    # names no provider, so "Use server default" later is not overridden by
    # the stale copy.
    test "save Anthropic, snapshot, Use server default: the call follows the env default", %{
      a: {a, r}
    } do
      Application.put_env(:platform, :meetings_summary, %{
        provider: :ollama,
        model: "env-model",
        base_url: "http://env-ollama.test:11434"
      })

      secret = Platform.InstallModelsFixtures.shared_secret!("sk-synth-anthropic-not-real")
      admin = Platform.VaultFixtures.admin!()

      Platform.InstallModelsFixtures.raw_row!("meetings_summary", %{
        provider: "anthropic",
        model: "claude-row",
        credential_id: secret.id
      })

      :ok =
        Platform.Vault.Shared.grant_system(admin, secret.id, "install_models.meetings_summary")

      Platform.AI.ModelResolver.Cache.bust()

      {:ok, payload} =
        Platform.Experiments.Surfaces.MeetingBriefSynthesis.control_payload(
          "meetings.brief_synthesis",
          []
        )

      refute Map.has_key?(payload, "provider")
      promote_synthesis!(payload)

      assert {:ok, _} = Platform.AI.InstallModels.clear(admin, "meetings_summary")

      assert {:ok, _} = Synthesis.run(a.id, r.id, r.snapshot_hash)
      assert_received {:provider, _content, opts}
      assert opts[:model] == "env-model"
      assert opts[:base_url] == "http://env-ollama.test:11434"
      assert_received {:provider_credentials, creds}
      refute Map.has_key?(creds, :credential_slug)
      refute Map.has_key?(creds, :api_key)
    end

    test "positive control: with no conflicting default the call carries the row", %{
      a: {a, r}
    } do
      compat_row!()

      assert {:ok, _} = Synthesis.run(a.id, r.id, r.snapshot_hash)
      assert_received {:provider, _content, opts}
      assert opts[:model] == "row-model"
      assert opts[:base_url] == "http://row-endpoint.test:8080/v1"
    end
  end
end
