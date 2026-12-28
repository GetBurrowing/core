defmodule Platform.Chat.Canvas.Server do
  @moduledoc """
  Per-canvas GenServer (ADR 0036).

  Each active canvas runs its own process registered by canvas id in
  `Platform.Chat.Registry` under `Platform.Chat.CanvasSupervisor`. The server
  is the single writer for its canvas: all patches flow through it, are
  validated against the kind registry, and applied with rebase-or-reject
  concurrency.

  ## Rebase-or-reject

  Every `apply_patches/3` call carries a `base_revision` — the revision the
  caller last saw. The server decides:

    * **apply** when `base_revision == current_revision` (trivial head write)
    * **rebase** when the patch's target nodes still exist and the changes
      since `base_revision` do not structurally conflict
    * **reject** with a structured `{:conflict, payload}` otherwise

  The rejection payload lets an agent self-correct on its next turn:

      %{
        reason: :target_deleted | :schema_violation | :too_stale | :illegal_child,
        offending_op_index: non_neg_integer(),
        offending_node_id: binary() | nil,
        current_revision: pos_integer(),
        expected_kind: binary() | nil,
        tree: map() | nil  # only when too stale to rebase
      }

  Postgres is an async write-through sink. The in-memory document is the
  authoritative current state during an active session; persistence happens
  via `Task.Supervisor` without blocking the patch path.

  ## Lifecycle

  Started on demand via `start_server/1`. Loads the current document from the
  DB on init, terminates via standard supervisor shutdown — restart loses the
  in-memory revision counter but the persisted document remains valid.
  """

  use GenServer

  require Logger

  alias Ecto.Multi
  alias Platform.Chat
  alias Platform.Chat.{Canvas, CanvasDocument, CanvasPatch, CanvasSearchIndex}
  alias Platform.Chat.Canvas.ScriptedEmbeds
  alias Platform.Chat.Canvas.Versions, as: CanvasVersions
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Repo

  @type conflict_reason ::
          :target_deleted
          | :schema_violation
          | :too_stale
          | :illegal_child
          | :unknown_operation

  @type conflict_payload :: %{
          required(:reason) => conflict_reason(),
          required(:offending_op_index) => non_neg_integer(),
          required(:offending_node_id) => binary() | nil,
          required(:current_revision) => pos_integer(),
          optional(:expected_kind) => binary() | nil,
          optional(:tree) => map() | nil,
          optional(:message) => binary()
        }

  defmodule State do
    @moduledoc false
    @enforce_keys [:canvas_id, :space_id, :document, :revision]
    # `embed_refs`: the scripted-embed refs this server has verified,
    # `%{node_id => {sha256, ref}}` (`Platform.Chat.Canvas.ScriptedEmbeds`),
    # so a patch that leaves a scripted embed alone costs no query.
    defstruct canvas_id: nil,
              space_id: nil,
              document: nil,
              revision: 1,
              embed_refs: %{},
              pending_writes: %{}
  end

  # ── Public API ──────────────────────────────────────────────────────────

  @doc "Start the per-canvas server under the supervisor, idempotent."
  @spec start_server(binary()) :: {:ok, pid()} | {:error, term()}
  def start_server(canvas_id) when is_binary(canvas_id) do
    case whereis(canvas_id) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        DynamicSupervisor.start_child(
          Platform.Chat.CanvasSupervisor,
          {__MODULE__, canvas_id: canvas_id}
        )
    end
  end

  @doc "Return the pid for canvas id, or nil if not running."
  @spec whereis(binary()) :: pid() | nil
  def whereis(canvas_id) do
    case Registry.lookup(Platform.Chat.Registry, {:canvas, canvas_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc """
  Apply patches with rebase-or-reject concurrency.

  Returns `{:ok, new_revision}` on success, or `{:conflict, payload}` on
  rejection. Any other error (canvas not found, schema violation on a fresh
  write) is returned as `{:error, term}`.
  """
  @spec apply_patches(binary(), [CanvasPatch.operation()], non_neg_integer()) ::
          {:ok, pos_integer()}
          | {:conflict, conflict_payload()}
          | {:error, term()}
  def apply_patches(canvas_id, operations, base_revision)
      when is_binary(canvas_id) and is_list(operations) and is_integer(base_revision) do
    apply_patches(canvas_id, operations, base_revision, %{})
  end

  @doc """
  Same as `apply_patches/3` but with an explicit `written_by_attribution` —
  the denormalized author shape recorded on the resulting `canvas_versions`
  row (task 019e0ac0). Pass an empty map for callers that don't have an
  identity in scope (system writes, tests); the row will record
  `%{"type" => "unknown"}` and downstream UI will render that as "system".
  """
  @spec apply_patches(binary(), [CanvasPatch.operation()], non_neg_integer(), map()) ::
          {:ok, pos_integer()}
          | {:conflict, conflict_payload()}
          | {:error, term()}
  def apply_patches(canvas_id, operations, base_revision, written_by_attribution)
      when is_binary(canvas_id) and is_list(operations) and is_integer(base_revision) and
             is_map(written_by_attribution) do
    with {:ok, _pid} <- start_server(canvas_id) do
      GenServer.call(
        via(canvas_id),
        {:apply_patches, operations, base_revision, written_by_attribution}
      )
    end
  end

  @doc "Restore a historical revision with actor authorization and strict head comparison."
  def restore(canvas_id, actor, source_revision, expected_revision) do
    with {:ok, _} <- start_server(canvas_id) do
      GenServer.call(
        via(canvas_id),
        {:restore, actor, source_revision, expected_revision},
        30_000
      )
    end
  end

  @doc "Move ownership, serialized with patches; reauthorize caller and both spaces."
  def move(canvas_id, actor, destination_id) do
    with {:ok, _pid} <- start_server(canvas_id) do
      GenServer.call(via(canvas_id), {:move, actor, destination_id})
    end
  end

  @doc "Return a snapshot of the current document + revision."
  @spec describe(binary()) ::
          {:ok, %{document: map(), revision: pos_integer()}} | {:error, term()}
  def describe(canvas_id) when is_binary(canvas_id) do
    with {:ok, _pid} <- start_server(canvas_id) do
      GenServer.call(via(canvas_id), :describe)
    end
  end

  @doc """
  Waits until every accepted patch of a canvas is stored (a patch is answered
  before its write). Nothing to wait for when no server is running.
  """
  @spec await_persisted(binary()) :: :ok | {:error, :persistence_pending}
  def await_persisted(canvas_id) when is_binary(canvas_id) do
    case whereis(canvas_id) do
      nil -> :ok
      pid -> GenServer.call(pid, :await_persisted, 15_000)
    end
  catch
    :exit, _reason -> {:error, :persistence_pending}
  end

  @doc """
  Broadcast a kind-emitted event (form submit, checklist toggle, action click)
  on the canvas PubSub topic. Events are signals — they do NOT mutate the
  document by themselves. Subscribers (agents, LiveView hooks, task system)
  decide how to respond.
  """
  @spec emit_event(binary(), map()) :: :ok
  def emit_event(canvas_id, event) when is_binary(canvas_id) and is_map(event) do
    ChatPubSub.broadcast_canvas(canvas_id, {:canvas_event, canvas_id, event})
  end

  @doc "Stop the server for a canvas (e.g. in tests). No-op if not running."
  @spec stop(binary()) :: :ok
  def stop(canvas_id) do
    case whereis(canvas_id) do
      nil ->
        :ok

      pid ->
        DynamicSupervisor.terminate_child(Platform.Chat.CanvasSupervisor, pid)
    end
  end

  # ── GenServer ───────────────────────────────────────────────────────────

  def start_link(opts) do
    canvas_id = Keyword.fetch!(opts, :canvas_id)
    GenServer.start_link(__MODULE__, opts, name: via(canvas_id))
  end

  @impl true
  def init(opts) do
    canvas_id = Keyword.fetch!(opts, :canvas_id)

    case Chat.get_canvas(canvas_id) do
      nil ->
        {:stop, :canvas_not_found}

      %Canvas{} = canvas ->
        document =
          case canvas.document do
            %{"version" => _, "root" => _} = doc -> doc
            _ -> CanvasDocument.new()
          end

        revision = CanvasDocument.revision(document)
        revision = if revision < 1, do: 1, else: revision

        {:ok,
         %State{
           canvas_id: canvas_id,
           space_id: canvas.space_id,
           document: document,
           revision: revision
         }}
    end
  end

  @impl true
  def handle_call({:restore, actor, source, expected}, _from, state) do
    # Await prior write-through children so none can land an old document
    # after this synchronous restore. DOWN messages make this a barrier,
    # rather than a polling delay. Ordinary patches remain asynchronous.
    case await_writes(state.pending_writes) do
      {:ok, _} ->
        state = %{state | pending_writes: %{}}

        case Platform.Chat.Canvas.Restore.perform(state, actor, source, expected) do
          {:ok, canvas, refs} ->
            revision = CanvasDocument.revision(canvas.document)
            Chat.publish_canvas_updated(canvas)

            ChatPubSub.broadcast_canvas(
              canvas.id,
              {:canvas_patched, canvas.id, revision, [{:replace_document, canvas.document}]}
            )

            {:reply, {:ok, revision},
             %{state | document: canvas.document, revision: revision, embed_refs: refs}}

          error ->
            {:reply, error, state}
        end

      {:timeout, remaining} ->
        {:reply, {:error, :persistence_pending}, %{state | pending_writes: remaining}}
    end
  end

  @impl true
  def handle_call({:move, actor, destination_id}, _from, state) do
    case Platform.Files.CanvasMove.perform(actor, state.canvas_id, destination_id) do
      {:ok, canvas} ->
        {:reply, {:ok, canvas}, %{state | space_id: canvas.space_id, embed_refs: %{}}}

      error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_call(
        {:apply_patches, operations, base_revision, written_by_attribution},
        _from,
        %State{} = state
      ) do
    # Task 01a01041 stage 2: an `{:error, reason}` arm used to close this
    # `case`, and the compiler reported it as unreachable. It is:
    # `apply_with_rebase/3` is total over `{:ok, doc, rev} | {:conflict,
    # payload}` on all three of its `cond` branches, and the one place a
    # genuine failure arises — `apply_at_head/3`'s `CanvasPatch.apply_many/2`
    # returning `{:error, reason}` — deliberately CONVERTS it into a
    # `{:conflict, …}` with a classified rejection. That is ADR 0036's
    # rebase-or-reject contract: `:conflict` IS this call's failure channel,
    # and the public `canvas_patch` tool documents a structured rejection
    # reason rather than an error tuple. So the callee is not missing an error
    # return — it has no error return by design, and the dead arm was removed
    # rather than the callee widened. An unexpected shape now raises
    # `WithClauseError` here instead of being reshaped into `{:error, _}`.
    # The one `{:error, _}` arm below is the scripted-embed stamp's, which is
    # a genuine refusal and not a rebase outcome (task 01a1316b-677a).
    with :ok <- Platform.Files.CanvasMove.authorize_patch(state.canvas_id, written_by_attribution),
         {:ok, new_document, new_revision} <- apply_with_rebase(state, operations, base_revision),
         # Task 01a1316b-677a: every embed's `prototype_ref` is (re)stamped
         # here, before the write is persisted or broadcast, at the same
         # revision. A refusal (`prototypes_disabled`, ...) is an
         # `{:error, %{code, message}}` and leaves the state untouched.
         {:ok, new_document, embed_refs} <-
           ScriptedEmbeds.stamp(new_document, %{
             canvas_id: state.canvas_id,
             space_id: state.space_id,
             actor: written_by_attribution,
             verified: state.embed_refs
           }) do
      pending =
        persist_and_announce(
          state,
          new_document,
          new_revision,
          operations,
          written_by_attribution
        )

      writes =
        if pending,
          do: Map.put(state.pending_writes, elem(pending, 0), elem(pending, 1)),
          else: state.pending_writes

      {:reply, {:ok, new_revision},
       %State{
         state
         | document: new_document,
           revision: new_revision,
           embed_refs: embed_refs,
           pending_writes: writes
       }}
    else
      {:conflict, payload} ->
        {:reply, {:conflict, payload}, state}

      {:error, error} ->
        {:reply, {:error, error}, state}
    end
  end

  # Backwards-compatible 3-arity variant — direct callers (older tests and
  # anything that hasn't migrated to apply_patches/4) still work, attribution
  # defaults to "unknown".
  def handle_call({:apply_patches, operations, base_revision}, from, %State{} = state) do
    handle_call({:apply_patches, operations, base_revision, %{}}, from, state)
  end

  def handle_call(:await_persisted, _from, %State{} = state) do
    case await_writes(state.pending_writes) do
      {:ok, _} ->
        {:reply, :ok, %{state | pending_writes: %{}}}

      {:timeout, left} ->
        {:reply, {:error, :persistence_pending}, %{state | pending_writes: left}}
    end
  end

  def handle_call(:describe, _from, %State{} = state) do
    {:reply, {:ok, %{document: state.document, revision: state.revision}}, state}
  end

  defp persist_and_announce(state, new_document, new_revision, operations, written_by_attribution) do
    pending =
      persist_async(
        state.canvas_id,
        new_document,
        new_revision,
        operations,
        written_by_attribution
      )

    ChatPubSub.broadcast_canvas(
      state.canvas_id,
      {:canvas_patched, state.canvas_id, new_revision, operations}
    )

    :telemetry.execute(
      [:platform, :chat, :canvas_patched],
      %{system_time: System.system_time()},
      %{
        canvas_id: state.canvas_id,
        space_id: state.space_id,
        revision: new_revision,
        op_count: length(operations)
      }
    )

    pending
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, %{state | pending_writes: Map.delete(state.pending_writes, ref)}}

  defp await_writes(writes),
    do: await_writes(writes, System.monotonic_time(:millisecond) + 10_000)

  defp await_writes(writes, _deadline) when map_size(writes) == 0, do: {:ok, %{}}

  defp await_writes(writes, deadline) do
    {ref, pid} = Enum.at(writes, 0)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> await_writes(Map.delete(writes, ref), deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, writes}
    end
  end

  # ── Rebase-or-reject core ───────────────────────────────────────────────

  defp apply_with_rebase(%State{revision: current} = state, operations, base_revision) do
    cond do
      base_revision == current ->
        apply_at_head(state.document, operations, current)

      base_revision > current ->
        # Client claims a future revision — impossible; treat as stale.
        {:conflict,
         %{
           reason: :too_stale,
           offending_op_index: 0,
           offending_node_id: nil,
           current_revision: current,
           tree: state.document,
           message: "base_revision #{base_revision} ahead of current #{current}"
         }}

      true ->
        try_rebase(state.document, operations, current)
    end
  end

  defp apply_at_head(document, operations, current_revision) do
    case CanvasPatch.apply_many(document, operations) do
      {:ok, new_document} ->
        {:ok, new_document, current_revision + 1}

      {:error, reason} ->
        {:conflict, classify_rejection(operations, document, reason, current_revision)}
    end
  end

  defp try_rebase(document, operations, current_revision) do
    # Rebase heuristic: replay operations against current document. If the
    # target node is still present for each op and the resulting tree
    # validates, accept; otherwise reject with the rebase reason.
    if rebase_safe?(operations, document) do
      apply_at_head(document, operations, current_revision)
    else
      {:conflict,
       %{
         reason: :target_deleted,
         offending_op_index: offending_index(operations, document),
         offending_node_id: offending_node_id(operations, document),
         current_revision: current_revision,
         tree: document,
         message: "patch target no longer exists at current revision"
       }}
    end
  end

  defp rebase_safe?(operations, document) do
    Enum.all?(operations, fn op ->
      case op_target(op) do
        nil -> true
        id -> CanvasDocument.get_node(document, id) != nil
      end
    end)
  end

  defp op_target({:set_props, id, _}), do: id
  defp op_target({:replace_children, id, _}), do: id
  defp op_target({:append_child, id, _}), do: id
  defp op_target({:delete_node, id}), do: id
  defp op_target({:replace_document, _}), do: nil
  defp op_target(_), do: nil

  defp offending_index(operations, document) do
    operations
    |> Enum.with_index()
    |> Enum.find_value(0, fn {op, idx} ->
      case op_target(op) do
        nil -> nil
        id -> if CanvasDocument.get_node(document, id) == nil, do: idx, else: nil
      end
    end)
  end

  defp offending_node_id(operations, document) do
    Enum.find_value(operations, fn op ->
      case op_target(op) do
        nil -> nil
        id -> if CanvasDocument.get_node(document, id) == nil, do: id, else: nil
      end
    end)
  end

  defp classify_rejection(operations, document, reason, current_revision)
       when is_binary(reason) do
    cond do
      String.contains?(reason, "not found") ->
        %{
          reason: :target_deleted,
          offending_op_index: offending_index(operations, document),
          offending_node_id: offending_node_id(operations, document),
          current_revision: current_revision,
          message: reason
        }

      String.contains?(reason, "not allowed") ->
        %{
          reason: :illegal_child,
          offending_op_index: 0,
          offending_node_id: nil,
          current_revision: current_revision,
          message: reason
        }

      String.contains?(reason, "unsupported") ->
        %{
          reason: :unknown_operation,
          offending_op_index: 0,
          offending_node_id: nil,
          current_revision: current_revision,
          message: reason
        }

      true ->
        %{
          reason: :schema_violation,
          offending_op_index: 0,
          offending_node_id: nil,
          current_revision: current_revision,
          message: reason
        }
    end
  end

  # ── Persistence ─────────────────────────────────────────────────────────

  defp persist_async(canvas_id, document, revision, operations, attribution) do
    if Application.get_env(:platform, :canvas_persist_sync, false) do
      do_persist(canvas_id, document, revision, operations, attribution)
      nil
    else
      {:ok, pid} =
        Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
          do_persist(canvas_id, document, revision, operations, attribution)
        end)

      {Process.monitor(pid), pid}
    end
  end

  # Writes the canvas update + the canvas_versions row in a single
  # transaction so a successful patch always has a corresponding history row,
  # and a failed write never leaves a half-recorded version (task 019e0ac0).
  defp do_persist(canvas_id, document, revision, operations, attribution) do
    case Repo.get(Canvas, canvas_id) do
      nil ->
        :ok

      canvas ->
        normalized_attribution = normalize_attribution(attribution)
        ops_for_storage = ops_for_storage(operations)

        multi =
          Multi.new()
          |> Multi.update(:canvas, Canvas.changeset(canvas, %{"document" => document}))
          # Same transaction as the canvas write, deliberately: this is the hot
          # path (every patch, autosave, agent `canvas_patch`, and version
          # restore lands here), so an index write that could fail on its own
          # would be a silently unindexed canvas nobody ever hears about.
          |> CanvasSearchIndex.upsert_multi(:canvas_search, & &1.canvas)
          |> CanvasVersions.multi_insert(
            :canvas_version,
            canvas_id,
            revision,
            document,
            normalized_attribution,
            ops_for_storage
          )

        case Repo.transaction(multi) do
          {:ok, %{canvas: updated}} ->
            # Mirror Chat.update_canvas's broadcast — the LiveView listens on
            # the space topic for :canvas_updated to refresh stream-rendered
            # canvas messages.
            Chat.publish_canvas_updated(updated)
            :ok

          {:error, step, reason, _} ->
            Logger.warning(
              "[Canvas.Server] persist failed canvas=#{canvas_id} step=#{inspect(step)} " <>
                "reason=#{inspect(reason)}"
            )
        end
    end
  end

  # Tuples don't survive JSONB encoding — ops are stored as the same `[op_name,
  # ...args]` shape that arrives over the wire from the MCP layer. Internal
  # callers may pass the tuple form (`{:set_props, id, props}`); convert here.
  defp ops_for_storage(nil), do: nil
  defp ops_for_storage([]), do: []

  defp ops_for_storage(ops) when is_list(ops) do
    Enum.map(ops, fn
      {name, a, b} when is_atom(name) -> [Atom.to_string(name), a, b]
      {name, a} when is_atom(name) -> [Atom.to_string(name), a]
      {name, a, b, c} when is_atom(name) -> [Atom.to_string(name), a, b, c]
      list when is_list(list) -> list
      other -> other
    end)
  end

  defp normalize_attribution(attr) when is_map(attr) and map_size(attr) > 0 do
    CanvasVersions.attribution_from_fields(attr)
  end

  defp normalize_attribution(_), do: %{"type" => "unknown"}

  defp via(canvas_id), do: {:via, Registry, {Platform.Chat.Registry, {:canvas, canvas_id}}}
end
