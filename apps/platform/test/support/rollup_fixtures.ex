defmodule Platform.Rollup.RollupFixtures do
  @moduledoc """
  Fixture install for the rollup feed tests (task 01a23287 stage 1): one
  row per source class the feed must carry or must never carry, each with
  a distinct canary string so an encoded feed can be scanned for it.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.{Message, Space}
  alias Platform.Meetings.Transcript
  alias Platform.Org.{WikiJournalEntry, WikiPage}
  alias Platform.Repo
  alias Platform.TenancyFixtures

  @doc "A user with a root-org membership of `role`."
  def user!(role) do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "rollup-#{n}@example.com",
        name: "Rollup #{role} #{n}",
        oidc_sub: "oidc-rollup-#{n}"
      })
      |> Repo.insert!()

    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{
      user_id: user.id,
      org_id: TenancyFixtures.acme_org_id(),
      role: role
    })
    |> Repo.insert!()

    user
  end

  @doc "Insert a space of `kind` directly (bypassing kind-specific changeset rules)."
  def space!(kind, opts \\ []) do
    n = System.unique_integer([:positive])
    name = Keyword.get(opts, :name, "#{kind}-#{n}")

    Repo.insert!(%Space{
      name: name,
      slug: Keyword.get(opts, :slug, "#{kind}-#{n}"),
      kind: Keyword.get(opts, :as_kind, kind),
      is_direct: Keyword.get(opts, :is_direct, false),
      org_id: TenancyFixtures.acme_org_id()
    })
  end

  @doc "Post `content` into `space` as `user`."
  def message!(%Space{id: space_id}, %User{} = user, content, attrs \\ %{}) do
    participant =
      case Chat.add_participant(space_id, %{
             participant_type: "user",
             participant_id: user.id,
             joined_at: DateTime.utc_now()
           }) do
        {:ok, p} -> p
        {:error, _} -> Repo.one!(from(p in Chat.Participant, where: p.space_id == ^space_id))
      end

    %Message{}
    |> Message.changeset(
      Map.merge(
        %{
          space_id: space_id,
          participant_id: participant.id,
          content_type: "text",
          content: content,
          author_display_name: user.name,
          author_user_id: user.id
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  def page!(file_key, content, frontmatter \\ %{}) do
    %WikiPage{}
    |> WikiPage.changeset(%{file_key: file_key, content: content, frontmatter: frontmatter})
    |> Repo.insert!()
  end

  def journal!(content, namespace \\ "org") do
    %WikiJournalEntry{}
    |> WikiJournalEntry.changeset(%{
      content: content,
      date: Date.utc_today(),
      metadata: %{"namespace" => namespace}
    })
    |> Repo.insert!()
  end

  @doc """
  Seed every class. Returns `%{carried: %{name => canary}, excluded:
  %{name => canary}, channel: space, user: user}`.
  """
  def seed_install! do
    u = System.unique_integer([:positive])
    c = fn name -> "canary-#{name}-#{u}" end
    user = user!("member")

    channel = space!("channel")
    message!(channel, user, c.("channel-ok"))

    dm = space!("dm", is_direct: true)
    message!(dm, user, c.("dm"))

    # A DM whose kind was changed to "channel" while it stays direct.
    disguised = space!("dm", as_kind: "channel", is_direct: true)
    message!(disguised, user, c.("dm-disguised"))

    group = space!("group", is_direct: true)
    message!(group, user, c.("group-dm"))

    execution = space!("execution")
    message!(execution, user, c.("execution"))

    meeting = space!("meeting")
    message!(meeting, user, c.("meeting-space"))

    %Transcript{}
    |> Transcript.changeset(%{
      room_id: "room-#{u}",
      space_id: meeting.id,
      summary: c.("transcript"),
      status: "complete",
      completed_at: DateTime.utc_now()
    })
    |> Repo.insert!()

    {:ok, _} = Platform.Vault.put_inline("rollup.test.#{u}", c.("vault"))

    agent_id = Ecto.UUID.generate()
    page!("space/#{channel.id}/private/#{agent_id}/x.md", c.("private-note"))
    page!("org/page/people/a-#{u}/private.md", c.("people-private"))
    page!("org/page/hr/restricted-#{u}.md", c.("readers-restricted"), %{"readers" => ["admins"]})
    page!("burrow/page/guide-#{u}.md", c.("burrow-doc"))
    journal!(c.("dm-space-journal"), "space/#{dm.id}")

    page!("org/page/ops/opening-#{u}.md", c.("page-ok"))
    journal!(c.("journal-ok"))

    %{
      carried: %{
        channel_message: c.("channel-ok"),
        org_page: c.("page-ok"),
        journal: c.("journal-ok")
      },
      excluded: %{
        dm: c.("dm"),
        dm_disguised: c.("dm-disguised"),
        group_dm: c.("group-dm"),
        execution: c.("execution"),
        meeting_space: c.("meeting-space"),
        transcript: c.("transcript"),
        vault: c.("vault"),
        private_note: c.("private-note"),
        people_private: c.("people-private"),
        readers_restricted: c.("readers-restricted"),
        burrow_doc: c.("burrow-doc"),
        dm_space_journal: c.("dm-space-journal")
      },
      channel: channel,
      user: user
    }
  end

  # ── Headquarters (stage 4) ───────────────────────────────────────────────

  @curator_base "http://curator.test/api/rollup/v1"

  @doc "The curator base URL the parent link answers carry in tests."
  def curator_base, do: @curator_base

  @doc """
  Make this install rollup headquarters with `children` (maps with at least
  `"install_id"`; defaults fill name, base_url, status and a feed token
  hash). Options: `:status` (`"linked"`), `:curator_token` (a fresh `brl_`
  unless `nil` is passed explicitly). Returns the children as applied.
  """
  def parent!(children, opts \\ []) do
    children =
      Enum.map(children, fn child ->
        id = child["install_id"]
        suffix = String.slice(id, -4, 4)

        Map.merge(
          %{
            "name" => "Location #{suffix}",
            "base_url" => "http://loc-#{suffix}.test",
            "status" => "linked",
            "linked_by" => "An Operator",
            "linked_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
            "feed_token_sha256" => String.duplicate("a", 64)
          },
          child
        )
      end)

    token =
      if Keyword.has_key?(opts, :curator_token),
        do: opts[:curator_token],
        else: "brl_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    {:ok, _} =
      Platform.Rollup.Link.apply_link(%{
        "rollup" => %{
          "role" => "parent",
          "status" => Keyword.get(opts, :status, "linked"),
          "curator" => %{"base_url" => @curator_base, "token" => token},
          "children" => children
        }
      })

    children
  end

  @doc "One feed v1 item map (section 1.2) for intake tests."
  def feed_item(kind, id, opts \\ []) do
    %{
      "kind" => kind,
      "id" => id,
      "source_path" => opts[:source_path] || "org/page/#{id}.md",
      "space" => opts[:space] && %{"id" => opts[:space]},
      "title" => opts[:title],
      "body" => opts[:body] || "body-#{id}",
      "author" => %{"display_name" => "Author"},
      "created_at" => "2026-12-01T00:00:00.000000Z",
      "updated_at" => opts[:updated_at] || "2026-12-01T00:00:00.000000Z",
      "url" => opts[:url] || "http://loc.test/x/#{id}"
    }
  end

  @doc "A feed v1 body: header with `limits`, then `items`."
  def feed_body(items, limits \\ []) do
    header = %{
      "format" => "burrow-rollup-feed",
      "version" => 1,
      "install_id" => "loc",
      "install_name" => "Location",
      "base_url" => "http://loc.test",
      "generated_at" => "2026-12-02T00:00:00Z",
      "cursor_from" => nil,
      "cursor_to" => "2026-12-02T00:00:00Z",
      "limits" => limits,
      "never_sent" => []
    }

    Enum.map_join([header | items], "", &(Jason.encode!(&1) <> "\n"))
  end
end
