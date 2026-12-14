defmodule Platform.AgentHost.SignInNotices do
  @moduledoc """
  The sign-in renewal notice (task 01a27560 stage 3): one Inbox row, plus a
  push, to each root-org admin (`Platform.Accounts.install_admins/0`) when a
  native agent's Claude sign-in that worked has failed, so someone who can
  renew it learns that it needs renewing. Members get nothing. The shape
  mirrors `Platform.Updates.HoldNotices`; the dedupe does not.

  `Platform.AgentHost.Reconciler` calls `deliver/1` on a transition into
  `needs_login` whose detail is `auth_error` (a credential that worked and
  then failed), and from every inventory that reports an agent that way;
  it calls `resolve/1` on a transition out of `needs_login` to `running`, and
  from every inventory that reports the agent `running`. First-run login
  steps (`login`, `login_method`, `login_url`, `not_logged_in`,
  `device_code`) are setup, not expiry, and never reach here.

    * **Once per episode.** An admin who already holds a live (undismissed)
      row for the agent (`Platform.Inbox.active_source_row?/3`) is skipped.
      That reads the rows themselves, so a repeated report, a host
      reconnect's inventory, a restart or a second node cannot send twice.
    * **The episode ends on renewal.** `resolve/1` dismisses the agent's
      rows for everyone who holds one (`Platform.Inbox.dismiss_by_source/4`),
      so the next expiry is a new episode and notifies again.

  The row is listed on open (`Platform.Inbox.action_kinds/0`): opening it is
  reading it, and the renewal clears it. An admin who dismisses it by hand
  mid-episode may be sent it again by a later report of the same episode.

  An admin added mid-episode is not sent it. The row only points at the
  existing sign-in screen; nothing from a login flow (a URL, a code) is ever
  placed in it. Never raises: a failed emit logs a warning without names.
  """

  require Logger

  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Inbox
  alias Platform.Repo
  alias PlatformWeb.Components.ReplyFailureRow

  @kind "agent_sign_in_expired"
  @source_type "agent_sign_in"

  @doc "The Inbox kind of the notice."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc "The Inbox source type of the notice (its source id is the agent id)."
  @spec source_type() :: String.t()
  def source_type, do: @source_type

  @doc "The notice's title for an agent named `name`."
  @spec title(String.t()) :: String.t()
  def title(name), do: "#{name}'s AI sign-in needs renewing"

  @doc "The notice's body for an agent named `name`."
  @spec body(String.t()) :: String.t()
  def body(name) do
    "#{name} can't answer messages until its Claude sign-in is renewed. " <>
      "People who message it are told it can't reply."
  end

  @doc """
  Send the notice for `agent_id` to every install admin who does not already
  hold a live row for it. Returns the number of admins sent a new row.
  """
  @spec deliver(binary()) :: non_neg_integer()
  def deliver(agent_id) when is_binary(agent_id) do
    case load(agent_id) do
      %Agent{} = agent ->
        Accounts.install_admins()
        |> Enum.reject(&Inbox.active_source_row?(&1.id, @source_type, agent.id))
        |> Enum.count(&emit(&1.id, agent))

      nil ->
        0
    end
  rescue
    error ->
      Logger.warning("[AgentHost.SignInNotices] deliver failed: #{inspect(error.__struct__)}")
      0
  end

  def deliver(_agent_id), do: 0

  @doc """
  End the episode for `agent_id`: dismiss its live rows for everyone who
  holds one. Returns the number of rows dismissed.
  """
  @spec resolve(binary()) :: non_neg_integer()
  def resolve(agent_id) when is_binary(agent_id) do
    if Platform.UUID.valid?(agent_id) do
      @source_type
      |> Inbox.user_ids_for_source(agent_id)
      |> Enum.reduce(0, fn user_id, acc ->
        {:ok, count} = Inbox.dismiss_by_source(user_id, @source_type, agent_id, kind: @kind)
        acc + count
      end)
    else
      0
    end
  rescue
    error ->
      Logger.warning("[AgentHost.SignInNotices] resolve failed: #{inspect(error.__struct__)}")
      0
  end

  def resolve(_agent_id), do: 0

  defp load(agent_id) do
    if Platform.UUID.valid?(agent_id), do: Repo.get(Agent, agent_id)
  end

  defp emit(admin_id, %Agent{} = agent) do
    case Inbox.emit(%{
           user_id: admin_id,
           kind: @kind,
           source_type: @source_type,
           source_id: agent.id,
           title: title(agent.name),
           body: body(agent.name),
           url: ReplyFailureRow.action_path("needs_login", agent)
         }) do
      {:ok, _item} ->
        true

      {:error, reason} ->
        reason = if is_atom(reason), do: reason, else: :invalid
        Logger.warning("[AgentHost.SignInNotices] notice not sent error=#{reason}")
        false
    end
  end
end
