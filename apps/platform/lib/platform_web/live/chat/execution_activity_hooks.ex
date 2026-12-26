defmodule PlatformWeb.ChatLive.ExecutionActivityHooks do
  @moduledoc """
  Keeps execution-space activity on the same server projection as Tasks.

  `PlatformWeb.ExecutionActivity` decides when it is read; this module says
  which task (the one the open space belongs to) and who may see it.
  """
  @behaviour PlatformWeb.ExecutionActivity

  import Phoenix.LiveView
  import Phoenix.Component
  alias PlatformWeb.ExecutionActivity

  def attach(socket) do
    # `ShellLive`'s on_mount subscribed a page; an embedded chat has no shell.
    # Twice on one pid would deliver every board event twice.
    if connected?(socket) and socket.assigns[:embedded] == true,
      do: Platform.Tasks.subscribe_board()

    socket
    |> assign(:chat_execution_activity, nil)
    |> ExecutionActivity.attach(__MODULE__)
    |> ExecutionActivity.follow(task_id(socket.assigns[:active_space]))
    |> attach_hook(:execution_activity, :handle_info, &info/2)
    |> PlatformWeb.ChatLive.PresenceHooks.attach()
  end

  @doc """
  Every write of `:active_space` comes through here, the same space again
  included (a rename). Only another task starts over.
  """
  def assign_space(socket, space) do
    socket = assign(socket, :active_space, space)
    id = task_id(space)

    if id == ExecutionActivity.following(socket),
      do: socket,
      else: ExecutionActivity.follow(socket, id)
  end

  @doc "The viewer's access changed: ask again now."
  def access_changed(socket) do
    if ExecutionActivity.following(socket),
      do: ExecutionActivity.reload(socket),
      else: socket
  end

  @impl ExecutionActivity
  def tasks(socket) do
    id = ExecutionActivity.following(socket)

    if readable?(socket.assigns[:access_scope], id),
      do: List.wrap(Platform.Tasks.get_task_record(id)),
      else: []
  end

  @impl ExecutionActivity
  def show(socket, statuses) do
    id = ExecutionActivity.following(socket)
    assign(socket, :chat_execution_activity, id && statuses[id])
  end

  defp task_id(%{metadata: %{"task_id" => id}}) do
    if Platform.UUID.valid?(id), do: id
  end

  defp task_id(_space), do: nil

  defp readable?(%Platform.Access.Scope{} = scope, id),
    do: Platform.Access.can?(scope, "tasks.read", {:task, id})

  defp readable?(_, _), do: false

  defp info({evt, _} = message, socket)
       when evt in [:runtime_event, :blocker_verification_requested],
       do: {:halt, ExecutionActivity.event(socket, message)}

  # Others read these too (the shell's badge, the page), so they go on.
  defp info(message, socket), do: {:cont, ExecutionActivity.event(socket, message)}
end
