defmodule Platform.Meetings.CohostProfiles.Profile do
  @moduledoc """
  The install's single meeting cohost profile (task 01a22de1 stage 2).

  `name` is the install's own name for its cohost. Core supplies the word
  "cohost", so the button reads "<name> cohost on|off" and a name that
  already contains "cohost" is refused.

  `persona` and `briefing` are what the voice worker receives as
  `cohost_profile["persona"]` and `cohost_profile["episode_brief"]`. Both
  are required because the worker ignores a profile unless both are set.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @name_max 40
  @cohost_message "Leave out “cohost”; it's added for you"

  @type t :: %__MODULE__{}

  schema "meeting_cohost_profiles" do
    field(:singleton, :boolean, default: true)
    field(:name, :string)
    field(:persona, :string)
    field(:briefing, :string)

    timestamps()
  end

  @doc "Longest accepted name, in characters."
  @spec name_max() :: pos_integer()
  def name_max, do: @name_max

  @doc "The refusal shown when a name contains the word \"cohost\"."
  @spec cohost_message() :: String.t()
  def cohost_message, do: @cohost_message

  @doc false
  def changeset(%__MODULE__{} = profile, attrs) do
    profile
    |> cast(attrs, [:name, :persona, :briefing])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name, :persona, :briefing])
    |> validate_length(:name, max: @name_max)
    |> validate_change(:name, fn :name, name ->
      if String.contains?(String.downcase(name), "cohost"),
        do: [name: @cohost_message],
        else: []
    end)
    |> put_change(:singleton, true)
    |> check_constraint(:singleton, name: :meeting_cohost_profiles_singleton_true)
    |> unique_constraint(:singleton)
  end
end
