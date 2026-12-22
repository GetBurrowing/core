defmodule Platform.WaitingMessageFixtures do
  @moduledoc """
  Chat messages an agent still owes an answer, for tests of core's LLM relay
  (task 01a29c15): a person or an agent posts, the delivery is recorded the way
  `Platform.Chat.AgentResponder` records it, and the message is rendered in the
  `<channel>` tag every engine puts in its request body.

  The routing reason is the test's to choose, so the agent takes no seat in the
  space unless a test posts or reacts as it: a seated agent would be routed to
  for real as well.
  """

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.ReplyFailure

  @doc "A channel. Refused calls are told by reason, not by kind of space."
  def space! do
    {:ok, space} =
      Chat.create_space(%{
        name: "Relay",
        slug: "relay-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    space
  end

  @doc "Seat a person in `space`."
  def person!(space, name \\ "Alice") do
    {:ok, person} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    person
  end

  @doc "Seat `agent` in `space`, so a test can post or react as it."
  def seat!(space, %Agent{} = agent) do
    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: agent.name)
    participant
  end

  def post!(space, participant, content \\ "hello there") do
    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: content
      })

    message
  end

  @doc "Record that `message` was delivered to `agent`, routed for `reason`."
  def deliver!(%Agent{} = agent, message, reason \\ :directed) do
    :ok = ReplyFailure.remember_delivery(%{agent: agent, message: message, reason: reason})
    message
  end

  @doc "A person's message in a space of its own, delivered to `agent`."
  def waiting_message!(%Agent{} = agent, reason \\ :directed) do
    space = space!()
    {space, deliver!(agent, post!(space, person!(space)), reason)}
  end

  @doc "`message` as the engines' bridges hand it to the model."
  def channel_tag(message, reason \\ :directed) do
    ~s(<channel source="burrow" space_id="#{message.space_id}" message_id="#{message.id}" ) <>
      ~s(reason="#{reason}" author="Alice">\n#{message.content}\n</channel>)
  end

  @doc "The reply-failure notices in `space`."
  def notices(space) do
    space.id |> Chat.list_messages(limit: 100) |> Enum.filter(&ReplyFailure.notice?/1)
  end

  @doc "The messages in `space` that have a notice, one id per notice, sorted."
  def told(space), do: space |> notices() |> Enum.map(& &1.metadata["message_id"]) |> Enum.sort()
end
