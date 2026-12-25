defmodule Platform.DatabaseAway.Check do
  @moduledoc """
  Whether the database answers right now, for the pages that wait for it (task
  01a2aa81 stage 4, `GET /ready`).

  One process asks, so many waiting pages at the same moment cost one trivial query:
  who comes while it runs, or within a second after it, gets that answer.
  """

  use GenServer

  alias Platform.Repo

  @keep_ms 1_000
  @query_ms 2_000

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "False also when there is no answer in time."
  @spec answers?(GenServer.server(), timeout()) :: boolean()
  def answers?(server \\ __MODULE__, timeout \\ 8_000) do
    GenServer.call(server, :answers?, timeout)
  catch
    :exit, _ -> false
  end

  @impl true
  def init(_opts), do: {:ok, nil}

  @impl true
  def handle_call(:answers?, _from, {answer, at} = state) do
    if now() - at < @keep_ms, do: {:reply, answer, state}, else: ask()
  end

  def handle_call(:answers?, _from, nil), do: ask()

  defp ask do
    answer = query()
    {:reply, answer, {answer, now()}}
  end

  defp query do
    match?({:ok, _}, Repo.query("SELECT 1", [], timeout: @query_ms, log: false))
  catch
    # Whatever went wrong, the page goes on waiting.
    _kind, _reason -> false
  end

  defp now, do: System.monotonic_time(:millisecond)
end
