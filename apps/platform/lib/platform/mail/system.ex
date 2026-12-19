defmodule Platform.Mail.System do
  @moduledoc """
  The install-wide transactional sender: the install speaking as itself, for
  invites and (later) sign-in mail.

  It exists apart from agent mail accounts (`Platform.Mail.Account`) because
  the two answer different questions. An agent account is a per-agent
  identity that people configure: its own address, relay and Vault secret,
  its own sent folder and receipts. A sign-in or invite email has no agent
  behind it; it must come from one stable address the operator chose at
  install time, and it must not depend on any agent having mail set up.

  It is OFF until configured. `configured?/0` is false while
  `SYSTEM_SMTP_HOST` is unset (and, on a linked hosted install, no sender
  is held from the link; see below), and `deliver/4` then returns
  `{:error, :not_configured}` and sends nothing, so callers can offer a
  manual fallback (the invite link slip) on an install without a relay.

  Configuration is read in `config/runtime.exs` from `SYSTEM_MAIL_FROM`,
  `SYSTEM_SMTP_HOST`, `SYSTEM_SMTP_PORT`, `SYSTEM_SMTP_USERNAME`,
  `SYSTEM_SMTP_PASSWORD` and `SYSTEM_SMTP_TLS` (`tls`, `starttls` or `none`,
  the same vocabulary as an account's `smtp_tls`; default `starttls`) into
  `config :platform, Platform.Mail.System`.

  ## A sender delivered over the Burrow Cloud link (task 01a284fb stage 3)

  A hosted install may instead hold a sender the vendor set up for it,
  delivered over `Platform.Hosting.CloudLink` and kept in an encrypted vault
  row by `Platform.Hosting.SystemMail`. Precedence: the env above first
  (`SYSTEM_SMTP_HOST` set means the env sender, whole); otherwise, ONLY when
  the install is linked (`CloudLink.configured?/0`), the stored sender. A
  self-hosted install (no link) behaves exactly as without this: a stored
  row is never read. The stored sender is read from the vault, never from
  the network, so sending works while Burrow Cloud is down, and the message
  goes straight from the install to the stored relay.

  When the link answer names an SES configuration set (task 01a28769), each
  message through the stored sender carries an `X-SES-CONFIGURATION-SET`
  header with that name, so the vendor can attribute sends per install. With
  no set named (an older cloud, the env sender, a self-hosted install) no
  header is added and the message is exactly as before.

  No second adapter: the message goes through `Platform.Mail.Mailer` with
  the relay settings passed as `deliver/2` overrides, exactly as
  `Platform.Mail.Deliverer` does for an account. Unlike the Deliverer this
  writes no `Platform.Mail.Delivery` row: there is no mailbox to file it in.

  `deliver/4` never raises: it returns `{:ok, receipt}` or `{:error, reason}`
  and logs the failure (reason only, never the recipient or the body).
  """
  require Logger

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.SystemMail, as: LinkedSender
  alias Platform.Mail.Mailer
  alias Swoosh.Email

  @type result :: {:ok, term()} | {:error, term()}

  @doc """
  True when an install-wide SMTP relay is configured: by env, or (linked
  installs only) by the sender held from the Burrow Cloud link.
  """
  @spec configured?() :: boolean()
  def configured?, do: present?(settings()[:host])

  @doc """
  Send one email from the install. `html_body` may be nil for a plain-text
  message.
  """
  @spec deliver(String.t(), String.t(), String.t(), String.t() | nil) :: result()
  def deliver(to, subject, text_body, html_body) do
    cfg = settings()

    cond do
      not present?(cfg[:host]) ->
        {:error, :not_configured}

      not present?(cfg[:from]) ->
        Logger.warning("mail.system.deliver_failed reason=no_from")
        {:error, :no_from}

      true ->
        send_mail(cfg, to, subject, text_body, html_body)
    end
  rescue
    exception ->
      Logger.warning("mail.system.deliver_failed reason=raised #{inspect(exception.__struct__)}")
      {:error, {:raised, Exception.message(exception)}}
  catch
    kind, reason ->
      Logger.warning("mail.system.deliver_failed reason=#{kind}")
      {:error, {kind, reason}}
  end

  defp send_mail(cfg, to, subject, text_body, html_body) do
    email =
      Email.new()
      |> Email.from(parse_from(cfg[:from]))
      |> Email.to(to)
      |> Email.subject(subject)
      |> Email.text_body(text_body)
      |> maybe_html(html_body)
      |> maybe_configuration_set(cfg[:configuration_set])

    case Mailer.deliver(email, relay_config(cfg)) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        Logger.warning("mail.system.deliver_failed reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  defp maybe_html(email, html) when is_binary(html) and html != "",
    do: Email.html_body(email, html)

  defp maybe_html(email, _), do: email

  # The only source of the name today is `Platform.Hosting.SystemMail`, which
  # validates it before storing it; this re-checks only that it is non-blank.
  # Any future second source of the name must go through the same name check
  # as `Platform.Hosting.SystemMail.fields/2` (the SES set-name regex), so a
  # CR/LF never reaches a header.
  defp maybe_configuration_set(email, name) when is_binary(name) do
    if String.trim(name) == "",
      do: email,
      else: Email.header(email, "X-SES-CONFIGURATION-SET", name)
  end

  defp maybe_configuration_set(email, _), do: email

  # "Burrow <noreply@x>" -> {"Burrow", "noreply@x"}; a bare address stays bare.
  defp parse_from(from) do
    case Regex.run(~r/^\s*"?([^"<]*?)"?\s*<([^>]+)>\s*$/, from) do
      [_, "", address] -> String.trim(address)
      [_, name, address] -> {name, String.trim(address)}
      _ -> String.trim(from)
    end
  end

  # Same shape as `Platform.Mail.Deliverer.relay_config/2`.
  defp relay_config(cfg) do
    host = cfg[:host]
    tls = tls_mode(cfg)

    base = [
      relay: host,
      port: port(cfg, tls),
      no_mx_lookups: true,
      retries: 0
    ]

    tls_opts =
      case tls do
        "tls" -> [ssl: true, tls: :never, sockopts: tls_options(host)]
        "starttls" -> [ssl: false, tls: :always, tls_options: tls_options(host)]
        _ -> [ssl: false, tls: :never]
      end

    username = cfg[:username]
    password = cfg[:password]

    auth =
      if present?(username) and is_binary(password) do
        [auth: :always, username: username, password: password]
      else
        [auth: :never]
      end

    base ++ tls_opts ++ auth
  end

  defp tls_mode(cfg) do
    case cfg[:tls] do
      mode when mode in ["tls", "starttls", "none"] -> mode
      _ -> "starttls"
    end
  end

  defp port(cfg, tls) do
    case cfg[:port] do
      port when is_integer(port) -> port
      _ -> default_port(tls)
    end
  end

  defp default_port("tls"), do: 465
  defp default_port("starttls"), do: 587
  defp default_port(_), do: 25

  defp tls_options(host) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: String.to_charlist(host),
      depth: 99,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end

  # Env first, whole; the link's sender only on a linked install with no env
  # sender. Read per call, from config and the vault (cached), never the
  # network.
  defp settings do
    env = Application.get_env(:platform, __MODULE__, [])

    cond do
      present?(Keyword.get(env, :host)) -> env
      CloudLink.configured?() -> LinkedSender.relay_settings() || env
      true -> env
    end
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
