defmodule PlatformWeb.Components.Meeting.CohostFaceTest do
  use ExUnit.Case, async: true
  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PlatformWeb.Components.Meeting.AgentTile

  test "only actual voice participants get a performance view bound to their identity" do
    for voice? <- [false, true] do
      assigns = %{voice?: voice?, agent: %{id: "face-fixture", name: "Studio"}}

      html =
        rendered_to_string(~H"""
        <.agent_tile agent_participant={@agent} voice?={@voice?} cohost_face?={true} />
        """)

      faces = html |> Floki.parse_fragment!() |> Floki.find("[phx-hook=MeetingCohostFace]")
      assert length(faces) == if(voice?, do: 1, else: 0)

      if voice? do
        assert Floki.attribute(hd(faces), "data-identity") == ["face-fixture"]
        assert length(Floki.find(faces, "dialog [data-face-mouth]")) == 1
        assert Floki.find(faces, "audio, video") == []
      end
    end
  end

  # Task 01a22de1 stage 2: the face is part of the cohost feature, so a tile
  # renders it only when the caller says the install has a cohost profile.
  test "a voice tile has no face unless the caller opts in" do
    assigns = %{agent: %{id: "face-fixture", name: "Studio"}}

    html =
      rendered_to_string(~H"""
      <.agent_tile agent_participant={@agent} voice?={true} />
      """)

    assert html |> Floki.parse_fragment!() |> Floki.find("[data-face-open]") == []
  end

  test "the face names the agent as a cohost, with no product wording" do
    assigns = %{agent: %{id: "face-fixture", name: "Studio"}}

    html =
      rendered_to_string(~H"""
      <.agent_tile agent_participant={@agent} voice?={true} cohost_face?={true} />
      """)

    assert html
           |> Floki.parse_fragment!()
           |> Floki.find("[data-face-stage] svg")
           |> Floki.attribute("aria-label") ==
             ["Studio, cohost"]
  end
end
