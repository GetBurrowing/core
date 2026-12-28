defmodule Platform.SignInAdmin.IdentityDeletion do
  @moduledoc """
  Deletes a deleted account's user in the bundled pocket-id, and keeps at it
  until pocket-id confirms (task 01a2b09a).

  pocket-id removes a person's own sign-in history together with their user, so
  a call that fails leaves both behind. The request is therefore a row, written
  in the transaction that deletes the account, and an open request is repeated
  by `Platform.SignInAdmin.IdentityDeletion.Sweeper` without an end date. An
  admin sees one that stays open on the sign-in users page.

  There is no table for it: a request is open while the audit trail holds a
  `requested` row for the account and no `done` row. The row carries the
  account's opaque id and pocket-id's own user id, never an email address.

  An install with its own OIDC provider makes no request at all
  (`Platform.SignInAdmin.Config.enabled?/0` is false).
  """

  import Ecto.Query

  require Logger

  alias Platform.Accounts.User
  alias Platform.Audit
  alias Platform.Audit.Event
  alias Platform.Repo
  alias Platform.SignInAdmin
  alias Platform.SignInAdmin.{Config, PocketId}

  @event_type "platform.sign_in.identity_deletion"
  @overdue_seconds 60 * 60

  @doc """
  Store the request. Call it in the transaction that deletes the account, with
  the `oidc_sub` from before the scrub, then `attempt/1` after the commit.
  """
  @spec request!(String.t(), String.t()) :: :pending | :skipped
  def request!(user_id, sub) do
    if Config.enabled?() and sub != PocketId.static_api_user_id() do
      record!(user_id, "requested", %{"sub" => sub})
      :pending
    else
      :skipped
    end
  end

  @doc "Try the open request of one account now. Never raises on a refusal."
  @spec attempt(String.t()) :: :ok | {:error, term()}
  def attempt(user_id) do
    case Enum.find(open(), &(&1.user_id == user_id)) do
      nil -> :ok
      request -> delete(request)
    end
  end

  @doc "Try every open request. Returns how many are done and how many still open."
  @spec retry_pending() :: %{done: non_neg_integer(), open: non_neg_integer()}
  def retry_pending do
    if Config.enabled?() do
      {done, open} = Enum.split_with(open(), &(delete(&1) == :ok))
      %{done: length(done), open: length(open)}
    else
      %{done: 0, open: 0}
    end
  end

  @doc "How many requests have been open for over an hour."
  @spec overdue_count() :: non_neg_integer()
  def overdue_count, do: Enum.count(open(), &overdue?/1)

  defp open do
    done =
      from(d in Event,
        where:
          d.resource_type == "user" and d.resource_id == parent_as(:request).resource_id and
            d.event_type == @event_type and d.action == "done"
      )

    from(e in Event,
      as: :request,
      where: e.event_type == @event_type and e.action == "requested",
      where: not exists(done),
      order_by: [asc: e.id],
      select: %{
        user_id: e.resource_id,
        sub: fragment("?->>'sub'", e.metadata),
        requested_at: e.inserted_at
      }
    )
    |> Repo.all()
  end

  # Someone who signs in again before the identity was deleted gets a new
  # account on the same identity. Deleting it then would lock that account out.
  defp delete(%{user_id: user_id, sub: sub} = request) do
    if Repo.exists?(from(u in User, where: u.oidc_sub == ^sub)) do
      record!(user_id, "done", %{"result" => "in_use_again"})
    else
      case SignInAdmin.delete_identity_of_deleted_account(sub) do
        :ok ->
          record!(user_id, "done", %{"result" => "deleted"})

        :skipped ->
          {:error, :skipped}

        {:error, _reason} = error ->
          log_failure(user_id, overdue?(request))
          error
      end
    end
  end

  defp log_failure(user_id, overdue?) do
    Logger.log(
      if(overdue?, do: :error, else: :warning),
      "accounts.delete_own_account.identity_delete_failed suite_user_id=#{user_id}"
    )
  end

  defp overdue?(%{requested_at: at}),
    do: DateTime.diff(DateTime.utc_now(), at, :second) >= @overdue_seconds

  defp record!(user_id, action, metadata) do
    {:ok, _event} =
      Audit.record(%{
        event_type: @event_type,
        actor_type: "system",
        resource_type: "user",
        resource_id: user_id,
        action: action,
        metadata: metadata
      })

    :ok
  end
end
