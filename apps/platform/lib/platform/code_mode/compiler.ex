defmodule Platform.CodeMode.Compiler do
  @moduledoc """
  Compiles code mode's wasm once per node, after the node's first answer (task 01a2ad41).

  Compiling takes about half a second, more with few processors, and hardly any request
  needs it. So it no longer holds up the start: the first HTTP answer sets it off. A run
  that comes earlier asks for it here and waits until it is there
  (`Platform.CodeMode.Runtime.run/3`). This process does one thing at a time, so however
  many runs wait, it is compiled once.

  The artifact is still checked when the node starts: one that is not the pinned one
  stops the start. It is not shipped compiled, because compiled code fits only the
  processor it was compiled on.
  """

  use GenServer

  require Logger

  alias Platform.CodeMode.Runtime

  @answered [:bandit, :request, :stop]

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  The compiled artifact, however long that takes. Without this process, as in
  `bin/platform eval`, the caller compiles it.
  """
  @spec compiled(GenServer.server()) :: {:ok, term()}
  def compiled(server \\ __MODULE__) do
    if GenServer.whereis(server) do
      case GenServer.call(server, :compiled, :infinity) do
        {:ok, compiled} -> {:ok, compiled}
        {:error, error} -> raise error
      end
    else
      Runtime.compile()
    end
  end

  @impl true
  def init(opts) do
    _ = Runtime.artifact!()
    id = {__MODULE__, self()}
    :ok = :telemetry.attach(id, @answered, &__MODULE__.handle_answer/4, {self(), id})
    {:ok, %{compile: Keyword.get(opts, :compile, &Runtime.compile/0), compiled: nil}}
  end

  @doc false
  def handle_answer(_event, _measurements, _metadata, {pid, id}) do
    send(pid, :answered)
    :telemetry.detach(id)
  end

  @impl true
  def handle_call(:compiled, _from, state) do
    {result, state} = compile(state)
    {:reply, result, state}
  end

  @impl true
  def handle_info(:answered, state) do
    {_result, state} = compile(state)
    {:noreply, state}
  end

  defp compile(%{compiled: nil} = state) do
    {:ok, compiled} = state.compile.()
    {{:ok, compiled}, %{state | compiled: compiled}}
  rescue
    # Nobody but code mode needs it, so the node goes on; the next run tries again.
    error ->
      Logger.error("[CodeMode] compiling the wasm failed: " <> Exception.message(error))
      {{:error, error}, state}
  end

  defp compile(state), do: {{:ok, state.compiled}, state}
end
