defmodule Platform.SpaceGoalFixtures do
  @moduledoc """
  Goal fixtures that bypass `Platform.SpaceGoals`, for tests about something
  else that need a space to be the agents rail space.
  """

  alias Platform.Chat.Space
  alias Platform.Repo
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Setting

  @doc """
  Give a space that carries goal text an hourly settings row and make it the
  rail space, unless there is one already. Returns the space; a space without
  a goal is returned untouched.
  """
  def rail!(%Space{goal: goal} = space) when is_binary(goal) and goal != "" do
    unless SpaceGoals.rail_space() do
      Repo.insert!(%Setting{space_id: space.id, mode: :every, every_minutes: 60, rail: true})
    end

    space
  end

  def rail!(%Space{} = space), do: space
end
