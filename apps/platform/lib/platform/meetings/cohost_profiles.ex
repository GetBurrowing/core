defmodule Platform.Meetings.CohostProfiles do
  @moduledoc """
  The install's meeting cohost profile (task 01a22de1 stage 2).

  Core keeps "invite an agent with a persona profile"; the profile itself is
  install data, one row in `meeting_cohost_profiles`. With no row the
  meeting offers no cohost: no button, no CRT face on voice tiles.

  ## Writes

  `put/2` and `remove/1` re-check `Platform.Tenancy.root_admin?/1` on the
  actor. The admin route is gated too, but a route gate is not an
  authorization boundary for a context function (the reasoning
  `Platform.Branding.update_identity/2` gives). Both broadcast
  `{:cohost_profile_changed, profile_or_nil}` on `pubsub_topic/0`, so open
  meeting LiveViews re-read the profile.

  ## Importing at boot

  `import_from_env/0` lets an operator stage a profile before a deploy:
  point `COHOST_PROFILE_IMPORT_PATH` at a JSON file
  `{"name", "persona", "episode_brief"}` and the first boot imports it, so
  an install that already offers a cohost never loses the button. It never
  overwrites an existing row and logs only the outcome and the profile
  name, never the persona text.
  """

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Meetings.CohostProfiles.Profile
  alias Platform.Repo

  @pubsub_topic "meeting_cohost_profile"
  @import_env "COHOST_PROFILE_IMPORT_PATH"

  @doc "The PubSub topic `put/2` and `remove/1` broadcast on."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  @doc "Subscribe the calling process to profile changes."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Platform.PubSub, @pubsub_topic)

  @doc "The install's cohost profile, or nil when none is set."
  @spec get() :: Profile.t() | nil
  def get, do: Repo.one(Profile)

  @doc "A changeset for the profile form; `profile` defaults to an empty one."
  @spec change(Profile.t() | nil, map()) :: Ecto.Changeset.t()
  def change(profile \\ nil, attrs \\ %{}),
    do: Profile.changeset(profile || %Profile{}, attrs)

  @doc """
  Create or replace the install's profile. Root-admin only.

  `attrs` takes `name`, `persona` and `briefing`.
  """
  @spec put(any(), map()) :: {:ok, Profile.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def put(actor, attrs) do
    with :ok <- authorize(actor), do: do_put(attrs)
  end

  @doc "Delete the install's profile. Root-admin only. A no-op when none is set."
  @spec remove(any()) :: {:ok, Profile.t() | nil} | {:error, :unauthorized}
  def remove(actor) do
    with :ok <- authorize(actor) do
      case get() do
        nil ->
          {:ok, nil}

        %Profile{} = profile ->
          {:ok, deleted} = Repo.delete(profile)
          broadcast(nil)
          {:ok, deleted}
      end
    end
  end

  @doc """
  Create or replace the profile from a JSON file holding `name`, `persona`
  and `episode_brief`. `:system` skips the admin check; it is for the boot
  import only. Any other actor goes through `put/2`.
  """
  @spec put_from_json(:system | any(), Path.t()) ::
          {:ok, Profile.t()} | {:error, Ecto.Changeset.t() | :unauthorized | term()}
  def put_from_json(actor, path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{} = json} <- Jason.decode(body) do
      attrs = %{
        "name" => json["name"],
        "persona" => json["persona"],
        "briefing" => json["episode_brief"]
      }

      case actor do
        :system -> do_put(attrs)
        actor -> put(actor, attrs)
      end
    else
      {:ok, _not_an_object} -> {:error, :not_a_json_object}
      {:error, _} = error -> error
    end
  end

  @doc """
  Import the profile named by `COHOST_PROFILE_IMPORT_PATH`, once.

  Returns `:noop` when a profile already exists or the variable is unset,
  `{:ok, profile}` on import and `{:error, reason}` otherwise. Raises only that the
  database is away: it runs from a one-shot boot task, which waits for that
  (`Platform.BackgroundSweep.until_done/2`).
  """
  @spec import_from_env() :: :noop | {:ok, Profile.t()} | {:error, term()}
  def import_from_env do
    path = System.get_env(@import_env)

    cond do
      path in [nil, ""] ->
        :noop

      get() != nil ->
        Logger.info("cohost profile import skipped: a profile already exists")
        :noop

      true ->
        case put_from_json(:system, path) do
          {:ok, %Profile{} = profile} ->
            Logger.info("cohost profile imported from #{@import_env}: #{profile.name}")
            {:ok, profile}

          {:error, %Ecto.Changeset{} = changeset} ->
            Logger.warning(
              "cohost profile import refused: invalid fields #{inspect(Keyword.keys(changeset.errors))}"
            )

            {:error, changeset}

          {:error, reason} ->
            Logger.warning("cohost profile import failed: #{inspect(reason)}")
            {:error, reason}
        end
    end
  rescue
    error ->
      BackgroundSweep.pass_on_away(error, __STACKTRACE__)
      Logger.warning("cohost profile import crashed: #{inspect(error.__struct__)}")
      {:error, error}
  end

  defp do_put(attrs) do
    (get() || %Profile{})
    |> Profile.changeset(attrs)
    |> Repo.insert_or_update()
    |> case do
      {:ok, %Profile{} = profile} ->
        broadcast(profile)
        {:ok, profile}

      {:error, %Ecto.Changeset{}} = error ->
        error
    end
  end

  defp authorize(actor) do
    if Platform.Tenancy.root_admin?(actor), do: :ok, else: {:error, :unauthorized}
  end

  defp broadcast(profile) do
    Phoenix.PubSub.broadcast(Platform.PubSub, @pubsub_topic, {:cohost_profile_changed, profile})
  end
end
