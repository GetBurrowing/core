defmodule Platform.SignIn.EmailSetup do
  @moduledoc """
  Same-device sign-in by emailed code for an active bundled-provider account.
  Requests allocate a browser-bound challenge and queue eligibility and mail
  work independently of the response. Only the browser that requested the
  code can redeem it, once, with at most five guesses. Eligibility is checked
  again before a provider token is minted. Provider tokens are never emailed.
  This does not provision accounts.

  Eligibility (sponsor ruling, 19 Dec, task 01a1e6c9): every ACTIVE account with a
  VERIFIED email, admins included. Active means not archived in Burrow and
  not disabled in pocket-id; verified means pocket-id's `email_verified` is
  true and pocket-id's email matches the account's. Having passkeys does not
  matter, being a root admin does not matter, and pocket-id's own
  unauthenticated email-login flag is never read. Any provider error fails
  closed. When an account that already has passkeys redeems a code, it is
  mailed a notice with no link.
  """
  import Ecto.Query
  alias Platform.{Accounts, Repo}
  alias Platform.Mail.System, as: SystemMail
  alias Platform.SignInAdmin.{Config, PocketId}
  alias Platform.SignIn.{EmailSetupRateLimit, RedeemedRedirect, SetupChallenge}

  def enabled?,
    do:
      Config.enabled?() and is_binary(Platform.OIDC.issuer()) and
        String.trim(Platform.OIDC.issuer()) != ""

  def mail_available?, do: enabled?() and SystemMail.configured?()

  def request(email, ip) do
    email = if is_binary(email), do: String.downcase(String.trim(email)), else: ""
    binding = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    fake = %{id: Ecto.UUID.generate(), binding: binding}

    with true <- mail_available?(),
         true <- byte_size(email) in 3..254,
         :ok <- EmailSetupRateLimit.request(ip, email) do
      now = DateTime.utc_now()
      Repo.delete_all(from(c in SetupChallenge, where: c.expires_at < ^now))
      code = Base.encode32(:crypto.strong_rand_bytes(5), padding: false)

      row =
        Repo.insert!(%SetupChallenge{
          binding_hash: digest(binding),
          email_hash: digest(email),
          code_hash: code_hash(binding, code),
          expires_at: DateTime.add(now, 1800, :second)
        })

      # No provider or SMTP work runs in the request process, for any account.
      Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
        deliver_code(row, email, code)
      end)

      %{id: row.id, binding: binding}
    else
      _ -> fake
    end
  end

  # A repeat submit of the redeemed code from the same browser (same signed
  # `:email_setup` session) within this many milliseconds of the redeem gets
  # the first redirect again instead of a refusal. A browser can drop the
  # first response, and the person presses Continue again.
  @repeat_window_ms 120_000

  @doc """
  Redeems an emailed code. Returns `{:ok, token}` for the first redeem,
  `{:repeat, challenge_id}` when the same browser repeats the redeemed code
  inside the repeat window (nothing is minted; see `recall_redirect/2`), and
  `{:error, :invalid}` otherwise.
  """
  def complete(%{id: id, binding: binding}, code)
      when is_binary(binding) and is_binary(code) and byte_size(binding) <= 128 and
             byte_size(code) <= 64 do
    with true <- mail_available?(),
         true <- Platform.UUID.valid?(id) do
      case consume(id, binding, String.upcase(String.trim(code))) do
        {:ok, {:repeat, challenge_id}} -> {:repeat, challenge_id}
        {:ok, %SetupChallenge{} = row} -> mint(row)
        _ -> {:error, :invalid}
      end
    else
      _ -> {:error, :invalid}
    end
  end

  def complete(_, _), do: {:error, :invalid}

  defp mint(%SetupChallenge{user_id: user_id, email_hash: email_hash}) do
    with %Accounts.User{archived_at: nil} = user <- Accounts.get_user(user_id),
         true <- digest(String.downcase(String.trim(user.email))) == email_hash,
         {:ok, _identity, passkeys} <- eligible(user),
         {:ok, %PocketId.Token{} = token} <- PocketId.one_time_token(user.oidc_sub),
         {:ok, _} <-
           Accounts.note_sign_in_link_expiry(
             user,
             DateTime.add(DateTime.utc_now(), PocketId.ttl_seconds(:short), :second)
           ) do
      if passkeys > 0, do: notify_email_code_sign_in(user)
      {:ok, token}
    else
      _ -> {:error, :invalid}
    end
  end

  defp consume(id, binding, code) do
    Repo.transaction(fn ->
      row = Repo.one(from(c in SetupChallenge, where: c.id == ^id, lock: "FOR UPDATE"))
      now = DateTime.utc_now()

      cond do
        row && is_nil(row.consumed_at) && row.attempts < 5 &&
          DateTime.after?(row.expires_at, now) &&
            Plug.Crypto.secure_compare(row.binding_hash, digest(binding)) ->
          matches = Plug.Crypto.secure_compare(row.code_hash, code_hash(binding, code))

          row =
            Repo.update!(
              Ecto.Changeset.change(row,
                attempts: row.attempts + 1,
                consumed_at: if(matches, do: now, else: nil)
              )
            )

          if matches && row.user_id, do: row, else: nil

        row && repeatable?(row, binding, now) ->
          if Plug.Crypto.secure_compare(row.code_hash, code_hash(binding, code)) do
            {:repeat, row.id}
          else
            # A wrong guess on the repeat path still counts, and closes it.
            Repo.update!(Ecto.Changeset.change(row, attempts: row.attempts + 1))
            EmailSetupRateLimit.close_redirect(row.id, repeat_deadline(row))
            nil
          end

        true ->
          nil
      end
    end)
  end

  defp repeatable?(%SetupChallenge{consumed_at: %DateTime{} = at} = row, binding, now) do
    elapsed = DateTime.diff(now, at, :millisecond)

    elapsed >= 0 and elapsed < @repeat_window_ms and DateTime.after?(row.expires_at, now) and
      Plug.Crypto.secure_compare(row.binding_hash, digest(binding))
  end

  defp repeatable?(_row, _binding, _now), do: false

  defp repeat_deadline(%SetupChallenge{consumed_at: at}),
    do: DateTime.to_unix(at, :millisecond) + @repeat_window_ms

  @doc """
  Remembers, in memory only, the redirect and session values the first redeem
  of this browser's challenge produced, so a repeat submit gets the same
  answer. Call it before the first response is returned. The values are
  bearer secrets: never log or inspect them.
  """
  def remember_redirect(%{id: id, binding: binding}, location, session)
      when is_binary(binding) and is_binary(location) and is_map(session) do
    with true <- Platform.UUID.valid?(id),
         %SetupChallenge{consumed_at: %DateTime{}} = row <- Repo.get(SetupChallenge, id),
         true <- Plug.Crypto.secure_compare(row.binding_hash, digest(binding)) do
      EmailSetupRateLimit.store_redirect(%RedeemedRedirect{
        challenge_id: id,
        binding_digest: digest(binding),
        expires_at: repeat_deadline(row),
        location: location,
        session: session
      })
    else
      _ -> :error
    end
  end

  def remember_redirect(_, _, _), do: :error

  @doc """
  The remembered redirect for this browser's challenge: `{:ok, location,
  session}`, or `:error` when there is none, it expired, the repeat path was
  closed by a wrong guess, or the binding differs. A repeat can arrive while
  the first redeem is still minting, so a missing entry is polled for up to
  `wait_ms`.
  """
  def recall_redirect(pending, wait_ms \\ 2_000)

  def recall_redirect(%{id: id, binding: binding}, wait_ms) when is_binary(binding) do
    recall(id, digest(binding), System.monotonic_time(:millisecond) + wait_ms)
  end

  def recall_redirect(_, _), do: :error

  defp recall(id, binding_digest, deadline) do
    now = System.system_time(:millisecond)

    case :ets.lookup(EmailSetupRateLimit.redirects_table(), id) do
      [{^id, expires_at, %RedeemedRedirect{} = entry}] when expires_at > now ->
        if Plug.Crypto.secure_compare(entry.binding_digest, binding_digest),
          do: {:ok, entry.location, entry.session},
          else: :error

      [_closed_or_expired] ->
        :error

      [] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(50)
          recall(id, binding_digest, deadline)
        else
          :error
        end
    end
  end

  defp deliver_code(row, email, code) do
    result =
      with true <- mail_available?(),
           %Accounts.User{} = user <-
             Repo.one(
               from(u in Accounts.User,
                 where: fragment("lower(?)", u.email) == ^email and is_nil(u.archived_at),
                 limit: 1
               )
             ),
           {:ok, identity, _passkeys} <- eligible(user),
           true <- String.downcase(String.trim(identity.email)) == email,
           {:ok, _} <- Repo.update(Ecto.Changeset.change(row, user_id: user.id)),
           {:ok, _} <-
             SystemMail.deliver(identity.email, "Your Burrow sign-in code", mail_text(code), nil) do
        :sent
      else
        _ -> :skipped
      end

    delivery_result(row, result)
  rescue
    # A supervised child can outlive a test's sandbox owner. No credential
    # is returned on a database failure, in tests or in production.
    DBConnection.OwnershipError -> delivery_result(row, :unavailable)
    DBConnection.ConnectionError -> delivery_result(row, :unavailable)
  end

  defp delivery_result(row, result),
    do:
      :telemetry.execute([:platform, :sign_in, :setup, :delivery], %{}, %{
        challenge_id: row.id,
        result: result
      })

  defp eligible(%Accounts.User{archived_at: nil, oidc_sub: sub, email: email})
       when is_binary(sub) and is_binary(email) do
    with {:ok, identity} <- PocketId.get_user(sub),
         true <- identity.disabled == false and identity.email_verified == true,
         true <-
           is_binary(identity.email) and
             String.downcase(String.trim(identity.email)) == String.downcase(String.trim(email)),
         {:ok, passkeys} <- PocketId.passkey_count(sub) do
      {:ok, identity, passkeys}
    else
      _ -> {:error, :ineligible}
    end
  end

  defp eligible(_), do: {:error, :invalid}

  # Sent after a passkey-enrolled account redeems a code. It carries no link
  # and no code, so it cannot itself be used to sign in.
  defp notify_email_code_sign_in(%Accounts.User{email: email}) do
    Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
      SystemMail.deliver(
        email,
        "New sign-in to your Burrow by email code",
        notice_text(DateTime.utc_now()),
        nil
      )
    end)
  end

  @doc false
  def notice_text(%DateTime{} = at),
    do: """
    Your Burrow account was just signed in with a code sent to this email address.

    Time: #{Calendar.strftime(DateTime.truncate(at, :second), "%Y-%m-%d %H:%M:%S UTC")}

    If this was you, there is nothing to do. You can add a passkey for the new
    device in Settings.
    If it wasn't you, tell your Burrow admin straight away.
    """

  defp digest(value), do: :crypto.hash(:sha256, value)
  defp code_hash(binding, code), do: :crypto.mac(:hmac, :sha256, binding, code)

  defp mail_text(code),
    do: """
    Your Burrow sign-in code is:

    #{code}

    Return to the SAME Burrow sign-in screen on your device and enter this code.
    It expires in 30 minutes and can be used once. No QR scan is needed.
    This is not a passkey or an invitation link. Do not share the code.
    You can add a passkey for this device after signing in.
    If you did not request this, ignore this email.
    """
end
