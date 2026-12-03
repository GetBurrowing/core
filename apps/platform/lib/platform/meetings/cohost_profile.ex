defmodule Platform.Meetings.CohostProfile do
  @moduledoc """
  The invitation options that turn an agent invite into a cohost invite.

  The profile is install data (`Platform.Meetings.CohostProfiles`, task
  01a22de1 stage 2), not a file compiled into core. The voice worker reads
  `cohost_profile["persona"]` and `cohost_profile["episode_brief"]`, and its
  agent keys on the `"show_cohost"` mode string, so both stay as they are.
  """

  alias Platform.Meetings.CohostProfiles.Profile

  @doc """
  `[]` unless the cohost toggle is on AND the install has a profile;
  otherwise the mode and the profile's persona and briefing.
  """
  @spec invitation_options(boolean() | nil, Profile.t() | nil) :: keyword()
  def invitation_options(true, %Profile{} = profile) do
    [
      mode: "show_cohost",
      cohost_profile: %{"persona" => profile.persona, "episode_brief" => profile.briefing}
    ]
  end

  def invitation_options(_enabled?, _profile), do: []
end
