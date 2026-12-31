defmodule Platform.Audit.ClearPersonalDetailsTest do
  @moduledoc """
  Task 01a2b09a: `Platform.Audit.clear_personal_details/2`, the one exception
  to "append-only", alone and as a step of deleting an account.
  """
  # async: false: one test puts a trigger on `audit_events`, which locks the
  # table for every other writer until the test ends.
  use Platform.DataCase, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Platform.ExternalUserFixtures

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Audit
  alias Platform.Audit.Event
  alias Platform.Repo
  alias Platform.SupportAccess

  @email "Dana@example.test"
  @name "Dana Delete"
  @ip "203.0.113.7"
  @cleared "platform.audit.personal_details_removed"

  setup do
    # The first member of an empty root org becomes its admin.
    plain_member!(create_user!(), Platform.Tenancy.get_root_org())
    %{person: user!(@email, @name), other: user!("other@example.test", "Olga Other")}
  end

  defp user!(email, name) do
    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "sub-#{System.unique_integer([:positive])}",
        email: email,
        name: name
      })

    user
  end

  defp row!(attrs) do
    {:ok, row} =
      %{event_type: "platform.auth.callback", action: "success", actor_type: "user"}
      |> Map.merge(attrs)
      |> Audit.record()

    row
  end

  defp sign_in!(user, email, ip \\ @ip),
    do: row!(%{actor_id: user.id, ip_address: ip, session_id: "s-1", metadata: %{email: email}})

  defp refusal!(email, ip \\ @ip) do
    row!(%{
      event_type: "platform.auth.access_blocked",
      action: "blocked",
      actor_type: "system",
      ip_address: ip,
      metadata: %{email: email, reason: "user_archived"}
    })
  end

  defp clear!(user, opts \\ []) do
    {:ok, counts} =
      Audit.clear_personal_details(
        user.id,
        Keyword.merge([emails: [user.email], names: [user.name]], opts)
      )

    counts
  end

  defp holding(value) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM audit_events e WHERE strpos(lower(row_to_json(e)::text), lower($1)) > 0",
        [value]
      )

    count
  end

  defp unchanged?(row), do: Repo.reload!(row) == row_from_db(row)
  # `record/1` answers with atom keys in `metadata`; the column has strings.
  defp row_from_db(row), do: %{row | metadata: Jason.decode!(Jason.encode!(row.metadata))}

  describe "rows the person acted in" do
    test "lose email, name, address and session, and keep id, time, actor and action", ctx do
      row =
        row!(%{
          actor_id: ctx.person.id,
          ip_address: @ip,
          session_id: "s-1",
          resource_type: "session",
          resource_id: ctx.person.id,
          metadata: %{
            email: @email,
            user_name: @name,
            remote_ip: @ip,
            surface: "app",
            nested: %{list: [%{display_name: @name, n: 1}]}
          }
        })

      clear!(ctx.person)
      kept = Repo.reload!(row)

      assert Map.take(kept, [:id, :inserted_at, :actor_id, :action, :event_type, :resource_id]) ==
               Map.take(row, [:id, :inserted_at, :actor_id, :action, :event_type, :resource_id])

      assert kept.ip_address == nil
      assert kept.session_id == nil

      assert kept.metadata == %{
               "email" => "[removed]",
               "user_name" => "[removed]",
               "remote_ip" => "[removed]",
               "surface" => "app",
               "nested" => %{"list" => [%{"display_name" => "[removed]", "n" => 1}]}
             }

      for value <- [@email, @name, @ip], do: assert(holding(value) == 0)
    end

    test "a value equal to the name stays under a key that holds no person's name" do
      admin = user!("a@example.test", "Admin")
      row = row!(%{actor_id: admin.id, metadata: %{from_role: "admin", by: "Admin"}})
      clear!(admin)
      assert %{"from_role" => "admin", "by" => "[removed]"} = Repo.reload!(row).metadata
    end
  end

  describe "rows that name the person's email" do
    test "a refused sign-in without an actor is found, in any case, with its address", ctx do
      row = refusal!("DANA@Example.TEST")
      clear!(ctx.person)
      kept = Repo.reload!(row)
      assert kept.ip_address == nil
      assert kept.metadata == %{"email" => "[removed]", "reason" => "user_archived"}
      assert {kept.id, kept.inserted_at, kept.action} == {row.id, row.inserted_at, "blocked"}
    end

    test "the text of a sign-in error that holds the email goes whole", ctx do
      row =
        row!(%{
          action: "failure",
          actor_type: "system",
          ip_address: @ip,
          metadata: %{
            reason:
              ~s(#Ecto.Changeset<changes: %{name: "Dana Delete", email: "dana@example.test"}>)
          }
        })

      clear!(ctx.person)
      assert %{ip_address: nil, metadata: %{"reason" => "[removed]"}} = Repo.reload!(row)
    end

    test "an invitation loses the person, not the inviter's own details", ctx do
      row =
        row!(%{
          event_type: "platform.people.invited",
          action: "invited",
          actor_id: ctx.other.id,
          ip_address: "198.51.100.1",
          session_id: "s-other",
          metadata: %{
            email: @email,
            name: @name,
            by_name: ctx.other.name,
            cc: ["x@example.test", @email],
            note: "ask dana@example.test, not eve.dana@example.test"
          }
        })

      clear!(ctx.person)
      kept = Repo.reload!(row)
      assert {kept.ip_address, kept.session_id} == {"198.51.100.1", "s-other"}

      assert kept.metadata == %{
               "email" => "[removed]",
               "name" => "[removed]",
               "by_name" => ctx.other.name,
               "cc" => ["x@example.test", "[removed]"],
               "note" => "ask [removed], not eve.dana@example.test"
             }
    end

    test "the email as a resource id or a key, and the name beside the opaque id", ctx do
      by_email =
        row!(%{
          event_type: "x.y",
          actor_type: "system",
          resource_id: @email,
          metadata: %{@email => 1}
        })

      by_id =
        row!(%{
          event_type: "x.y",
          actor_type: "system",
          metadata: %{target_user_id: ctx.person.id, target_name: @name}
        })

      clear!(ctx.person)
      assert %{resource_id: "[removed]", metadata: %{"[removed]" => 1}} = Repo.reload!(by_email)
      assert Repo.reload!(by_id).metadata["target_name"] == "[removed]"
      assert Repo.reload!(by_id).metadata["target_user_id"] == ctx.person.id
    end
  end

  describe "other people" do
    test "an address that contains the deleted one, the same IP and the same name stay", ctx do
      longer = user!("eve.dana@example.test", @name)
      wildcard = user!("Dana@exampleXtest.co", "W")

      rows = [
        sign_in!(ctx.other, ctx.other.email),
        sign_in!(longer, longer.email),
        refusal!(longer.email),
        refusal!("dana@example.test.evil.example"),
        refusal!(wildcard.email),
        row!(%{actor_id: longer.id, ip_address: @ip, metadata: %{name: @name}}),
        row!(%{
          event_type: "platform.people.invited",
          actor_id: ctx.other.id,
          metadata: %{email: longer.email, name: @name}
        })
      ]

      clear!(ctx.person)
      for row <- rows, do: assert(unchanged?(row))
    end

    test "`_` and `%` in an address are not wildcards" do
      person = user!("a_b%@example.test", "A B")
      row = refusal!("aXbYY@example.test")
      own = refusal!("a_b%@example.test")
      clear!(person)
      assert unchanged?(row)
      assert Repo.reload!(own).metadata["email"] == "[removed]"
    end
  end

  test "letters outside ASCII and quotes in a name are found, in any case" do
    person = user!("ÉMILE@example.test", ~s(Émile "Mo" 李))

    row =
      row!(%{
        actor_id: person.id,
        metadata: %{email: "émile@example.test", name: ~s(émile "mo" 李), other: "émil"}
      })

    by_name = row!(%{actor_id: person.id, metadata: %{by_name: ~s(Émile "Mo" 李)}})
    refused = refusal!("Émile@example.test")
    clear!(person)

    assert Repo.reload!(by_name).metadata == %{"by_name" => "[removed]"}

    assert Repo.reload!(row).metadata ==
             %{"email" => "[removed]", "name" => "[removed]", "other" => "émil"}

    assert Repo.reload!(refused).ip_address == nil
  end

  describe "an address the person had before" do
    test "is read from their own sign-ins and cleared everywhere", ctx do
      old = sign_in!(ctx.person, "maiden@example.test")
      refused = refusal!("Maiden@example.test")
      clear!(ctx.person)
      assert holding("maiden@example.test") == 0
      assert Repo.reload!(old).metadata["email"] == "[removed]"
      assert Repo.reload!(refused).ip_address == nil
    end

    test "that belongs to somebody else now stays in that person's rows", ctx do
      own = sign_in!(ctx.person, ctx.other.email)
      theirs = [sign_in!(ctx.other, ctx.other.email), refusal!(ctx.other.email)]
      clear!(ctx.person)
      assert Repo.reload!(own).metadata["email"] == "[removed]"
      for row <- theirs, do: assert(unchanged?(row))
    end

    test "a live account's own sign-in under the deleted address stays", ctx do
      row = sign_in!(ctx.other, @email)
      clear!(ctx.person)
      assert unchanged?(row)
    end
  end

  test "writes one entry with counts that names nobody", ctx do
    sign_in!(ctx.person, @email)
    refusal!(@email)
    assert %{address_rows: 1, detail_rows: 2, support_rows_kept: 0} = clear!(ctx.person)

    assert [entry] = Audit.list(event_type: @cleared)
    assert entry.action == "personal details removed"
    assert entry.resource_id == ctx.person.id
    assert entry.ip_address == nil
    assert entry.metadata == %{"address_rows" => 1, "detail_rows" => 2, "support_rows_kept" => 0}
  end

  test "more rows than one batch are all cleared", ctx do
    now = DateTime.utc_now()

    rows =
      for n <- 1..1_201 do
        %{
          event_type: "platform.auth.callback",
          actor_type: "user",
          actor_id: ctx.person.id,
          action: "success",
          metadata: %{"email" => @email, "n" => n},
          ip_address: @ip,
          inserted_at: now
        }
      end

    Repo.insert_all(Event, rows)
    assert %{address_rows: 1_201, detail_rows: 1_201} = clear!(ctx.person)
    assert holding(@email) == 0
    assert holding(@ip) == 0
  end

  test "a dry run counts the same rows and changes nothing", ctx do
    rows = [sign_in!(ctx.person, @email), refusal!(@email)]
    dry = clear!(ctx.person, dry_run: true)
    for row <- rows, do: assert(unchanged?(row))
    assert Audit.list(event_type: @cleared) == []
    assert clear!(ctx.person) == dry
  end

  test "support rows keep their metadata, so their chain still verifies", ctx do
    {:ok, row} =
      SupportAccess.audit("support.grant_issued", %{metadata: %{"invited_by_email" => @email}})

    assert %{support_rows_kept: 1, detail_rows: 0} = clear!(ctx.person)
    assert unchanged?(row)
    assert SupportAccess.verify_audit_chain() == :ok
  end

  describe "deleting the account" do
    test "clears the audit trail of the person", ctx do
      sign_in!(ctx.person, @email)
      refusal!(@email)
      assert {:ok, _} = Accounts.delete_own_account(ctx.person)
      for value <- [@email, @name, @ip], do: assert(holding(value) == 0)
      assert [_] = Audit.list(event_type: @cleared)
    end

    test "changes nothing when the audit trail can't be cleared, and works on a second try",
         ctx do
      row = sign_in!(ctx.person, @email)

      Repo.query!("""
      CREATE FUNCTION refuse_audit_update() RETURNS trigger LANGUAGE plpgsql
      AS $$ BEGIN RAISE EXCEPTION 'refused %', NEW.id; END $$
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_audit_update BEFORE UPDATE ON audit_events
      FOR EACH ROW EXECUTE FUNCTION refuse_audit_update()
      """)

      log =
        capture_log(fn ->
          assert {:error, :audit_not_cleared} = Accounts.delete_own_account(ctx.person)
        end)

      assert log =~ "accounts.delete_own_account.audit_not_cleared"
      refute log =~ @email

      user = Repo.get!(User, ctx.person.id)

      assert {user.email, user.name, user.deleted_at, user.archived_at} ==
               {@email, @name, nil, nil}

      assert user.oidc_sub == ctx.person.oidc_sub
      assert unchanged?(row)
      assert Audit.list(event_type: @cleared) == []

      Repo.query!("DROP TRIGGER refuse_audit_update ON audit_events")
      assert {:ok, _} = Accounts.delete_own_account(ctx.person)
      assert holding(@email) == 0
    end

    test "a row written afterwards for the deleted person has no address", ctx do
      assert {:ok, _} = Accounts.delete_own_account(ctx.person)
      late = row!(%{actor_id: ctx.person.id, ip_address: @ip, session_id: "s-2"})
      live = row!(%{actor_id: ctx.other.id, ip_address: @ip, session_id: "s-3"})
      assert %{ip_address: nil, session_id: nil} = Repo.reload!(late)
      assert %{ip_address: @ip, session_id: "s-3"} = Repo.reload!(live)
    end
  end

  describe "Release.clear_deleted_accounts_audit/1" do
    # An account deleted before the audit trail was cleared with it.
    defp deleted_earlier!(user) do
      from(u in User, where: u.id == ^user.id)
      |> Repo.update_all(
        set: [
          email: "deleted+#{user.id}@deleted.invalid",
          name: "Deleted user",
          deleted_at: DateTime.utc_now()
        ]
      )
    end

    test "only counts unless told to apply, and touches deleted accounts only", ctx do
      mine = [sign_in!(ctx.person, @email), refusal!(@email)]
      theirs = sign_in!(ctx.other, ctx.other.email)
      deleted_earlier!(ctx.person)

      out =
        capture_io(fn ->
          assert %{accounts: 1, address_rows: 1, detail_rows: 2, dry_run: true} =
                   Platform.Release.clear_deleted_accounts_audit()
        end)

      refute out =~ @email
      for row <- mine, do: assert(unchanged?(row))

      capture_io(fn ->
        assert %{accounts: 1, address_rows: 1, detail_rows: 2, dry_run: false} =
                 Platform.Release.clear_deleted_accounts_audit(apply: true)
      end)

      assert holding(@email) == 0
      assert unchanged?(theirs)
    end
  end
end
