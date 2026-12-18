defmodule Platform.Agents.AddPolicy do
  @moduledoc """
  The `install_agent_settings` singleton: who on this install may add
  agents. Mirrors `Platform.Chat.LinkUnfurls.Settings` (one row, a DB CHECK
  and a unique index, never on the orgs table) except for the default.

  ## Fields

    * `who_can_add`: `"everyone"` (any member who may federate) or
      `"admins"` (holders of `agents.manage_all` and install admins only).

  ## The default lives here, not in a seeded row

  The migration seeds NO row. `get/0` uses `Repo.one/1` and reads an empty
  table as `"everyone"`, which is how every existing install gets today's
  behaviour without a data step. `update/2` upserts on `singleton`, so the
  first admin save creates the row.

  Read fresh at call time, so a change takes effect on the next add with no
  restart. `update/2` re-checks `Platform.Access.authorize_install/1`,
  because a route gate is not an authorization boundary for a context
  function. The decision itself is `Platform.Access.Agents.may_add?/1`.
  """

  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]

  alias Platform.Access
  alias Platform.Repo

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @values ~w(everyone admins)
  @default "everyone"

  @type t :: %__MODULE__{}
  @type who_can_add :: String.t()

  schema "install_agent_settings" do
    field(:singleton, :boolean, default: true)
    field(:who_can_add, :string, default: @default)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The accepted `who_can_add` values."
  @spec values() :: [String.t()]
  def values, do: @values

  @doc ~s(Who may add agents, read fresh: `"everyone"` when no row exists.)
  @spec get() :: who_can_add()
  def get do
    case Repo.one(from(s in __MODULE__, limit: 1)) do
      %__MODULE__{who_can_add: who} -> who
      nil -> @default
    end
  end

  @doc ~s(Whether adding is limited to admins on this install.)
  @spec admins_only?() :: boolean()
  def admins_only?, do: get() == "admins"

  @doc "Set who may add agents. Install (root) admin only; upserts the singleton."
  @spec update(any(), map()) :: {:ok, t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update(actor, attrs) do
    with :ok <- Access.authorize_install(actor) do
      %__MODULE__{}
      |> changeset(attrs)
      |> Repo.insert(
        on_conflict: {:replace, [:who_can_add, :updated_at]},
        conflict_target: :singleton,
        returning: true
      )
    end
  end

  @doc false
  def changeset(%__MODULE__{} = settings, attrs) do
    settings
    |> cast(attrs, [:who_can_add])
    |> validate_required([:who_can_add])
    |> validate_inclusion(:who_can_add, @values)
    |> check_constraint(:who_can_add, name: :install_agent_settings_who_can_add_valid)
  end
end
