defmodule PlatformWeb.DevMeetingEvidenceController do
  @moduledoc """
  Dev-only HTTP endpoints to seed/clear MeetingState for the logged-in
  dev user so an evidence-capture script can drive the shell's
  `@meeting_active` flag without spinning up a real LiveKit room.

  Used by `tmp/<task-slug>-stage<n>/cdp_evidence.py` to flip
  `#meeting-watchdog` between absent (no meeting) and present (meeting
  active) across non-meeting routes. Gated behind `Mix.env() == :dev`
  in the router; not compiled out, but unreachable in prod because the
  route isn't registered.
  """
  use PlatformWeb, :controller

  alias Platform.Meetings.State, as: MeetingState

  def join(conn, params) do
    case get_session(conn, :current_user_id) do
      nil ->
        send_resp(conn, 401, "no current_user_id in session — visit /dev/login first")

      user_id ->
        space_id = Map.get(params, "space_id") || "00000000-0000-0000-0000-000000000000"
        space_name = Map.get(params, "space_name") || "Dev Evidence Space"
        space_slug = Map.get(params, "space_slug") || "dev-evidence-space"
        # `kind=chat_call` / `kind=dm_call` seeds a chat or DM call, which has
        # no meeting slug (task 01a2ba9f stage 1); the default stays a meeting.
        kind = call_kind(Map.get(params, "kind"))

        meeting_slug =
          if kind == :meeting,
            do: Map.get(params, "meeting_slug") || "dev-evidence-meeting"

        :ok =
          MeetingState.broadcast_joined(
            user_id,
            space_id,
            space_name,
            space_slug,
            meeting_slug,
            kind
          )

        json(conn, %{
          status: "ok",
          user_id: user_id,
          space_id: space_id,
          meeting_slug: meeting_slug,
          call_kind: kind
        })
    end
  end

  def leave(conn, _params) do
    case get_session(conn, :current_user_id) do
      nil ->
        send_resp(conn, 401, "no current_user_id in session — visit /dev/login first")

      user_id ->
        :ok = MeetingState.broadcast_left(user_id)
        json(conn, %{status: "ok", user_id: user_id})
    end
  end

  # Task 01a2ba9f stage 2: drive the strip's microphone line without a
  # device. `mic=false` mutes; `native=mic` / `native=nomic` stands in for the
  # iOS native call (with / without page mic control); `pending=true` is a
  # native toggle the call has not confirmed yet.
  def media(conn, params) do
    case get_session(conn, :current_user_id) do
      nil ->
        send_resp(conn, 401, "no current_user_id in session — visit /dev/login first")

      user_id ->
        native =
          case Map.get(params, "native") do
            "mic" -> %{mic: true, camera: false, active_speakers: true}
            "nomic" -> %{mic: false, camera: false, active_speakers: true}
            _ -> nil
          end

        attrs =
          %{mic_enabled: Map.get(params, "mic") != "false", camera_enabled: false}
          |> then(fn a -> if native, do: Map.put(a, :native, native), else: a end)
          |> then(fn a ->
            if native, do: Map.put(a, :mic_pending, Map.get(params, "pending") == "true"), else: a
          end)

        :ok = MeetingState.broadcast_media_state(user_id, attrs)
        json(conn, %{status: "ok", user_id: user_id})
    end
  end

  defp call_kind("chat_call"), do: :chat_call
  defp call_kind("dm_call"), do: :dm_call
  defp call_kind(_), do: :meeting
end
