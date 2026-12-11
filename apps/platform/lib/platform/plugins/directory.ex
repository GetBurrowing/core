defmodule Platform.Plugins.Directory do
  @moduledoc """
  The versioned plugin directory: the store the `plugin` deploy strategy
  publishes plugins into (task 01a26674).

  This is a database registry held by core. It is NOT an install's on-disk
  plugins folder (ADR 0065, `Platform.Plugins.Config.plugins_dir/0`), and
  nothing in this module reads or writes that folder. Installing a version
  from the directory onto an install is a separate step.

  ## Model

    * A **version** (`Platform.Plugins.Directory.Version`) is one immutable
      `(name, version)`: the plugin's files, their digest and their source.
      The unique index on `(name, version)` is the no-overwrite guarantee.
      Nothing here issues an UPDATE or DELETE on a version row, and a second
      insert of the same pair is refused by the database, not by a check that
      runs before it.
    * An **entry** (`Platform.Plugins.Directory.Entry`) is the per-name
      current pointer. Moving it is the only mutable act.

  ## Digest

  `digest` is `Platform.Plugins.Peer.fingerprint_files/1` over the files, so
  it is byte-identical to `Platform.Plugins.Peer.fingerprint/1` of a folder
  holding the same files: a node can compare what it runs with a directory
  version without a second algorithm.

  ## Telemetry

  `[:platform, :plugins, :directory, :published]` and
  `[:platform, :plugins, :directory, :republished]` are emitted after the
  transaction commits and persisted by `Platform.Audit.TelemetryHandler`.
  They carry names, versions, digests and sources, never file contents.
  """

  import Ecto.Query

  alias Platform.Plugins.Directory.{Entry, Version}
  alias Platform.Plugins.{Files, Peer}
  alias Platform.Repo

  @max_version_length 64

  @type source :: %{
          optional(:source_repo) => String.t() | nil,
          optional(:source_sha) => String.t() | nil,
          optional(:source_path) => String.t() | nil,
          optional(:task_id) => Ecto.UUID.t() | nil
        }

  @type publish_error ::
          :invalid_name | :invalid_version | :invalid_files | :version_exists

  @doc """
  Publishes `version` of plugin `name` with `files` (a map of relative path
  to UTF-8 text) and makes it the current version, in one transaction.

    * `{:ok, version, :published}`: a new version row was inserted and the
      current pointer now names it. `version.previous_current_version` is
      what the pointer named before (nil for a plugin's first publish).
    * `{:ok, existing, :already_published}`: `(name, version)` is already
      published with the SAME digest. Nothing is written and the pointer is
      not moved, so a retried deploy is idempotent.
    * `{:error, :version_exists}`: `(name, version)` is already published
      with a DIFFERENT digest. Nothing is written; the existing row is
      unchanged.
    * `{:error, :invalid_name | :invalid_version | :invalid_files}`: the
      arguments are not a plugin name, a version string or a non-empty map
      of relative path to UTF-8 text.

  `source` carries `:source_repo`, `:source_sha`, `:source_path` and
  `:task_id`, all optional.
  """
  @spec publish(String.t(), String.t(), %{String.t() => String.t()}, source()) ::
          {:ok, Version.t(), :published | :already_published} | {:error, publish_error()}
  def publish(name, version, files, source \\ %{}) do
    with :ok <- check_name(name),
         :ok <- check_version(version),
         :ok <- check_files(files) do
      file_list = Enum.to_list(files)
      digest = Peer.fingerprint_files(file_list)
      total_bytes = Enum.reduce(file_list, 0, fn {_rel, text}, acc -> acc + byte_size(text) end)

      attrs = %{
        name: name,
        version: version,
        digest: digest,
        files: files,
        byte_size: total_bytes,
        source_repo: Map.get(source, :source_repo),
        source_sha: Map.get(source, :source_sha),
        source_path: Map.get(source, :source_path),
        task_id: Map.get(source, :task_id)
      }

      case insert_and_point(attrs) do
        {:ok, row} ->
          emit_published(row)
          {:ok, row, :published}

        {:error, :conflict} ->
          resolve_conflict(name, version, digest)

        {:error, _} = err ->
          err
      end
    end
  end

  @doc """
  Rollback: moves plugin `name`'s current pointer to `version`, an already
  published version. Rewrites no bytes and creates no version row.

  `{:ok, version}` with `version.previous_current_version` set to what the
  pointer named before; `{:error, :unknown_version}` when `(name, version)`
  was never published (the pointer is not moved).
  """
  @spec republish(String.t(), String.t(), Ecto.UUID.t() | nil) ::
          {:ok, Version.t()} | {:error, :unknown_version}
  def republish(name, version, task_id \\ nil) do
    Repo.transaction(fn ->
      case get_version(name, version) do
        nil ->
          Repo.rollback(:unknown_version)

        %Version{} = row ->
          previous = move_pointer(name, version, task_id)
          %{row | previous_current_version: previous}
      end
    end)
    |> case do
      {:ok, row} ->
        emit_republished(row, task_id)
        {:ok, row}

      {:error, _} = err ->
        err
    end
  end

  @doc "Every published version of `name`, in publish order (oldest first)."
  @spec list_versions(String.t()) :: [Version.t()]
  def list_versions(name) when is_binary(name) do
    Version
    |> where([v], v.name == ^name)
    |> order_by([v], asc: v.inserted_at, asc: v.id)
    |> Repo.all()
  end

  @doc "The version `name`'s current pointer names, or nil."
  @spec current(String.t()) :: Version.t() | nil
  def current(name) when is_binary(name) do
    Version
    |> join(:inner, [v], e in Entry, on: e.name == v.name and e.current_version == v.version)
    |> where([v], v.name == ^name)
    |> Repo.one()
  end

  @doc "The published `(name, version)`, or nil."
  @spec get_version(String.t(), String.t()) :: Version.t() | nil
  def get_version(name, version) when is_binary(name) and is_binary(version) do
    Repo.get_by(Version, name: name, version: version)
  end

  # ── Writes ──────────────────────────────────────────────────────────

  # The plain insert is the no-overwrite guarantee: a second (name, version)
  # hits the unique index and the whole transaction rolls back, so the
  # pointer never moves for a refused publish.
  defp insert_and_point(attrs) do
    Repo.transaction(fn ->
      case Repo.insert(Version.changeset(attrs)) do
        {:ok, row} ->
          previous = move_pointer(row.name, row.version, row.task_id)
          %{row | previous_current_version: previous}

        {:error, changeset} ->
          if unique_violation?(changeset),
            do: Repo.rollback(:conflict),
            else: Repo.rollback(:invalid_files)
      end
    end)
  end

  defp unique_violation?(changeset) do
    Enum.any?(changeset.errors, fn {_field, {_msg, opts}} -> opts[:constraint] == :unique end)
  end

  defp resolve_conflict(name, version, digest) do
    case get_version(name, version) do
      %Version{digest: ^digest} = existing -> {:ok, existing, :already_published}
      %Version{} -> {:error, :version_exists}
      nil -> {:error, :version_exists}
    end
  end

  # Locks the entry row (when there is one) so the previous version read is
  # the one this write replaces, then upserts the pointer.
  defp move_pointer(name, version, task_id) do
    previous =
      Entry
      |> where([e], e.name == ^name)
      |> lock("FOR UPDATE")
      |> select([e], e.current_version)
      |> Repo.one()

    now = DateTime.utc_now()

    Repo.insert!(
      %Entry{name: name, current_version: version, updated_by_task_id: task_id, updated_at: now},
      on_conflict: [set: [current_version: version, updated_by_task_id: task_id, updated_at: now]],
      conflict_target: :name
    )

    previous
  end

  # ── Argument checks ─────────────────────────────────────────────────

  defp check_name(name) do
    case Files.check_name(name) do
      :ok -> :ok
      {:error, :invalid_name, _msg} -> {:error, :invalid_name}
    end
  end

  defp check_version(version)
       when is_binary(version) and byte_size(version) in 1..@max_version_length do
    if String.trim(version) == version and String.printable?(version),
      do: :ok,
      else: {:error, :invalid_version}
  end

  defp check_version(_), do: {:error, :invalid_version}

  defp check_files(files) when is_map(files) and map_size(files) > 0 do
    if Enum.all?(files, fn {rel, text} ->
         is_binary(rel) and rel != "" and is_binary(text) and String.valid?(text)
       end),
       do: :ok,
       else: {:error, :invalid_files}
  end

  defp check_files(_), do: {:error, :invalid_files}

  # ── Telemetry ───────────────────────────────────────────────────────

  defp emit_published(%Version{} = row) do
    :telemetry.execute(
      [:platform, :plugins, :directory, :published],
      %{system_time: System.system_time(), byte_size: row.byte_size},
      %{
        actor_type: "system",
        action: "published",
        resource_type: "plugin_directory_version",
        resource_id: row.id,
        name: row.name,
        version: row.version,
        digest: row.digest,
        source_repo: row.source_repo,
        source_sha: row.source_sha,
        source_path: row.source_path,
        task_id: row.task_id,
        previous_current_version: row.previous_current_version
      }
    )
  end

  defp emit_republished(%Version{} = row, task_id) do
    :telemetry.execute(
      [:platform, :plugins, :directory, :republished],
      %{system_time: System.system_time()},
      %{
        actor_type: "system",
        action: "republished",
        resource_type: "plugin_directory_version",
        resource_id: row.id,
        name: row.name,
        version: row.version,
        digest: row.digest,
        task_id: task_id,
        previous_current_version: row.previous_current_version
      }
    )
  end
end
