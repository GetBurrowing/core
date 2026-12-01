defmodule Platform.Chat.AiDisclosure do
  @moduledoc """
  The AI disclosure (task 01a1934d stage 5, App Store guideline 5.1.2(i)).

  Before a person first sends a message an agent can receive, the chat shows
  a one-time notice (`PlatformWeb.ChatLive.AiDisclosureHooks`) saying:

    1. agents on this server may send what you write to them to AI providers
       chosen by the server's operator;
    2. the app's publisher receives none of it;
    3. you can use the app without agents.

  Continue records consent for that person on this install, in
  `users.preferences["ai_disclosure_acknowledged_at"]` (an ISO-8601 instant).
  Users are per install, so consent is per install: a second device of the
  same person on the same server does not ask again, another server does.

  ## When a message can reach an agent

  `reaches_agent?/2` is true when ANY of these holds for the space:

    * an agent is a participant (an agent DM, or a channel an agent is in);
    * the space names a primary or leader agent;
    * the text `@[…]`-mentions a summonable agent by name, which would
      summon it into the space (`Platform.Chat.summonable_agents_query/1`).

  It errs towards asking: a space with a silenced agent still counts.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.AttentionRouter
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Repo

  @key "ai_disclosure_acknowledged_at"

  @doc "The `users.preferences` key consent is stored under."
  @spec preference_key() :: String.t()
  def preference_key, do: @key

  @doc """
  True when the person has pressed Continue on this install. Accepts a loaded
  `%User{}` (no query) or a user id. An unknown or malformed id is `false`.
  """
  @spec acknowledged?(User.t() | binary() | nil) :: boolean()
  def acknowledged?(%User{preferences: prefs}), do: is_binary(Map.get(prefs || %{}, @key))

  def acknowledged?(user_id) when is_binary(user_id) do
    if Platform.UUID.valid?(user_id) do
      from(u in User,
        where: u.id == ^user_id,
        select: fragment("(? -> ?) IS NOT NULL", u.preferences, ^@key)
      )
      |> Repo.one()
      |> Kernel.==(true)
    else
      false
    end
  end

  def acknowledged?(_user), do: false

  @doc """
  Record consent now. Writes the ONE key with `jsonb_set`, so a preference
  written concurrently survives. Idempotent: a second call keeps the first
  instant. Returns `{:ok, user}` or `{:error, :not_found}`.
  """
  @spec acknowledge(binary()) :: {:ok, User.t()} | {:error, :not_found}
  def acknowledge(user_id) when is_binary(user_id) do
    if Platform.UUID.valid?(user_id) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      stamp = DateTime.to_iso8601(now)

      query =
        from(u in User,
          where: u.id == ^user_id,
          select: u,
          update: [
            set: [
              preferences:
                fragment(
                  "jsonb_set(coalesce(?, '{}'::jsonb), ARRAY[?]::text[], coalesce(? -> ?, to_jsonb(?::text)))",
                  u.preferences,
                  ^@key,
                  u.preferences,
                  ^@key,
                  ^stamp
                ),
              updated_at: ^DateTime.to_naive(now)
            ]
          ]
        )

      case Repo.update_all(query, []) do
        {1, [user]} -> {:ok, user}
        {0, _} -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  def acknowledge(_user_id), do: {:error, :not_found}

  @doc """
  True when a message with `content` posted in `space` can reach an agent.
  See the moduledoc for the three cases.
  """
  @spec reaches_agent?(Space.t() | nil, String.t() | nil) :: boolean()
  def reaches_agent?(%Space{} = space, content) do
    not is_nil(space.primary_agent_id) or not is_nil(space.leader_agent_id) or
      agent_participant?(space.id) or mentions_agent?(space, content)
  end

  def reaches_agent?(_space, _content), do: false

  defp agent_participant?(space_id) do
    from(p in Participant,
      where: p.space_id == ^space_id and p.participant_type == "agent"
    )
    |> Repo.exists?()
  end

  defp mentions_agent?(space, content) when is_binary(content) do
    names =
      for %{kind: :name, value: name} <- AttentionRouter.extract_mention_tokens(content),
          do: String.downcase(String.trim(name))

    case names do
      [] ->
        false

      names ->
        space
        |> Chat.summonable_agents_query()
        |> where([a], fragment("lower(?)", a.name) in ^names)
        |> Repo.exists?()
    end
  end

  defp mentions_agent?(_space, _content), do: false
end
