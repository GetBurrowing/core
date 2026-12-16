defmodule PlatformWeb.ChatLive.MeetingPanelServiceStrapTest do
  @moduledoc """
  The chat-space call surface renders the fallback strap (task 01a223a2
  stage 6, review finding F5): `ChatLive` passes MeetingServiceHooks'
  assigns into `<.meeting_panel>`.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PlatformWeb.Components.Meetings.ServiceNotice

  @chat_heex Path.expand("../../../../lib/platform_web/live/chat_live.html.heex", __DIR__)

  test "chat_live passes the service assigns to the meeting panel" do
    src = File.read!(@chat_heex)
    [_, panel] = String.split(src, "<.meeting_panel", parts: 2)
    [panel | _] = String.split(panel, "/>", parts: 2)

    for name <-
          ~w(meeting_service_notices meeting_service_all meeting_status_open meeting_service) do
      assert panel =~ "#{name}={@#{name}}", "#{name} is not passed to <.meeting_panel>"
    end
  end

  test "the panel's service area renders the strap from those assigns" do
    notices = [ServiceNotice.notice(:assistant_offline)]

    html =
      render_component(&ServiceNotice.service_area/1,
        id: "meeting-service-desktop",
        notices: notices,
        all: notices,
        open: false
      )

    assert html =~ ~s(data-role="meeting-service-notice")
    assert html =~ "Meeting Assistant is offline. Ask it in chat instead."
  end
end
