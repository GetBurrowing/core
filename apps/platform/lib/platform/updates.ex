defmodule Platform.Updates do
  @moduledoc """
  The core side of the host updater (task 01a1b7b6 stage 3).

  The updater (`deployment/installer/updater/burrow_update.py`, stage 1) runs
  as root on the host. Core never reaches it except through two mounts:

    * `core_dir` (rw, default `/run/burrow/updater/core`), holding `staging/`
      and `inbox/`. Core writes a file to `staging/` and renames it into
      `inbox/`, so the updater's path unit never sees a half-written file.
    * `status_path` (ro, default `/run/burrow/updater/status/status.json`),
      which the updater rewrites atomically after every run.

  Core writes exactly two shapes, and nothing a caller passes can widen them:

    * `inbox/request.json` = `{action, request_id, requested_at}`, with
      `action` one of `check`, `update`, `rollback`;
    * `inbox/settings.json` = `{auto_update}`.

  Neither `request/2` nor `set_auto_update/2` takes a map, so no image, no
  channel and no extra key can reach the host. The updater re-validates
  everything anyway (an allowlist of keys, a 4 KiB cap, no symlinks).

  Authorization is the caller's: `PlatformWeb.AdminUpdatesLive` re-checks
  `Platform.Tenancy.root_admin?/1` on mount and on every event before it calls
  in here. The actor passed in is recorded in the audit log.

  Config: `config :platform, Platform.Updates, core_dir: ..., status_path: ...`
  (runtime env `BURROW_UPDATER_CORE_DIR` / `BURROW_UPDATER_STATUS`).
  """

  require Logger

  @default_core_dir "/run/burrow/updater/core"
  @default_status_path "/run/burrow/updater/status/status.json"

  # status.json is a few hundred bytes; anything past this is not the updater's.
  @max_status_bytes 65_536

  # stage 1's last_result enum, verbatim, plus `low_disk` (task 01a25c59
  # stage 3: the updater refused a pull below its free-disk floor).
  @last_results ~w(never_run ok up_to_date skipped_bad_digest no_release_on_channel
                   deferred_meeting_live held_irreversible rolled_back rollback_failed
                   failed_rollback_blocked pinned not_pinnable refused checked low_disk)

  @channels ~w(stable edge candidate pinned)

  # The updater's `agent_host.result` enum (task 01a27828 stages 2-3,
  # burrow_update.py `refresh_agent_host`), verbatim.
  @agent_host_results ~w(no_label current skipped_bad_tree no_image low_disk image_missing
                         pull_failed tree_mismatch tools_failed copy_failed refreshed
                         rolled_back rollback_failed failed)

  @actions %{check: "check", update: "update", rollback: "rollback"}

  @type status :: %{
          channel: String.t() | nil,
          auto_update: boolean() | nil,
          last_result: String.t() | nil,
          last_checked_at: String.t() | nil,
          deferred_since: String.t() | nil,
          current: %{digest: String.t() | nil, commit: String.t() | nil} | nil,
          available: %{digest: String.t() | nil} | nil,
          last_rollback:
            %{at: String.t() | nil, from: String.t() | nil, to: String.t() | nil} | nil,
          pending_irreversible: [String.t()] | nil,
          last_request:
            %{request_id: String.t() | nil, result: String.t() | nil, reason: String.t() | nil}
            | nil,
          disk:
            %{
              free_bytes: non_neg_integer() | nil,
              floor_bytes: non_neg_integer() | nil,
              low: boolean() | nil
            }
            | nil,
          updater: %{version: non_neg_integer() | nil, error: String.t() | nil} | nil,
          agent_host:
            %{
              result: String.t() | nil,
              tree: String.t() | nil,
              refreshed_at: String.t() | nil,
              setup_rewritten: boolean() | nil,
              agents_restart_pending: String.t() | nil,
              agents_restarted_at: String.t() | nil,
              agents_restart_failed_count: non_neg_integer() | nil
            }
            | nil,
          error: String.t() | nil
        }

  @doc "stage 1's `last_result` values."
  def last_results, do: @last_results

  @doc "The inbox/staging root core writes into."
  def core_dir, do: config(:core_dir, @default_core_dir)

  @doc "The status.json the updater publishes (read-only to core)."
  def status_path, do: config(:status_path, @default_status_path)

  @doc """
  The updater's last published status, known keys only.

  `:not_installed` when the file does not exist (no updater on this host).
  `{:error, reason}` when it exists but cannot be read or parsed, or is over
  #{@max_status_bytes} bytes. Never raises.
  """
  @spec status() :: status() | :not_installed | {:error, term()}
  def status do
    path = status_path()

    case read_capped(path) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) -> normalize(map)
          {:ok, _} -> {:error, :not_an_object}
          {:error, _} -> {:error, :malformed}
        end

      {:error, :enoent} ->
        :not_installed

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, {:unreadable, Exception.message(error)}}
  end

  defp read_capped(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          case IO.binread(io, @max_status_bytes + 1) do
            :eof -> {:ok, ""}
            {:error, reason} -> {:error, reason}
            data when byte_size(data) > @max_status_bytes -> {:error, :oversize}
            data -> {:ok, data}
          end
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize(map) do
    %{
      channel: enum(map["channel"], @channels),
      auto_update: bool(map["auto_update"]),
      last_result: enum(map["last_result"], @last_results),
      last_checked_at: str(map["last_checked_at"]),
      deferred_since: str(map["deferred_since"]),
      current: sub(map["current"], digest: &str/1, commit: &str/1),
      available: sub(map["available"], digest: &str/1),
      last_rollback: sub(map["last_rollback"], at: &str/1, from: &str/1, to: &str/1),
      pending_irreversible: str_list(map["pending_irreversible"]),
      last_request: sub(map["last_request"], request_id: &str/1, result: &str/1, reason: &str/1),
      disk: sub(map["disk"], free_bytes: &int/1, floor_bytes: &int/1, low: &bool/1),
      updater: sub(map["updater"], version: &int/1, error: &str/1),
      agent_host: agent_host(map["agent_host"]),
      error: str(map["error"])
    }
  end

  defp sub(map, fields) when is_map(map) do
    Map.new(fields, fn {key, cast} -> {key, cast.(Map.get(map, Atom.to_string(key)))} end)
  end

  defp sub(_other, _fields), do: nil

  defp enum(value, allowed) when is_binary(value), do: if(value in allowed, do: value)
  defp enum(_value, _allowed), do: nil

  defp bool(value) when is_boolean(value), do: value
  defp bool(_value), do: nil

  defp str(value) when is_binary(value), do: value
  defp str(_value), do: nil

  # A non-negative integer (byte counts), else nil.
  defp int(value) when is_integer(value) and value >= 0, do: value
  defp int(_value), do: nil

  defp str_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp str_list(_other), do: nil

  # A git tree id (40 lowercase hex) or the updater's "unknown", else nil.
  defp tree("unknown"), do: "unknown"

  defp tree(value) when is_binary(value),
    do: if(Regex.match?(~r/\A[0-9a-f]{40}\z/, value), do: value)

  defp tree(_value), do: nil

  defp agent_host(%{} = map) do
    map
    |> sub(
      result: &enum(&1, @agent_host_results),
      tree: &tree/1,
      refreshed_at: &str/1,
      setup_rewritten: &bool/1,
      agents_restart_pending: &tree/1,
      agents_restarted_at: &str/1
    )
    |> Map.put(:agents_restart_failed_count, failed_count(map["agents_restart_failed"]))
  end

  defp agent_host(_other), do: nil

  # How many agent units (`burrow-agent@<id>.service`) failed to restart. Only
  # the count leaves status.json: the unit names carry agent ids, and /health
  # is read without a key.
  defp failed_count(list) when is_list(list),
    do:
      Enum.count(
        list,
        &(is_binary(&1) and Regex.match?(~r/\Aburrow-agent@[^\/\s]+\.service\z/, &1))
      )

  defp failed_count(_other), do: nil

  @doc """
  The `update` object `/health` carries, or `nil` when the updater is not
  installed or its status cannot be read.

  `%{channel, auto_update, last_result, last_checked_at, last_rollback, disk,
  updater_version, held, agent_host}`,
  with `last_rollback` as `%{at, from, to}` in commits. No digests, paths or
  request ids: the updater records a rollback end as the image ref when it
  could not read a commit, and such an end is reported as `nil`.

  `disk` (task 01a25c59 stage 3) is `%{free_bytes, floor_bytes, low}` from
  the updater's last free-disk measurement, or `nil` when the updater did not
  report one (an older updater). `low` is true when free space was under the
  floor the updater refuses to pull below; `last_result` is then `low_disk`
  unless the run needed no pull. Byte counts only: no paths.

  `updater_version` (task 01a25c59 stage 4) is the host updater's own
  `UPDATER_VERSION` (0 while only the render's stub is installed), or `nil`
  when the updater did not report one: an updater older than version 2, which
  cannot replace itself, on a core that has this change.

  `held` (task 01a24683 stage 1) is always present: `nil` when no hold is
  open, else `%{since, changes, last_try, last_try_at}` from
  `Platform.Updates.Holds.current/0`, with `changes` the number of pending
  irreversible migrations. Always present so a reader can tell a core that
  reports holds (key present) from an older one (key absent). It never
  carries the held release's digest. `nil` too while
  `config :platform, :update_hold_notices` is false.

  `agent_host` (task 01a27828 stage 4) is the updater's refresh of a
  full_machine install's host-installed agent host, or `nil` when the updater
  reported none (not a full_machine install, or an older updater):
  `%{result, tree, refreshed_at, setup_rewritten, agents_restart_pending,
  agents_restarted_at, agents_restart_failed_count}`. `tree` and
  `agents_restart_pending` are agent-host tree ids; `setup_rewritten` is
  false when the boot setup script still installs the image's floating tag,
  so a reboot would reinstall other code; `agents_restart_failed_count` is how
  many agent units failed their quiet-window restart (the unit names, which
  carry agent ids, stay in status.json). No paths, no ids, no error text.
  """
  @spec health_summary() :: map() | nil
  def health_summary do
    case status() do
      %{} = status ->
        %{
          channel: status.channel,
          auto_update: status.auto_update,
          last_result: status.last_result,
          last_checked_at: status.last_checked_at,
          last_rollback: rollback_commits(status.last_rollback),
          disk: status.disk,
          updater_version: status.updater && status.updater.version,
          held: held_summary(),
          agent_host: status.agent_host
        }

      _ ->
        nil
    end
  end

  defp held_summary do
    if Application.get_env(:platform, :update_hold_notices, true) do
      case Platform.Updates.Holds.current() do
        %Platform.Updates.Hold{} = hold ->
          %{
            since: iso(hold.held_since),
            changes: length(hold.pending_irreversible || []),
            last_try: hold.last_try,
            last_try_at: iso(hold.last_try_at)
          }

        nil ->
          nil
      end
    end
  rescue
    # /health must answer even when the database does not.
    error ->
      Logger.warning("update hold read failed: #{inspect(error.__struct__)}")
      nil
  end

  defp iso(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp iso(nil), do: nil

  defp rollback_commits(%{} = rollback) do
    %{at: rollback.at, from: commit(rollback.from), to: commit(rollback.to)}
  end

  defp rollback_commits(_), do: nil

  @doc "`value` when it is a git commit (7-40 lowercase hex), else `nil`."
  def commit(value) when is_binary(value) do
    if Regex.match?(~r/\A[0-9a-f]{7,40}\z/, value), do: value
  end

  def commit(_), do: nil

  @doc """
  Ask the updater to `:check`, `:update` or `:rollback`.

  Writes exactly `{action, request_id, requested_at}` to
  `staging/<request_id>.json`, then renames it to `inbox/request.json`.
  Returns `{:ok, request_id}`, or `{:error, reason}` (nothing in the inbox).
  An unknown action raises `FunctionClauseError` and writes nothing.
  """
  @spec request(:check | :update | :rollback, term()) :: {:ok, String.t()} | {:error, term()}
  def request(action, actor) when is_map_key(@actions, action) do
    request_id = Platform.Types.UUIDv7.generate()

    body = %{
      "action" => Map.fetch!(@actions, action),
      "request_id" => request_id,
      "requested_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }

    with :ok <- deliver("request.json", body) do
      audit(actor, "update_requested", %{"action" => body["action"], "request_id" => request_id})
      {:ok, request_id}
    end
  end

  @doc """
  Turn automatic updates on or off. Writes exactly `{auto_update}` through
  staging into `inbox/settings.json`.
  """
  @spec set_auto_update(boolean(), term()) :: :ok | {:error, term()}
  def set_auto_update(enabled, actor) when is_boolean(enabled) do
    with :ok <- deliver("settings.json", %{"auto_update" => enabled}) do
      audit(actor, "auto_update_set", %{"auto_update" => enabled})
      :ok
    end
  end

  defp deliver(name, body) do
    dir = core_dir()
    staging = Path.join(dir, "staging")
    inbox = Path.join(dir, "inbox")
    tmp = Path.join(staging, Ecto.UUID.generate() <> ".json")

    with true <- File.dir?(staging) || {:error, :no_staging_dir},
         true <- File.dir?(inbox) || {:error, :no_inbox_dir},
         :ok <- File.write(tmp, Jason.encode!(body)),
         :ok <- rename_or_clean(tmp, Path.join(inbox, name)) do
      :ok
    else
      {:error, reason} = error ->
        Logger.warning("updater #{name} not delivered: #{inspect(reason)}")
        error
    end
  end

  defp rename_or_clean(tmp, dest) do
    case File.rename(tmp, dest) do
      :ok ->
        :ok

      {:error, _} = error ->
        File.rm(tmp)
        error
    end
  end

  defp audit(actor, action, metadata) do
    Platform.Audit.record(%{
      event_type: "platform.updates." <> action,
      actor_id: actor_id(actor),
      actor_type: if(actor_id(actor), do: "user", else: "system"),
      resource_type: "install_updater",
      action: action,
      metadata: metadata
    })
  rescue
    # The file is already in the inbox; an audit failure must not report the
    # request as failed.
    error -> Logger.warning("updates audit failed: #{Exception.message(error)}")
  end

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_), do: nil

  defp config(key, default) do
    :platform
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key)
    |> case do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end
end
