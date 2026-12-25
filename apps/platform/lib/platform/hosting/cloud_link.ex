defmodule Platform.Hosting.CloudLink do
  @moduledoc """
  A hosted install's link to Burrow Cloud (task 01a22918 stage 1): polls the
  install's credit state and usage gateway token and applies it through
  `Platform.Hosting.GatewayRoute`.

  Started only when BOTH `BURROW_CLOUD_URL` and `BURROW_CLOUD_LINK_TOKEN`
  are set (`config :platform, :burrow_cloud_link`); a self-hosted or team
  install renders neither, so `start_link/1` returns `:ignore` there.

  ## Contract with Burrow Cloud

    * `GET <cloud>/api/installs/v1/link` with `authorization: Bearer <link
      token>` answers `{"agent_credits": bool, "support_credits": bool,
      "ai_usage_suspended": bool, "gateway": {"base_url": url, "token":
      "bgw_..." | null}}`.
    * `POST <cloud>/api/installs/v1/link/ack`, same bearer, with
      `{"status": "token_applied", "token_sha256_prefix": <12 hex>}` once per
      newly held token, or `{"status": "token_missing"}` while credits are on
      and no token was sent or held (the cloud then rotates one). The token
      itself is never sent back.

  The same answer carries `rollup` (task 01a23287 stage 3), applied after
  the gateway by `Platform.Rollup.Link.apply_link/1`; a newly received
  rollup token is acked with `{"status": "rollup_token_applied",
  "token_sha256_prefix": <12 hex>}`. `rollup: null` writes and sends
  nothing, and a rollup failure never changes the gateway outcome.

  It may also carry `system_mail` (task 01a284fb stage 3), the install-wide
  sender the vendor set up for this install, applied last by
  `Platform.Hosting.SystemMail.apply_link/1`. A newly held password is acked
  with `{"status": "system_mail_applied", "password_sha256_prefix": <12
  hex>}`, never the password. `system_mail: null` changes nothing, and a
  failure there never changes the gateway or rollup outcome.

  Polled every `config :platform, :burrow_cloud_link_poll_ms` (default
  300_000) and on demand (`refresh/0`, the admin panel). A 404, a timeout or
  any other failure keeps the last applied state (GatewayRoute caches it in
  the vault, so it also survives a restart) and logs a code. Requests are
  bounded at 10 s.

  ## Buying credits (task 01a29583 stage 4)

  `purchase_url/1` and `check_purchase/0` are plain functions in the caller's
  process, never through this GenServer: a cloud that answers slowly then
  holds up the one person who pressed, not the poll. The answer to
  `purchase_url/1` is a link that lets its holder buy for this install. It is
  never logged and never stored; the caller redirects to it once.

  `refresh_async/0` is for a page that opens: one more poll, unless the last one,
  whoever asked for it, began less than 10 seconds ago. That holds for the whole
  install. `refresh_after_purchase/0` is for a person who came back or pressed Check
  again; it always polls, under `Platform.TaskSupervisor`.

  A buyer may close the payment page, or go back in the browser, and then nobody says
  that something was paid. So after each link of `purchase_url/1` the interval itself is
  shorter: 10 seconds for 2 minutes, then 30 seconds, for 35 minutes at most, longer than
  a link lives. A new link starts that time anew. It is over at once when the purchase is
  credited or failed, or a poll fails. There is one timer, the regular one, set to the
  shorter time. After a restart the interval is the regular one again.

  `recheck/1` is for a page that shows a stop over an unpaid invoice: one more
  poll, now or as soon as the last one is 30 seconds old.
  """

  use GenServer

  require Logger

  alias Platform.Hosting.GatewayRoute
  alias Platform.Hosting.ReturnTo
  alias Platform.Hosting.SystemMail
  alias Platform.Rollup.Link

  @default_poll_ms 300_000
  @timeout_ms 10_000
  @recheck_ms 30_000
  @ask_ms 10_000
  # After a purchase link: {the pause between polls, until how long after the link}.
  @pace [{10_000, 120_000}, {30_000, 2_100_000}]
  @refresh_waits_ms [0, 3_000, 5_000, 7_000, 15_000]

  # ── Client API ────────────────────────────────────────────────────────

  @doc "Starts the link, or `:ignore` when the install has no Burrow Cloud link."
  def start_link(opts \\ []) do
    case settings(opts) do
      nil ->
        :ignore

      settings ->
        GenServer.start_link(__MODULE__, settings, name: Keyword.get(opts, :name, __MODULE__))
    end
  end

  @doc "Whether this install is linked (both env names set)."
  @spec configured?() :: boolean()
  def configured?, do: settings([]) != nil

  @doc """
  Poll Burrow Cloud now. `{:ok, outcome}` with outcome `:stored`,
  `:token_missing` or `:off`; `{:error, code}` on a failed poll;
  `{:error, :not_linked}` when the link is not running.
  """
  @spec refresh(GenServer.server()) :: {:ok, atom()} | {:error, atom()}
  def refresh(server \\ __MODULE__) do
    GenServer.call(server, :refresh, 3 * @timeout_ms)
  catch
    :exit, _ -> {:error, :not_linked}
  end

  @purchase_refusals %{
    "sales_off" => :sales_off,
    "install_needs_update" => :install_needs_update,
    "install_cannot_be_checked" => :install_cannot_be_checked,
    "purchase_pending" => :purchase_pending,
    "invalid_return" => :invalid_return
  }

  @type purchase_error ::
          :sales_off
          | :install_needs_update
          | :install_cannot_be_checked
          | :purchase_pending
          | :invalid_return
          | :not_linked
          | :unreachable

  @doc """
  Ask Burrow Cloud for a link where this install's admin buys credits and comes
  back to `return_to`, a path here (`Platform.Hosting.ReturnTo`; anything else is
  `:invalid_return` and sends nothing). A new link each time. NEVER log it.
  """
  @spec purchase_url(term()) :: {:ok, String.t()} | {:error, purchase_error()}
  def purchase_url(return_to) do
    with {:ok, path} <- ReturnTo.safe(return_to),
         {:ok, %{"url" => url}} when is_binary(url) <-
           purchase_post("/purchase", %{return_to: path}) do
      :abcast = GenServer.abcast(__MODULE__, :purchase_link)
      {:ok, url}
    else
      :error -> {:error, :invalid_return}
      {:error, code} -> {:error, code}
      {:ok, _no_url} -> {:error, :unreachable}
    end
  end

  @doc """
  Have Burrow Cloud ask its payment provider about this install's latest
  purchase now. Its answer is applied by the next refresh.
  """
  @spec check_purchase() :: :ok | {:error, purchase_error()}
  def check_purchase do
    with {:ok, _answer} <- purchase_post("/purchase/check", %{}), do: :ok
  end

  defp purchase_post(path, body) do
    case settings([]) do
      nil -> {:error, :not_linked}
      state -> do_purchase_post(state, path, body)
    end
  end

  defp do_purchase_post(state, path, body) do
    case Req.post(req(state), url: state.url <> "/api/installs/v1/link" <> path, json: body) do
      {:ok, %{status: 200, body: answer}} -> with {:error, _} <- decode(answer), do: unreachable()
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :not_linked}
      {:ok, %{status: status, body: answer}} when status in [409, 422] -> refused(answer)
      _ -> unreachable()
    end
  rescue
    _ -> unreachable()
  end

  defp refused(answer) do
    with {:ok, %{"error" => %{"code" => code}}} <- decode(answer),
         {:ok, reason} <- Map.fetch(@purchase_refusals, code) do
      {:error, reason}
    else
      _ -> unreachable()
    end
  end

  defp unreachable do
    log("purchase_unreachable")
    {:error, :unreachable}
  end

  @doc """
  A page opened: poll now, unless the last poll, whatever came of it, began less than 10
  seconds ago. However many pages ask, the one link process decides, so this holds for
  the whole install. The caller waits for nothing; news arrives by
  `GatewayRoute.subscribe/0`.
  """
  @spec refresh_async() :: :ok
  def refresh_async do
    :abcast = GenServer.abcast(__MODULE__, :ask)
    :ok
  end

  @doc """
  `page` shows a stop over an unpaid invoice that may be paid by now. Poll now,
  or, when the last poll, whatever came of it, began less than 30 seconds ago, once
  when they are over. The caller waits for nothing; news arrives by
  `GatewayRoute.subscribe/0`.

  However many pages ask, one poll waits. It is dropped when none of them is open
  any more, when another poll came first, or when nothing says unpaid by then; and
  it schedules no other. The one link process keeps the time, so all this holds for
  the whole install, and it is reached from a node that doesn't run it.
  """
  @spec recheck(pid()) :: :ok
  def recheck(page \\ self()) do
    :abcast = GenServer.abcast(__MODULE__, {:recheck, page})
    :ok
  end

  @doc """
  Somebody came back from paying, or pressed Check again: poll now and again
  after 3, 8, 15 and 30 seconds, until the latest purchase is credited or
  failed. That credits are ON ends nothing: for a second purchase they were on
  before. With `check: true` Burrow Cloud asks its payment provider first.
  """
  @spec refresh_after_purchase(keyword()) :: :ok
  def refresh_after_purchase(opts \\ []) do
    beside(fn ->
      if opts[:check], do: check_purchase()
      refresh_until_settled(refresh_waits())
    end)
  end

  defp refresh_until_settled([wait | waits]) do
    Process.sleep(wait)

    # Only a poll that worked: before it the state may be an earlier purchase's.
    with {:ok, _} <- refresh(),
         %{state: state} when state in [:credited, :failed] <- GatewayRoute.credit_purchase() do
      :ok
    else
      _ -> refresh_until_settled(waits)
    end
  end

  defp refresh_until_settled([]), do: :ok

  # The pauses BETWEEN the polls at 0, 3, 8, 15 and 30 seconds.
  defp refresh_waits,
    do: Application.get_env(:platform, :credit_purchase_refresh_waits_ms, @refresh_waits_ms)

  defp beside(fun) do
    _ = Task.Supervisor.start_child(Platform.TaskSupervisor, fun)
    :ok
  end

  # ── Server ────────────────────────────────────────────────────────────

  @impl GenServer
  def init(settings) do
    send(self(), :poll)

    state =
      settings
      |> Map.put(:acked, nil)
      |> Map.put(:rollup_acked, nil)
      |> Map.put(:system_mail_acked, nil)
      |> Map.put(:polled_at, nil)
      |> Map.put(:recheck, nil)
      |> Map.put(:timer, nil)
      |> Map.put(:purchase, nil)

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:refresh, _from, state) do
    {reply, state} = poll(state)
    {:reply, reply, state}
  end

  @impl GenServer
  def handle_cast({:recheck, page}, state) do
    left = if state.polled_at, do: state.polled_at + @recheck_ms - now_ms(), else: 0

    if left > 0 do
      {:noreply, recheck_later(state, page, left)}
    else
      {_reply, state} = poll(state)
      {:noreply, state}
    end
  end

  def handle_cast(:ask, state) do
    if state.polled_at && now_ms() - state.polled_at < state.ask_ms do
      {:noreply, state}
    else
      {_reply, state} = poll(state)
      {:noreply, state}
    end
  end

  # Somebody has a link to pay with. Polled first: what the latest purchase is now is
  # not the one to wait for.
  def handle_cast(:purchase_link, state) do
    case poll(%{state | purchase: nil}) do
      {{:ok, _}, state} ->
        {:noreply, set_timer(%{state | purchase: %{since: now_ms(), before: purchase()}})}

      {_error, state} ->
        {:noreply, set_timer(state)}
    end
  end

  @impl GenServer
  def handle_info(:poll, state) do
    {_reply, state} = poll(state)
    {:noreply, set_timer(state)}
  end

  def handle_info({:recheck, id}, %{recheck: %{id: id}} = state) do
    if stopped_over_invoice?() do
      {_reply, state} = poll(state)
      {:noreply, state}
    else
      {:noreply, forget_recheck(state)}
    end
  end

  # A page that waited is gone.
  def handle_info({:DOWN, ref, :process, _page, _reason}, %{recheck: %{pages: pages}} = state)
      when is_map_key(pages, ref) do
    pages = Map.delete(pages, ref)

    if pages == %{},
      do: {:noreply, forget_recheck(state)},
      else: {:noreply, put_in(state.recheck.pages, pages)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── The interval ──────────────────────────────────────────────────────

  # The one timer: whatever was set before is gone.
  defp set_timer(state) do
    if state.timer && Process.cancel_timer(state.timer) == false do
      receive do
        :poll -> :ok
      after
        0 -> :ok
      end
    end

    %{state | timer: Process.send_after(self(), :poll, pause(state))}
  end

  defp pause(%{purchase: nil} = state), do: state.poll_ms

  defp pause(%{purchase: %{since: since}} = state) do
    age = now_ms() - since

    Enum.find_value(state.pace, state.poll_ms, fn {pause, until} ->
      if age < until, do: pause
    end)
  end

  # Whether there is still a purchase to wait for after a poll. That the interval goes
  # back to the regular one doesn't wait for the next poll.
  defp follow_purchase(%{purchase: nil} = state, _reply), do: state

  defp follow_purchase(%{purchase: %{since: since, before: before}} = state, reply) do
    {_pause, until} = List.last(state.pace)
    now = purchase()
    over? = now != before and match?({_id, over} when over in [:credited, :failed], now)

    if over? or match?({:error, _}, reply) or now_ms() - since >= until,
      do: set_timer(%{state | purchase: nil}),
      else: state
  end

  defp purchase do
    with %{id: id, state: state} <- GatewayRoute.credit_purchase(), do: {id, state}
  end

  # ── One poll that waits ───────────────────────────────────────────────

  defp recheck_later(%{recheck: nil} = state, page, left) do
    id = make_ref()
    timer = Process.send_after(self(), {:recheck, id}, left)
    recheck_later(%{state | recheck: %{id: id, timer: timer, pages: %{}}}, page, left)
  end

  defp recheck_later(%{recheck: %{pages: pages}} = state, page, _left) do
    if page in Map.values(pages),
      do: state,
      else: put_in(state.recheck.pages[Process.monitor(page)], page)
  end

  defp forget_recheck(%{recheck: nil} = state), do: state

  defp forget_recheck(%{recheck: %{timer: timer, pages: pages}} = state) do
    _ = Process.cancel_timer(timer)
    Enum.each(pages, fn {ref, _page} -> Process.demonitor(ref, [:flush]) end)
    %{state | recheck: nil}
  end

  defp stopped_over_invoice? do
    GatewayRoute.entitlement().ai_usage_suspended or
      match?(%{code: :ai_usage_suspended}, GatewayRoute.last_refusal())
  end

  # ── Poll ──────────────────────────────────────────────────────────────

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp poll(state) do
    {reply, state} = do_poll(state)
    {reply, follow_purchase(state, reply)}
  end

  defp do_poll(state) do
    state = forget_recheck(%{state | polled_at: now_ms()})

    case fetch(state) do
      {:ok, link} ->
        {reply, state} = apply_gateway(state, link)
        # The rollup rides the same answer (task 01a23287 stage 3) and is
        # applied AFTER the gateway, in its own step: whatever it does, the
        # gateway's outcome above is the reply.
        # The sender rides it too (task 01a284fb stage 3), last and
        # isolated the same way.
        {reply, state |> apply_rollup(link) |> apply_system_mail(link)}

      {:error, code} ->
        log(code)
        {{:error, code}, state}
    end
  end

  defp apply_gateway(state, link) do
    case GatewayRoute.apply_link(link) do
      {:ok, {:stored, fp}} ->
        # The 50%/90% agent usage notices (task 01a22e24 stage 3),
        # throttled and off this process.
        _ = Platform.Hosting.UsageNotices.maybe_check()
        {{:ok, :stored}, ack_stored(state, fp)}

      {:ok, :token_missing} ->
        _ = ack(state, %{status: "token_missing"})
        {{:ok, :token_missing}, %{state | acked: nil}}

      {:ok, :off} ->
        {{:ok, :off}, %{state | acked: nil}}

      {:error, code} ->
        log(code)
        {{:error, code}, state}
    end
  end

  # `rollup: null` on a never-linked install writes nothing and sends
  # nothing (`Platform.Rollup.Link.apply_link/1`). A token received in this
  # answer is acked once by its sha256 prefix, as `ack_stored/2` does for
  # the gateway token. Any failure here is logged and changes nothing else.
  defp apply_rollup(state, link) do
    case Link.apply_link(link) do
      {:ok, {role, fp}} ->
        _ = Platform.Rollup.Supervision.ensure_started(role)
        ack_rollup(state, fp)

      {:ok, _none_or_cleared} ->
        %{state | rollup_acked: nil}

      {:error, code} ->
        log("rollup_#{code}")
        state
    end
  rescue
    _ ->
      log("rollup_failed")
      state
  end

  # `system_mail: null` (or an older cloud) changes nothing and sends
  # nothing. A held password is acked once by its sha256 prefix. Any failure
  # here is logged by code and changes nothing else.
  defp apply_system_mail(state, link) do
    case SystemMail.apply_link(link) do
      {:ok, {held, fp}} when held in [:stored, :held] ->
        ack_system_mail(state, fp)

      {:ok, :unchanged} ->
        state

      {:ok, :password_missing} ->
        log("system_mail_password_missing")
        state

      {:error, code} ->
        log("system_mail_#{code}")
        state
    end
  rescue
    _ ->
      log("system_mail_failed")
      state
  end

  defp ack_system_mail(%{system_mail_acked: fp} = state, fp), do: state

  defp ack_system_mail(state, fp) do
    case ack(state, %{status: "system_mail_applied", password_sha256_prefix: fp}) do
      :ok -> %{state | system_mail_acked: fp}
      :error -> state
    end
  end

  defp ack_rollup(state, nil), do: state
  defp ack_rollup(%{rollup_acked: fp} = state, fp), do: state

  defp ack_rollup(state, fp) do
    case ack(state, %{status: "rollup_token_applied", token_sha256_prefix: fp}) do
      :ok -> %{state | rollup_acked: fp}
      :error -> state
    end
  end

  defp fetch(state) do
    case Req.get(req(state), url: state.url <> "/api/installs/v1/link") do
      {:ok, %{status: 200, body: body}} -> decode(body)
      {:ok, %{status: 404}} -> {:error, :link_not_found}
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :link_unauthorized}
      {:ok, %{status: _}} -> {:error, :link_error}
      {:error, _} -> {:error, :link_unreachable}
    end
  rescue
    _ -> {:error, :link_unreachable}
  end

  defp decode(%{} = body), do: {:ok, body}

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :link_malformed}
    end
  end

  defp decode(_), do: {:error, :link_malformed}

  defp ack_stored(%{acked: fp} = state, fp), do: state

  defp ack_stored(state, fp) do
    case ack(state, %{status: "token_applied", token_sha256_prefix: fp}) do
      :ok -> %{state | acked: fp}
      :error -> state
    end
  end

  defp ack(state, body) do
    case Req.post(req(state), url: state.url <> "/api/installs/v1/link/ack", json: body) do
      {:ok, %{status: status}} when status in 200..299 ->
        :ok

      _ ->
        log(:ack_failed)
        :error
    end
  rescue
    _ ->
      log(:ack_failed)
      :error
  end

  defp req(state) do
    [
      retry: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms],
      headers: [{"authorization", "Bearer " <> state.token}]
    ]
    |> Keyword.merge(Application.get_env(:platform, :burrow_cloud_link_req_options, []))
    |> Req.new()
  end

  defp log(code), do: Logger.warning("[hosting] cloud_link #{code}")

  defp settings(opts) do
    cfg = Keyword.get(opts, :config) || Application.get_env(:platform, :burrow_cloud_link) || []
    url = present(cfg[:url])
    token = present(cfg[:token])

    if url && token do
      %{
        url: String.trim_trailing(url, "/"),
        token: token,
        poll_ms:
          Keyword.get(opts, :poll_ms) ||
            Application.get_env(:platform, :burrow_cloud_link_poll_ms, @default_poll_ms),
        ask_ms: Keyword.get(opts, :ask_ms, @ask_ms),
        pace: Keyword.get(opts, :pace, @pace)
      }
    end
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: String.trim(value)
  end

  defp present(_), do: nil
end
