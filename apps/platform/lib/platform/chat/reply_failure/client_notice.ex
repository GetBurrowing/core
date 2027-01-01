defmodule Platform.Chat.ReplyFailure.ClientNotice do
  @moduledoc """
  Lines an agent's own client posts in the agent's name when a turn did not
  happen or did not finish (task 01a2cdeb-95e6). They say nothing the agent
  said, so they answer nothing: an agent whose every turn fails would otherwise
  look like one that replies at once, and be prodded again at once.

  burrow-cli posts them for the agents it runs itself (Codex, and the engine
  behind `burrow pi`), because the runtime channel has no event for a failed
  turn. Such a message carries NO mark: its metadata is that of any reply
  (`"source" => "external_runtime"`), so the text is all there is to go by.
  This module is the one place that knows those texts, matched whole, from the
  first character to the last. They are constants in burrow-cli's
  `src/codex/bridge.ts` and `src/pi/bridge.ts`; the forms with a reason in
  backticks are what Codex agents posted before 0.33.0 and what `burrow pi`
  still posts for an endpoint a person chose.

  Not recognised: a harness that words its own failures (Hermes, OpenClaw), an
  agent that replies "I could not do that", and any line burrow-cli changes.
  """

  import Ecto.Query

  @exact [
    "Something went wrong and I couldn't finish that. Please try again in a few minutes.",
    "I can't reach my model right now."
  ]

  # LIKE patterns. The last one is posted just before a turn, about messages
  # the client dropped.
  @like [
    "I could not complete that turn — `%`.",
    "I could not start a turn for % message(s) — `%`.",
    "% message(s) sent to me in this space while I was busy were NOT delivered to me " <>
      "(backlog limit %). Please resend anything still needed."
  ]

  @doc "Leave these lines out of a query on `Platform.Chat.Message`."
  @spec exclude(Ecto.Queryable.t()) :: Ecto.Query.t()
  def exclude(query) do
    where(
      query,
      [m],
      is_nil(m.content) or
        (m.content not in ^@exact and
           not fragment("? LIKE ANY (?)", m.content, type(^@like, {:array, :string})))
    )
  end
end
