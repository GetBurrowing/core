defmodule Platform.SpaceGoals.Policy do
  @moduledoc """
  The `install_space_goal_settings` singleton: which PEOPLE may set, change
  and clear the goal of a space they are in. Same pattern as
  `Platform.Agents.AddPolicy` (one row, a DB CHECK, no seeded row), with the
  opposite default and an audit row per change.

    * `"admins"` (the default): install admins only.
    * `"everyone"`: every member of this install, never a guest.

  The rules for agents do not depend on it. The decision itself is in
  `Platform.SpaceGoals`, which reads this inside every write, so a change
  holds from the next write on. Changing it touches no goal: one a member set
  under `"everyone"` keeps running after a switch back.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Platform.Access
  alias Platform.Accounts.User
  alias Platform.Audit
  alias Platform.Repo

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @values ~w(admins everyone)
  @default "admins"

  @type t :: %__MODULE__{}
  @type who_can_set :: String.t()

  schema "install_space_goal_settings" do
    field(:singleton, :boolean, default: true)
    field(:who_can_set, :string, default: @default)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The accepted `who_can_set` values."
  @spec values() :: [who_can_set()]
  def values, do: @values

  @doc """
  Which people may set a goal, read fresh. `"admins"` when there is no row,
  and when the setting cannot be read: a fault must not widen who may write.
  """
  @spec get() :: who_can_set()
  def get do
    # A savepoint, so that a failed read does not abort the caller's
    # transaction.
    opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []

    case Repo.one(from(s in __MODULE__, limit: 1, select: s.who_can_set), opts) do
      "everyone" -> "everyone"
      _ -> @default
    end
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("[space_goals] policy read failed, using #{@default}: #{inspect(error)}")
      @default
  end

  @doc """
  Set which people may set a goal. Install (root) admin only; upserts the
  singleton. The change and its audit row commit together; saving the value it
  already has writes neither. A change is told on `Platform.SpaceGoals.topic/0`
  as `:space_goal_policy_changed`, for pages that say who may.
  """
  @spec update(User.t() | term(), map()) ::
          {:ok, t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update(%User{id: user_id} = actor, attrs) do
    with :ok <- Access.authorize_install(actor) do
      Repo.transaction(fn ->
        # Two admins saving at once: the second sees the first's value.
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
          "install_space_goal_settings"
        ])

        stored = Repo.one(from(s in __MODULE__, limit: 1)) || %__MODULE__{}
        changeset = changeset(stored, attrs)

        with %{valid?: true, changes: changes} when changes != %{} <- changeset,
             {:ok, saved} <- Repo.insert_or_update(changeset),
             {:ok, _event} <- audit(user_id, stored.who_can_set, saved) do
          {:changed, saved}
        else
          {:error, reason} -> Repo.rollback(reason)
          %Ecto.Changeset{valid?: false} -> Repo.rollback(changeset)
          %Ecto.Changeset{} -> {:same, stored}
        end
      end)
      |> case do
        {:ok, {:changed, saved}} ->
          Phoenix.PubSub.broadcast(
            Platform.PubSub,
            Platform.SpaceGoals.topic(),
            :space_goal_policy_changed
          )

          {:ok, saved}

        {:ok, {:same, stored}} ->
          {:ok, stored}

        error ->
          error
      end
    end
  end

  def update(_actor, _attrs), do: {:error, :unauthorized}

  defp audit(user_id, before, saved) do
    Audit.record(%{
      event_type: "platform.chat.space_goal_policy_changed",
      action: "space_goal_policy_changed",
      actor_type: "user",
      actor_id: user_id,
      resource_type: "install_setting",
      resource_id: saved.id,
      metadata: %{"before" => before, "after" => saved.who_can_set}
    })
  end

  @doc false
  def changeset(%__MODULE__{} = settings, attrs) do
    settings
    |> cast(attrs, [:who_can_set])
    |> validate_required([:who_can_set])
    |> validate_inclusion(:who_can_set, @values)
    |> check_constraint(:who_can_set, name: :install_space_goal_settings_who_can_set_valid)
  end
end
