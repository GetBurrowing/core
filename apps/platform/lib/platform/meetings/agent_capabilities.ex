defmodule Platform.Meetings.AgentCapabilities do
  @moduledoc """
  The one agent-capability predicate (task 01a23353 stage 1): what an agent
  can do for a person who wants to talk to it, as TWO answers, never one
  boolean.

    * `can_answer_turns` - will a turn sent to this agent (typed, or spoken
      and transcribed on the device) get an answer?
    * `can_join_call` - can this agent take a seat in a meeting call?

  An agent can answer turns and still be unable to join a call (a chat-only
  harness), so collapsing the two would hide exactly the case the meeting
  invite rail has to show.

  This module composes Meetings, Chat and Federation reads, so it lives
  here rather than in `Platform.Agents`, which depends on none of them;
  that keeps `Chat -> AgentCapabilities -> Chat` from becoming a module
  cycle through the base agents context.

  `Platform.Meetings.OnDeviceVoice.answerable?/1` is a delegate to
  `can_answer_turns/1`.
  """

  alias Platform.Agents.{Agent, AgentRuntime, CodexAuth}
  alias Platform.Chat
  alias Platform.Chat.ReplyFailure
  alias Platform.Federation
  alias Platform.Meetings
  alias Platform.Meetings.{SenderSeed, VoiceFrontDoor}

  @chat_only_harness "openai_compatible"

  @type turns_reason ::
          :sender_only | :no_relay_target | :runtime_offline | :not_connected | :no_brain
  @type call_reason :: :sender_only | :chat_only | :no_runtime | :voice_runtime_offline
  @type t :: %{
          can_answer_turns: :ok | {:error, turns_reason()},
          can_join_call: :ok | {:error, call_reason()}
        }

  @doc """
  Both answers for `agent`.

  `opts[:credentials]` is a precomputed `CodexAuth.credentials/0` result
  (`{:ok, _}` or `{:error, _}`), so a caller checking a list of agents reads
  the credentials file once.
  """
  @spec capabilities(Agent.t() | nil, keyword()) :: t()
  def capabilities(agent, opts \\ []) do
    opts = with_credentials(opts)

    %{
      can_answer_turns: can_answer_turns(agent, opts),
      can_join_call: can_join_call(agent, opts)
    }
  end

  @doc """
  Whether a turn sent to `agent` will be answered. First match wins:

    1. the meetings sender agent (`SenderSeed.slug/0`) only sends invites:
       `{:error, :sender_only}`, whatever credentials are present;
    2. the front door (`VoiceFrontDoor.front_door?/1`) answers by relaying,
       so it is `:ok` only when at least one other agent from
       `Chat.list_agents_for_picker/0` (not the front door, not the sender)
       can answer turns, else `{:error, :no_relay_target}`;
    3. a `runtime_type: "external"` agent needs its runtime alive
       (`ReplyFailure.runtime_alive?/1`). When it is not, a runtime that has
       connected before (`AgentRuntime.last_connected_at`, written on every
       channel join by `Federation.touch_last_connected/2`) is
       `{:error, :runtime_offline}`: it was reachable and dropped. One that
       never connected (provisioned by Connect your AI and not yet started,
       or no runtime row at all) is `{:error, :not_connected}`: nothing can
       answer through it yet;
    4. a `kind: "external"` HTTP agent is `:ok` (its endpoint is called);
    5. any other agent is built-in and answers through the model
       credentials: `:ok` when `CodexAuth.credentials/0` succeeds, else
       `{:error, :no_brain}`;
    6. nil is `{:error, :no_brain}`.

  The front door's relay list is read from `Chat.list_agents_for_picker/0`
  directly, never from `Chat.dm_agent_candidates/3`, which filters through
  this predicate.
  """
  @spec can_answer_turns(Agent.t() | nil, keyword()) :: :ok | {:error, turns_reason()}
  def can_answer_turns(agent, opts \\ [])

  def can_answer_turns(%Agent{} = agent, opts) do
    cond do
      sender?(agent) ->
        {:error, :sender_only}

      VoiceFrontDoor.front_door?(agent) ->
        opts = with_credentials(opts)

        if Enum.any?(relay_targets(), &(own_brain(&1, opts) == :ok)),
          do: :ok,
          else: {:error, :no_relay_target}

      true ->
        own_brain(agent, opts)
    end
  end

  def can_answer_turns(_agent, _opts), do: {:error, :no_brain}

  @doc """
  Whether `agent` can take a seat in a meeting call. First match wins:

    1. the meetings sender agent: `{:error, :sender_only}`;
    2. a chat-only agent: `{:error, :chat_only}` when any of its runtimes
       (`Federation.runtimes_for_agent/1`) runs the `openai_compatible`
       harness and none declares `Meetings.voice_feature/0`, or when
       `Meetings.join_capability/1` is `:incapable`;
    3. otherwise `Meetings.voice_reachable?/1` as-is (`:ok`,
       `{:error, :no_runtime}`, `{:error, :voice_runtime_offline}`).

  nil is `{:error, :no_runtime}`.
  """
  @spec can_join_call(Agent.t() | nil, keyword()) :: :ok | {:error, call_reason()}
  def can_join_call(agent, opts \\ [])

  def can_join_call(%Agent{} = agent, _opts) do
    cond do
      sender?(agent) -> {:error, :sender_only}
      chat_only?(agent) -> {:error, :chat_only}
      true -> Meetings.voice_reachable?(agent)
    end
  end

  def can_join_call(_agent, _opts), do: {:error, :no_runtime}

  defp sender?(%Agent{slug: slug}), do: slug == SenderSeed.slug()

  # The agents the front door can relay a turn to. Neither the front door
  # nor the sender is ever a relay target, so this never recurses.
  defp relay_targets do
    Chat.list_agents_for_picker()
    |> Enum.reject(&(VoiceFrontDoor.front_door?(&1) or sender?(&1)))
  end

  defp own_brain(%Agent{} = agent, opts) do
    cond do
      sender?(agent) ->
        {:error, :sender_only}

      agent.runtime_type == "external" ->
        cond do
          ReplyFailure.runtime_alive?(agent) -> :ok
          ever_connected?(agent) -> {:error, :runtime_offline}
          true -> {:error, :not_connected}
        end

      agent.kind == "external" ->
        :ok

      true ->
        case credentials(opts) do
          {:ok, _credentials} -> :ok
          _ -> {:error, :no_brain}
        end
    end
  end

  defp ever_connected?(%Agent{} = agent) do
    match?(%AgentRuntime{last_connected_at: %DateTime{}}, Federation.get_runtime_for_agent(agent))
  end

  defp chat_only?(%Agent{} = agent) do
    runtimes = Federation.runtimes_for_agent(agent)

    chat_only_harness? =
      Enum.any?(runtimes, &match?(%AgentRuntime{harness: @chat_only_harness}, &1)) and
        not Enum.any?(runtimes, &declares_voice?/1)

    chat_only_harness? or Meetings.join_capability(agent) == :incapable
  end

  defp declares_voice?(%AgentRuntime{metadata: metadata}) do
    case Federation.declared_features(metadata) do
      features when is_list(features) -> Meetings.voice_feature() in features
      :undeclared -> false
    end
  end

  defp with_credentials(opts) do
    if Keyword.has_key?(opts, :credentials),
      do: opts,
      else: Keyword.put(opts, :credentials, CodexAuth.credentials())
  end

  defp credentials(opts) do
    case Keyword.fetch(opts, :credentials) do
      {:ok, credentials} -> credentials
      :error -> CodexAuth.credentials()
    end
  end
end
