defmodule Platform.Hosting.UsageNotices do
  @moduledoc """
  The 50% and 90% monthly agent usage notices (task 01a22e24 stage 3).

  `check/1` reads the usage gateway's `GET /balance` `used_pct` and, the
  FIRST time this billing period it is at or past 50 or 90, pushes one
  notification to each install admin (`Platform.Notifications.fan_out_to_user/3`).
  When a single read crosses both at once, both markers are written and
  only the 90% notice goes out: one push, the one that matters.

  Dedupe is one `agent_usage_notices` row per (period_start, threshold),
  inserted with ON CONFLICT DO NOTHING, so two nodes or two polls cannot
  both notify. The period is the gateway's UTC month (`period_start` when
  the answer carries one, else the first day of the current UTC month).

  Called after the Burrow Cloud link polls and at most once per 60 s after
  relay calls (`maybe_check/0`). Copy is the design canvas's
  (01a22e27-fbb4-7000-b7a3-eb3fb365b8de); stage 4 owns rendering.
  """

  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Platform.Repo
  alias Platform.Tenancy.{Org, OrgMembership}

  @primary_key {:id, :binary_id, autogenerate: true}
  @thresholds [90, 50]
  @throttle_ms 60_000
  @throttle_key {__MODULE__, :last_check}

  schema "agent_usage_notices" do
    field(:period_start, :date)
    field(:threshold, :integer)
    field(:used_pct, :integer)
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  Read the balance and notify on a first crossing. Options (tests):
  `:balance` (a zero-arity fun returning `{:ok, map}` / `{:error, _}`,
  default `Platform.Hosting.AgentUsage.balance/0`), `:notify` (a
  `(user_id, payload) -> any` fun, default
  `Platform.Notifications.fan_out_to_user/3`), `:today` (a `Date`).

  Returns `{:ok, [threshold notified]}` or `{:error, reason}`.
  """
  @spec check(keyword()) :: {:ok, [50 | 90]} | {:error, term()}
  def check(opts \\ []) do
    balance = Keyword.get(opts, :balance, &Platform.Hosting.AgentUsage.balance/0)

    case balance.() do
      {:ok, %{"used_pct" => pct} = answer} when is_integer(pct) ->
        period = period_start(answer, Keyword.get(opts, :today, Date.utc_today()))
        crossed = Enum.filter(@thresholds, &(pct >= &1))
        fresh = Enum.filter(crossed, &claim(period, &1, pct))

        case fresh do
          [] ->
            {:ok, []}

          [highest | _] ->
            notify_admins(highest, pct, answer, opts)
            {:ok, [highest]}
        end

      {:ok, _} ->
        {:error, :no_used_pct}

      {:error, _} = error ->
        error
    end
  rescue
    # Run in a TaskSupervisor child (`maybe_check/0`): under an async test's
    # manual sandbox it has no connection; the notice is best-effort.
    DBConnection.OwnershipError ->
      {:error, :no_connection}

    error ->
      Logger.warning("[hosting] usage_notices check_failed #{inspect(error.__struct__)}")
      {:error, :check_failed}
  end

  @doc """
  `check/0` at most once per 60 s per node, off the caller's process.
  For the relay's request path.
  """
  @spec maybe_check() :: :ok
  def maybe_check do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@throttle_key, nil) do
      at when is_integer(at) and now - at < @throttle_ms ->
        :ok

      _ ->
        :persistent_term.put(@throttle_key, now)

        if Application.get_env(:platform, :usage_notices_async, true) do
          _ = Task.Supervisor.start_child(Platform.TaskSupervisor, fn -> check() end)
        else
          _ = check()
        end

        :ok
    end
  end

  @doc """
  Tell the install admins that the agent `name` is paused until one of them resumes it
  (`Platform.Hosting.AgentPause`, which calls this once per such pause). Off the
  caller's process: a model call waits for its answer. `:agent_paused_notify` is for
  tests.
  """
  @spec agent_paused(String.t()) :: :ok
  def agent_paused(name) do
    payload = %{
      title: "Agent usage",
      body: "#{name} is paused until you resume it.",
      url: "/admin#agent-usage"
    }

    tell = fn ->
      notify =
        Application.get_env(
          :platform,
          :agent_paused_notify,
          &Platform.Notifications.fan_out_to_user/2
        )

      Enum.each(admin_user_ids(), &notify.(&1, payload))
    end

    if Application.get_env(:platform, :usage_notices_async, true),
      do: Task.Supervisor.start_child(Platform.TaskSupervisor, tell),
      else: tell.()

    :ok
  end

  @doc "Test seam: forget the throttle."
  @spec reset_throttle() :: :ok
  def reset_throttle do
    _ = :persistent_term.erase(@throttle_key)
    :ok
  end

  @doc """
  The notice text for `threshold`, verbatim from canvas 01a22e21 rev 11
  ("Warnings before a stop", postpaid). At 90% the admin's fix follows:
  the ceiling line when the limit is already at the owner's ceiling (Raise
  limit is otherwise the action the notice opens).
  """
  @spec line(50 | 90, map()) :: String.t()
  def line(50, %{"monthly_limit_millicredits" => limit}) when is_integer(limit),
    do: "This install has used 50% of its #{money(limit)} monthly limit."

  def line(90, %{"monthly_limit_millicredits" => limit} = answer) when is_integer(limit) do
    "This install has used 90% of its #{money(limit)} monthly limit. " <>
      "Agents stop at #{money(limit)}." <> ceiling_tail(answer)
  end

  def line(threshold, _answer), do: "This install has used #{threshold}% of its monthly limit."

  defp ceiling_tail(%{"monthly_limit_millicredits" => limit, "ceiling_millicredits" => ceiling})
       when is_integer(ceiling) and limit >= ceiling do
    " Your limit is at the #{money(ceiling)} ceiling set by the install's owner. Ask the owner " <>
      "to raise it on the install-status page; the link is in the email they got when the " <>
      "install was set up."
  end

  defp ceiling_tail(_answer), do: ""

  defp money(millicredits) do
    cur = Application.get_env(:platform, :agent_usage_currency, "$")

    if rem(millicredits, 1000) == 0,
      do: cur <> Integer.to_string(div(millicredits, 1000)),
      else: cur <> :erlang.float_to_binary(millicredits / 1000, decimals: 2)
  end

  defp claim(period, threshold, pct) do
    now = DateTime.utc_now()

    {count, _} =
      Repo.insert_all(
        __MODULE__,
        [%{period_start: period, threshold: threshold, used_pct: pct, inserted_at: now}],
        on_conflict: :nothing,
        conflict_target: [:period_start, :threshold]
      )

    count == 1
  end

  defp period_start(%{"period_start" => iso}, today) when is_binary(iso) do
    case Date.from_iso8601(iso) do
      {:ok, date} -> date
      _ -> Date.beginning_of_month(today)
    end
  end

  defp period_start(_answer, today), do: Date.beginning_of_month(today)

  defp notify_admins(threshold, pct, answer, opts) do
    notify =
      Keyword.get(opts, :notify, fn user_id, payload ->
        Platform.Notifications.fan_out_to_user(user_id, payload)
      end)

    payload = %{
      title: "Agent usage",
      # Raise limit, or the ceiling line, lives on the admin panel.
      body: line(threshold, answer),
      url: "/admin#agent-usage"
    }

    Logger.info("[hosting] usage_notices threshold=#{threshold} used_pct=#{pct}")
    Enum.each(admin_user_ids(), &notify.(&1, payload))
  end

  # Root-org admins, as `Platform.Accounts.ExternalAdmissionNotifier` reads them.
  defp admin_user_ids do
    Repo.all(
      from(m in OrgMembership,
        join: o in Org,
        on: o.id == m.org_id,
        where: m.role == "admin" and is_nil(o.parent_org_id),
        distinct: true,
        select: m.user_id
      )
    )
  end
end
