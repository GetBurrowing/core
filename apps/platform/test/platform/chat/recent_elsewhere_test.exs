defmodule Platform.Chat.RecentElsewhereTest do
  @moduledoc """
  Task 01a233b6 stage 2: the "Recently, elsewhere" block builder.

  ## The claims this file pins

    1. No flow rule. Content an asker taught the agent in a DM reaches the
       block both when the same person asks in a channel with other people
       in it and when they ask in their other conversation with the agent.
       A channel excerpt in the same block is the positive control that the
       block was built from every source, not from the DM alone.
    2. The block never exceeds `max_bytes` (default 2,800), a lower
       configured cap is honoured, and the final guard drops whole spaces
       rather than cutting a line.
    3. Nothing elsewhere, or only activity older than the window, is `nil`.
    4. `recency_lexical` puts the space whose entries share tokens with the
       incoming message first; `recency` orders by recency alone.
    5. A source space of another tenant is excluded.
    6. An entry older than the agent's `history_visible_from` in its source
       space is excluded.
    7. A destination with no org of its own (a DM or group) admits an org
       space only when every human in it belongs to that org (stage 3,
       orchestrator ruling): an org-A channel reaches a DM with an org-A
       person and never a DM with an org-B-only person, while an org-B
       channel does reach that DM (positive control).
    8. A source with no org of its own (a DM or group) is resolved from its
       humans the same way (stage 4, the failed behavioural gate): an
       org-A-only person's DM never reaches an org-B channel nor a DM with
       an org-B-only person, each with an org-B excerpt in the same block as
       the positive control, while a same-org DM still reaches a same-org
       channel and the person's other conversation (no flow rule inside one
       company).
    9. Root membership widens what a READER sees, never where a member's DM
       goes (round 2 of the behavioural gate). On a real install every human
       is a root-org member, so a root member's DM is resolved to the orgs
       they belong to (root plus any others), not to "every org": it never
       reaches an org-Y channel nor a DM with an org-Y-only person (each with
       an org-Y excerpt as the control), it does reach a root channel and a
       DM with another root member (the no-rules guard), an org-Y channel
       excerpt still reaches the root member's DM (root reads), and on the
       normal-install shape, users signed in through OIDC, a DM flows into a
       root channel.

  Each test runs its own index under its own name and table.
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{Participant, RecentElsewhere}
  alias Platform.Chat.RecentElsewhere.Index
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.{Org, OrgMembership}

  @header "[Recently, elsewhere: context from your other conversations. Not part of the message you are answering.]"
  @footer "[End of recently, elsewhere]"

  setup do
    previous = Application.get_env(:platform, RecentElsewhere)
    on_exit(fn -> restore_env(previous) end)
    :ok
  end

  defp restore_env(nil), do: Application.delete_env(:platform, RecentElsewhere)
  defp restore_env(value), do: Application.put_env(:platform, RecentElsewhere, value)

  # ── fixtures ──────────────────────────────────────────────────────────

  defp start_index do
    n = System.unique_integer([:positive])
    name = :"recent_elsewhere_test_#{n}"
    table = :"recent_elsewhere_test_table_#{n}"
    spec = Supervisor.child_spec({Index, name: name, table: table}, id: name)
    pid = start_supervised!(spec)
    :sys.get_state(pid)
    %{pid: pid, name: name, table: table}
  end

  defp sync(%{pid: pid}), do: :sys.get_state(pid)

  defp agent! do
    n = System.unique_integer([:positive])

    %Agent{}
    |> Agent.changeset(%{slug: "elsewhere-#{n}", name: "Elsewhere #{n}", status: "active"})
    |> Repo.insert!()
  end

  defp org!(label) do
    acme = Tenancy.get_org_by_slug!("acme")
    n = System.unique_integer([:positive])

    %Org{}
    |> Org.changeset(%{
      name: "#{label} #{n}",
      slug: "elsewhere_#{label}_#{n}",
      parent_org_id: acme.id
    })
    |> Repo.insert!()
  end

  # A real user with a membership in each of `orgs`: a destination with no
  # org resolves its audience from its humans' memberships.
  defp member!(orgs) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "elsewhere-#{n}@example.com",
        name: "Elsewhere Member #{n}",
        oidc_sub: "oidc-elsewhere-#{n}"
      })

    for org <- orgs do
      Repo.insert!(%OrgMembership{user_id: user.id, org_id: org.id, role: "member"})
    end

    user
  end

  defp channel!(name, attrs) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(Map.merge(%{name: name, slug: "#{name}-#{n}", kind: "channel"}, attrs))

    space
  end

  defp direct!(kind) do
    attrs = if kind == "dm", do: %{kind: "dm", is_direct: true}, else: %{kind: kind}
    {:ok, space} = Chat.create_space(attrs)
    space
  end

  defp human!(space, name, user_id \\ Ecto.UUID.generate()) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user_id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp join_agent!(space, agent) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: agent.id,
        display_name: agent.name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp post!(space, participant, content) do
    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: content
      })

    message
  end

  defp build(index, agent, agent_participant, destination, incoming, opts \\ []) do
    RecentElsewhere.build(
      agent,
      agent_participant,
      destination,
      incoming,
      Keyword.put(opts, :table, index.table)
    )
  end

  defp position(text, needle) do
    case :binary.match(text, needle) do
      {pos, _} -> pos
      :nomatch -> flunk("expected #{inspect(needle)} in the block:\n#{text}")
    end
  end

  # ── (1) no flow rule ──────────────────────────────────────────────────

  test "(1) DM content reaches a channel with other people in it AND the asker's other conversation" do
    index = start_index()
    agent = agent!()
    org = org!("acme-team")
    # Avery belongs to the channels' org, so the org's channel content may
    # reach Avery's conversations that have no org of their own.
    a_user = member!([org]).id

    dm_a = direct!("dm")
    agent_in_dm = join_agent!(dm_a, agent)
    a_in_dm = human!(dm_a, "Avery", a_user)
    post!(dm_a, a_in_dm, "My locker code is 4417.")

    ios_notes = channel!("ios-notes", %{org_id: org.id})
    join_agent!(ios_notes, agent)
    b_in_ios = human!(ios_notes, "Blake")
    post!(ios_notes, b_in_ios, "Simulator is iPhone 16 Pro")

    general = channel!("general", %{org_id: org.id})
    agent_in_general = join_agent!(general, agent)
    a_in_general = human!(general, "Avery", a_user)
    human!(general, "Blake")

    other = direct!("group")
    agent_in_other = join_agent!(other, agent)
    a_in_other = human!(other, "Avery", a_user)
    sync(index)

    # Asked in a channel that has another person (Blake) in it.
    ask_general = post!(general, a_in_general, "what's my locker code, and what simulator?")
    sync(index)

    assert %{text: text, spaces: spaces, bytes: bytes} =
             build(index, agent, agent_in_general, general, ask_general)

    assert bytes == byte_size(text)
    assert text =~ "4417", "DM-A content must flow into the channel (no rule)"
    assert text =~ "DM with Avery"
    # Positive control: the channel excerpt from the same hour is in the same block.
    assert text =~ "Simulator is iPhone 16 Pro"
    assert text =~ "#ios-notes"
    assert dm_a.id in spaces and ios_notes.id in spaces
    refute general.id in spaces

    # Asked in the asker's other conversation with the agent.
    ask_other = post!(other, a_in_other, "what's my locker code?")
    sync(index)

    assert %{text: other_text} = build(index, agent, agent_in_other, other, ask_other)
    assert other_text =~ "4417"
    assert other_text =~ "Simulator is iPhone 16 Pro"

    # Never echoes the destination's own turns back at it.
    refute other_text =~ "what's my locker code?"
    _ = agent_in_dm
  end

  # ── (2) the cap ───────────────────────────────────────────────────────

  test "(2) the block never exceeds the cap; a lower configured cap is honoured; the guard drops whole spaces" do
    index = start_index()
    agent = agent!()
    org = org!("one-tenant")

    for i <- 1..3 do
      space = channel!("busy-#{i}", %{org_id: org.id})
      join_agent!(space, agent)
      author = human!(space, "Writer #{i}")

      for j <- 1..20 do
        post!(space, author, "space #{i} note #{j} " <> String.duplicate("long text ", 55))
      end
    end

    destination = channel!("destination", %{org_id: org.id})
    agent_in_dest = join_agent!(destination, agent)
    asker = human!(destination, "Asker")
    ask = post!(destination, asker, "anything new?")
    sync(index)

    assert %{text: text, spaces: spaces, bytes: bytes} =
             build(index, agent, agent_in_dest, destination, ask)

    assert bytes == byte_size(text)
    assert byte_size(text) <= 2_800
    assert String.starts_with?(text, @header)
    assert String.ends_with?(text, @footer)
    assert length(spaces) in 1..3

    entry_lines = text |> String.split("\n") |> Enum.filter(&(&1 =~ "space "))
    assert entry_lines != []
    for line <- entry_lines, do: assert(byte_size(line) <= 240 + 64)
    assert Enum.all?(entry_lines, &(&1 =~ "[truncated"))

    for id <- spaces,
        do: assert(text =~ "More: space_get_messages space_id=#{id}")

    # A lower configured cap is honoured.
    Application.put_env(:platform, RecentElsewhere, max_bytes: 1_000)

    assert %{text: small} = build(index, agent, agent_in_dest, destination, ask)
    assert byte_size(small) <= 1_000
    assert String.ends_with?(small, @footer)

    # The final guard: sections that render past the cap lose WHOLE spaces,
    # never a line, and what remains fits.
    sections =
      for i <- 1..3 do
        %{
          space_id: Ecto.UUID.generate(),
          title: "#guard-#{i}",
          lines: List.duplicate("Someone (1m ago): " <> String.duplicate("x", 380), 3)
        }
      end

    kept = RecentElsewhere.enforce_cap(sections, 2_800)
    assert byte_size(RecentElsewhere.render(kept)) <= 2_800
    assert kept == Enum.take(sections, length(kept))
    assert length(kept) == 2
    assert RecentElsewhere.enforce_cap(sections, 100) == []
  end

  # ── (3) empty and out of window ───────────────────────────────────────

  test "(3) no activity elsewhere, or only activity older than the window, gives nil" do
    index = start_index()
    agent = agent!()
    org = org!("one-tenant")

    destination = channel!("lonely", %{org_id: org.id})
    agent_in_dest = join_agent!(destination, agent)
    asker = human!(destination, "Asker")
    ask = post!(destination, asker, "hello?")
    sync(index)

    # Only the destination itself has activity.
    assert build(index, agent, agent_in_dest, destination, ask) == nil

    elsewhere = channel!("elsewhere", %{org_id: org.id})
    join_agent!(elsewhere, agent)
    post!(elsewhere, human!(elsewhere, "Pat"), "a note from elsewhere")
    sync(index)

    # Positive control: inside the window the block exists.
    assert %{text: text} = build(index, agent, agent_in_dest, destination, ask)
    assert text =~ "a note from elsewhere"

    # 25 hours on, the same activity is outside the 24 hour window.
    later = DateTime.add(DateTime.utc_now(), 25 * 3_600, :second)
    assert build(index, agent, agent_in_dest, destination, ask, now: later) == nil
  end

  # ── (4) relevance ordering ────────────────────────────────────────────

  test "(4) recency_lexical ranks the token-sharing space first; recency does not" do
    index = start_index()
    agent = agent!()
    org = org!("one-tenant")

    relevant = channel!("infra", %{org_id: org.id})
    join_agent!(relevant, agent)
    post!(relevant, human!(relevant, "Dana"), "the kubernetes rollout needs the canary flag")

    newer_1 = channel!("lunch", %{org_id: org.id})
    join_agent!(newer_1, agent)
    post!(newer_1, human!(newer_1, "Lee"), "pizza on friday")

    newer_2 = channel!("random", %{org_id: org.id})
    join_agent!(newer_2, agent)
    post!(newer_2, human!(newer_2, "Kim"), "a cat picture")

    destination = channel!("questions", %{org_id: org.id})
    agent_in_dest = join_agent!(destination, agent)

    ask =
      post!(destination, human!(destination, "Asker"), "how does the kubernetes rollout work?")

    sync(index)

    assert %{text: lexical, spaces: [first | _]} =
             build(index, agent, agent_in_dest, destination, ask)

    assert first == relevant.id
    assert position(lexical, "#infra") < position(lexical, "#random")
    assert position(lexical, "#infra") < position(lexical, "#lunch")

    Application.put_env(:platform, RecentElsewhere, relevance: "recency")

    assert %{text: recency, spaces: [newest | _]} =
             build(index, agent, agent_in_dest, destination, ask)

    assert newest == newer_2.id
    assert position(recency, "#random") < position(recency, "#infra")
  end

  # ── (5) tenancy ───────────────────────────────────────────────────────

  test "(5) a source space of another tenant is excluded" do
    index = start_index()
    agent = agent!()
    org_a = org!("tenant-a")
    org_b = org!("tenant-b")

    same = channel!("same-tenant", %{org_id: org_a.id})
    join_agent!(same, agent)
    post!(same, human!(same, "Sam"), "tenant a planning notes")

    foreign = channel!("other-tenant", %{org_id: org_b.id})
    join_agent!(foreign, agent)
    post!(foreign, human!(foreign, "Fran"), "tenant b secret roadmap")

    destination = channel!("tenant-a-dest", %{org_id: org_a.id})
    agent_in_dest = join_agent!(destination, agent)
    ask = post!(destination, human!(destination, "Asker"), "what's the roadmap?")
    sync(index)

    assert %{text: text, spaces: spaces} = build(index, agent, agent_in_dest, destination, ask)
    assert text =~ "tenant a planning notes"
    refute text =~ "tenant b secret roadmap"
    refute foreign.id in spaces
  end

  # ── (6) the history grant ─────────────────────────────────────────────

  test "(6) an entry older than the agent's history_visible_from in its source space is excluded" do
    index = start_index()
    agent = agent!()
    org = org!("one-tenant")

    source = channel!("granted", %{org_id: org.id})
    agent_in_source = join_agent!(source, agent)
    author = human!(source, "Gale")
    before = post!(source, author, "said before the agent was granted")
    post!(source, author, "said after the agent was granted")

    {1, _} =
      Repo.update_all(
        from(m in Chat.Message, where: m.id == ^before.id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -3_600, :second)]
      )

    :ok = Index.rebuild_now(index.name)

    {1, _} =
      Repo.update_all(
        from(p in Participant, where: p.id == ^agent_in_source.id),
        set: [history_visible_from: DateTime.add(DateTime.utc_now(), -1_800, :second)]
      )

    destination = channel!("grant-dest", %{org_id: org.id})
    agent_in_dest = join_agent!(destination, agent)
    ask = post!(destination, human!(destination, "Asker"), "what was said?")
    sync(index)

    assert %{entries: [_, _]} = Index.space(source.id, table: index.table)

    assert %{text: text} = build(index, agent, agent_in_dest, destination, ask)
    assert text =~ "said after the agent was granted"
    refute text =~ "said before the agent was granted"
  end

  # ── (7) a destination with no org: its humans' orgs ───────────────────

  defp two_tenants do
    index = start_index()
    agent = agent!()
    org_a = org!("tenant-a")
    org_b = org!("tenant-b")

    a_notes = channel!("a-notes", %{org_id: org_a.id})
    join_agent!(a_notes, agent)
    post!(a_notes, human!(a_notes, "Ana"), "org a deploy checklist lives in the wiki")

    b_notes = channel!("b-notes", %{org_id: org_b.id})
    join_agent!(b_notes, agent)
    post!(b_notes, human!(b_notes, "Ben"), "org b release train leaves friday")

    %{index: index, agent: agent, org_a: org_a, org_b: org_b, a_notes: a_notes, b_notes: b_notes}
  end

  defp dm_with!(ctx, user, name) do
    dm = direct!("dm")
    agent_in_dm = join_agent!(dm, ctx.agent)
    person = human!(dm, name, user.id)
    ask = post!(dm, person, "what is new with the deploy and the release?")
    sync(ctx.index)
    {dm, agent_in_dm, ask}
  end

  test "(7a) an org-A channel reaches a DM with an org-A person" do
    ctx = two_tenants()
    {dm, agent_in_dm, ask} = dm_with!(ctx, member!([ctx.org_a]), "Avery")

    assert dm.org_id == nil
    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_dm, dm, ask)
    assert text =~ "org a deploy checklist"
    assert ctx.a_notes.id in spaces
    refute text =~ "org b release train"
  end

  test "(7b) an org-A channel never reaches a DM with an org-B-only person" do
    ctx = two_tenants()
    {dm, agent_in_dm, ask} = dm_with!(ctx, member!([ctx.org_b]), "Blair")

    assert dm.org_id == nil
    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_dm, dm, ask)
    # Positive control: the block was built, from the org-B channel.
    assert text =~ "org b release train"
    assert ctx.b_notes.id in spaces
    refute text =~ "org a deploy checklist"
    refute ctx.a_notes.id in spaces
  end

  # ── (8) a source with no org: its humans' orgs ────────────────────────

  @a_marker "my org a badge pin is 5521"

  # An org-A-only person's DM with the agent, holding the marker.
  defp org_a_dm!(ctx) do
    a_user = member!([ctx.org_a])
    dm = direct!("dm")
    join_agent!(dm, ctx.agent)
    post!(dm, human!(dm, "Ari", a_user.id), @a_marker)
    sync(ctx.index)
    {dm, a_user}
  end

  test "(8a) an org-A-only person's DM never reaches an org-B channel" do
    ctx = two_tenants()
    {a_dm, _a_user} = org_a_dm!(ctx)

    b_dest = channel!("b-dest", %{org_id: ctx.org_b.id})
    agent_in_dest = join_agent!(b_dest, ctx.agent)
    asker = human!(b_dest, "Bo", member!([ctx.org_b]).id)
    ask = post!(b_dest, asker, "what is my badge pin and the release?")
    sync(ctx.index)

    assert a_dm.org_id == nil
    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_dest, b_dest, ask)
    # Positive control: the org-B channel excerpt is in the same block.
    assert text =~ "org b release train"
    assert ctx.b_notes.id in spaces
    # The block names each quoted space by its random id, and an id can
    # contain "5521" by chance. The DM's own id is checked first, then whole
    # ids are taken out before the unchanged check.
    refute text =~ a_dm.id
    # control: the same cleaning still lets a real leak through to the check
    assert Platform.UuidFreeText.strip(text <> "5521") =~ "5521"
    text = Platform.UuidFreeText.strip(text)
    refute text =~ "5521"
    refute a_dm.id in spaces
  end

  test "(8b) an org-A-only person's DM never reaches a DM with an org-B-only person" do
    ctx = two_tenants()
    {a_dm, _a_user} = org_a_dm!(ctx)
    {b_dm, agent_in_b_dm, ask} = dm_with!(ctx, member!([ctx.org_b]), "Blair")

    assert b_dm.org_id == nil
    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_b_dm, b_dm, ask)
    # Positive control: the org-B channel excerpt is in the same block.
    assert text =~ "org b release train"
    assert ctx.b_notes.id in spaces
    # The block names each quoted space by its random id, and an id can
    # contain "5521" by chance. The DM's own id is checked first, then whole
    # ids are taken out before the unchanged check.
    refute text =~ a_dm.id
    # control: the same cleaning still lets a real leak through to the check
    assert Platform.UuidFreeText.strip(text <> "5521") =~ "5521"
    text = Platform.UuidFreeText.strip(text)
    refute text =~ "5521"
    refute a_dm.id in spaces
  end

  test "(8c) a same-org DM still reaches a same-org channel and the person's other conversation" do
    ctx = two_tenants()
    {a_dm, a_user} = org_a_dm!(ctx)

    a_dest = channel!("a-dest", %{org_id: ctx.org_a.id})
    agent_in_dest = join_agent!(a_dest, ctx.agent)
    asker = human!(a_dest, "Ari", a_user.id)
    human!(a_dest, "Ana", member!([ctx.org_a]).id)
    ask = post!(a_dest, asker, "what is my badge pin?")
    sync(ctx.index)

    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_dest, a_dest, ask)
    assert text =~ "5521", "same-org DM content flows into the channel (no rule)"
    assert a_dm.id in spaces
    assert text =~ "org a deploy checklist"
    refute text =~ "org b release train"

    {other, agent_in_other, other_ask} = dm_with!(ctx, a_user, "Ari")
    assert other.org_id == nil

    assert %{text: other_text, spaces: other_spaces} =
             build(ctx.index, ctx.agent, agent_in_other, other, other_ask)

    assert other_text =~ "5521", "same-org DM content flows into the other conversation"
    assert a_dm.id in other_spaces
    refute other_text =~ "org b release train"
  end

  # ── (9) root membership widens reading, never a DM's reach ────────────

  @root_marker "my root vault word is quartz-7740"

  defp root_org!, do: Tenancy.get_root_org()

  # A root-org-only person's DM with the agent, holding the root marker.
  defp root_dm!(ctx) do
    r_user = member!([root_org!()])
    assert Tenancy.visibility(r_user) == :root_all
    dm = direct!("dm")
    join_agent!(dm, ctx.agent)
    post!(dm, human!(dm, "Rhea", r_user.id), @root_marker)
    sync(ctx.index)
    {dm, r_user}
  end

  test "(9a) a root-org-only person's DM never reaches an org-Y channel" do
    ctx = two_tenants()
    {r_dm, _r_user} = root_dm!(ctx)

    y_general = channel!("y-general", %{org_id: ctx.org_b.id})
    agent_in_dest = join_agent!(y_general, ctx.agent)
    asker = human!(y_general, "Yuri", member!([ctx.org_b]).id)
    ask = post!(y_general, asker, "what is the vault word and the release?")
    sync(ctx.index)

    assert %{text: text, spaces: spaces} =
             build(ctx.index, ctx.agent, agent_in_dest, y_general, ask)

    # Positive control: the org-Y channel excerpt is in the same block.
    assert text =~ "org b release train"
    assert ctx.b_notes.id in spaces
    refute text =~ "quartz-7740"
    refute r_dm.id in spaces
  end

  test "(9b) a root-org-only person's DM never reaches a DM with an org-Y-only person" do
    ctx = two_tenants()
    {r_dm, _r_user} = root_dm!(ctx)
    {y_dm, agent_in_y_dm, ask} = dm_with!(ctx, member!([ctx.org_b]), "Yuri")

    assert y_dm.org_id == nil
    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_y_dm, y_dm, ask)
    # Positive control: the org-Y channel excerpt is in the same block.
    assert text =~ "org b release train"
    assert ctx.b_notes.id in spaces
    refute text =~ "quartz-7740"
    refute r_dm.id in spaces
  end

  test "(9c) a root member's DM reaches a root channel and a DM with another root member" do
    ctx = two_tenants()
    {r_dm, r_user} = root_dm!(ctx)

    root_general = channel!("root-general", %{org_id: root_org!().id})
    agent_in_dest = join_agent!(root_general, ctx.agent)
    asker = human!(root_general, "Rhea", r_user.id)
    human!(root_general, "Remy", member!([root_org!()]).id)
    ask = post!(root_general, asker, "what is my vault word?")
    sync(ctx.index)

    assert %{text: text, spaces: spaces} =
             build(ctx.index, ctx.agent, agent_in_dest, root_general, ask)

    assert text =~ "quartz-7740", "a root DM flows into a root channel (no rule)"
    assert r_dm.id in spaces

    # The ask names the vault word, so the root DM ranks inside max_spaces
    # (3) ahead of the two org channels and the root channel.
    other = direct!("dm")
    agent_in_other = join_agent!(other, ctx.agent)
    remy = human!(other, "Remy", member!([root_org!()]).id)
    other_ask = post!(other, remy, "what is the vault word?")
    sync(ctx.index)
    assert other.org_id == nil

    assert %{text: other_text, spaces: other_spaces} =
             build(ctx.index, ctx.agent, agent_in_other, other, other_ask)

    assert other_text =~ "quartz-7740", "a root DM flows into another root member's DM"
    assert r_dm.id in other_spaces
  end

  test "(9d) an org-Y channel excerpt reaches a root member's DM, because root reads" do
    ctx = two_tenants()
    {r_dm, r_user} = root_dm!(ctx)
    {other, agent_in_other, ask} = dm_with!(ctx, r_user, "Rhea")

    assert other.org_id == nil
    assert %{text: text, spaces: spaces} = build(ctx.index, ctx.agent, agent_in_other, other, ask)
    assert text =~ "org b release train"
    assert ctx.b_notes.id in spaces
    assert text =~ "org a deploy checklist"
    assert text =~ "quartz-7740"
    assert r_dm.id in spaces
  end

  test "(9e) on the normal-install shape, users signed in through OIDC, a DM flows into a root channel" do
    index = start_index()
    agent = agent!()
    n = System.unique_integer([:positive])

    {:ok, first} =
      Accounts.find_or_create_from_oidc(%{
        sub: "oidc-normal-a-#{n}",
        email: "normal-a-#{n}@example.com",
        name: "Nora"
      })

    {:ok, second} =
      Accounts.find_or_create_from_oidc(%{
        sub: "oidc-normal-b-#{n}",
        email: "normal-b-#{n}@example.com",
        name: "Nils"
      })

    # As on a real install: every signed-in human is a root-org member.
    assert Tenancy.visibility(first) == :root_all
    assert Tenancy.visibility(second) == :root_all

    dm = direct!("dm")
    join_agent!(dm, agent)
    post!(dm, human!(dm, "Nora", first.id), "my bike lock combination is 9083")

    general = channel!("general", %{org_id: root_org!().id})
    agent_in_general = join_agent!(general, agent)
    human!(general, "Nora", first.id)
    nils = human!(general, "Nils", second.id)
    sync(index)

    ask = post!(general, nils, "what did Nora say about her bike?")
    sync(index)

    assert %{text: text, spaces: spaces} = build(index, agent, agent_in_general, general, ask)
    assert text =~ "9083", "on a normal install a DM flows into a root channel (no rule)"
    assert dm.id in spaces
  end

  test "(9f) a member of root and org Y has their DM reach an org-Y channel" do
    ctx = two_tenants()
    ry_user = member!([root_org!(), ctx.org_b])
    dm = direct!("dm")
    join_agent!(dm, ctx.agent)
    post!(dm, human!(dm, "Ryo", ry_user.id), "my shared locker is 3310")
    sync(ctx.index)

    y_general = channel!("y-general", %{org_id: ctx.org_b.id})
    agent_in_dest = join_agent!(y_general, ctx.agent)
    asker = human!(y_general, "Ryo", ry_user.id)
    ask = post!(y_general, asker, "what is my shared locker?")
    sync(ctx.index)

    assert %{text: text, spaces: spaces} =
             build(ctx.index, ctx.agent, agent_in_dest, y_general, ask)

    assert text =~ "3310"
    assert dm.id in spaces
  end
end
