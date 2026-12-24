defmodule PlatformWeb.AgentLlmRelayPool do
  @moduledoc """
  The connections metered agents' model calls take to the usage gateway (task
  01a29e90): how many there are, and what a call gets when none is free.

  An answer streams over its connection until its end, so a call holds one for
  as long as the model writes.

  ## The numbers

    * A POOL OF ITS OWN. Req starts one pool for each set of options, and
      everybody with the same options shares it. With the `connect_options` most
      of core uses, long agent streams would take the connections away from
      meeting transcription and the Burrow Cloud link. `:size` is what makes
      these options different from theirs.
    * 50 CONNECTIONS for each gateway host. A Claude agent holds one stream and
      makes short calls beside it, a Codex agent one for each conversation it is
      in, so 50 is about 25 agents with two calls each at the same moment. More
      would not help: the gateway's own limit on connections to a model provider
      is shared by all installs. Raise this only together with that. And no size
      stops an agent that runs away, as each may start 60 calls a minute, so a
      call that finds no connection must do no harm.
    * 5 SECONDS to wait for one. Ordinary answers take 5 to 60 seconds, so
      connections come free many times in 5. A longer wait would keep calls
      queued whose engine has gone, which core cannot see, and engines try again
      by themselves: a failing Codex turn makes about 30 calls, so with this wait
      it has about 3 minutes of chances.
    * 10 SECONDS to connect, as elsewhere in core.

  ## No connection

  `post/2` answers `{:error, :pool_full}` when the wait is over and
  `{:error, :no_connection}` when the pool stopped under a waiting call. Both
  come before anything is sent, so the call was free. Everything else is what
  `Req.post/2` does, also what it raises.

  Finch has no exception of its own for a full pool, so it is known by the start
  of its message. Should a later Finch change that text, such a call is raised
  and counts, which is the safe side, and `AgentLlmRelayPoolTest`, which fills a
  real pool, goes red.

  A full pool is logged once a minute and node, with no agent: it is about all of
  them. To find the cause, look for the agents that hold long calls.
  """

  require Logger

  alias Platform.Hosting.AgentGuard

  @size 50
  @pool_timeout_ms 5_000
  @connect_timeout_ms 10_000

  @doc """
  The Req options for a call to the gateway. `overrides` replace single ones
  inside `:finch`, for a test. Req refuses `:connect_options` beside them.
  """
  @spec options(keyword()) :: keyword()
  def options(overrides \\ []) do
    [
      finch:
        Keyword.merge(
          [
            size: @size,
            pool_timeout: @pool_timeout_ms,
            conn_opts: [transport_opts: [timeout: @connect_timeout_ms]]
          ],
          overrides
        )
    ]
  end

  @doc "`Req.post/2`, but a call that got no connection returns an error."
  @spec post(Req.Request.t(), keyword()) ::
          {:ok, Req.Response.t()}
          | {:error, :pool_full | :no_connection | Exception.t()}
  def post(%Req.Request{} = req, opts) do
    Req.post(req, opts)
  rescue
    exception in RuntimeError ->
      if pool_full?(exception) do
        log_pool_full(req)
        {:error, :pool_full}
      else
        reraise exception, __STACKTRACE__
      end
  catch
    :exit, {_reason, {NimblePool, :checkout, _args}} -> {:error, :no_connection}
  end

  defp pool_full?(%RuntimeError{message: message}),
    do: String.starts_with?(message, "Finch was unable to provide a connection")

  defp log_pool_full(req) do
    if AgentGuard.first_this_minute?(:pool_full) do
      finch = req.options[:finch] || []

      Logger.warning(
        "[agent_llm_relay] pool full: all #{finch[:size]} connections to the gateway " <>
          "stayed busy for #{finch[:pool_timeout]} ms"
      )
    end
  end
end
