defmodule Platform.Meetings.CohostProfileTest do
  use ExUnit.Case, async: true

  alias Platform.Meetings.CohostProfile
  alias Platform.Meetings.CohostProfiles.Profile

  @studio %Profile{name: "Studio", persona: "Studio persona.", briefing: "Studio briefing."}

  test "ordinary invitations carry no cohost instructions" do
    for value <- [nil, false, "true", %{}] do
      assert CohostProfile.invitation_options(value, @studio) == []
    end
  end

  test "the toggle alone applies nothing when the install has no profile" do
    assert CohostProfile.invitation_options(true, nil) == []
  end

  test "the toggle with a profile sends that profile's persona and briefing" do
    assert CohostProfile.invitation_options(true, @studio) == [
             mode: "show_cohost",
             cohost_profile: %{
               "persona" => "Studio persona.",
               "episode_brief" => "Studio briefing."
             }
           ]
  end
end
