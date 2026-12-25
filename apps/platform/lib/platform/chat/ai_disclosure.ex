defmodule Platform.Chat.AiDisclosure do
  @moduledoc """
  The AI disclosure (task 01a1934d stage 5, App Store guideline 5.1.2(i)).

  Before a person first sends a message an agent can receive, the chat shows
  a one-time notice (`PlatformWeb.ChatLive.AiDisclosureHooks`) saying:

    1. agents on this server may send what you write to them to AI providers
       chosen by the server's operator;
    2. when what you write passes through the systems of the app's maker;
    3. you can use the app without agents.

  Continue records consent for that person on this install, in
  `users.preferences["ai_disclosure_v2_acknowledged_at"]` (an ISO-8601 instant).
  Users are per install, so consent is per install: a second device of the
  same person on the same server does not ask again, another server does.

  The key carries the version of the wording. Consent to an earlier wording
  is not consent to this one, so an earlier key (`ai_disclosure_acknowledged_at`,
  whose notice made an untrue statement, task 01a2a93b) is left where it is
  and never read: each person sees the notice once more. A change of meaning
  in the notice needs a new key again.

  ## When a message can reach an agent

  `reaches_agent?/2` is true when ANY of these holds for the space:

    * an agent is a participant (an agent DM, or a channel an agent is in);
    * the space names a primary or leader agent;
    * the text `@[…]`-mentions a summonable agent by name or slug, which
      would summon it into the space (`Platform.Chat.summonable_agents_query/1`,
      matched as the summon path matches, `Platform.Chat.MentionIdentity`).

  It errs towards asking: a space with a silenced agent still counts.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AttentionRouter
  alias Platform.Chat.MentionIdentity
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Repo

  @key "ai_disclosure_v2_acknowledged_at"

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
  The gate every surface that sends a person's words calls before posting
  them (task 01a1934d): ChatLive's composer
  (`PlatformWeb.ChatLive.AiDisclosureHooks`), the Voice tab
  (`PlatformWeb.VoiceLive`: a server voice session, a typed turn, an
  on-device turn), and the app API's sends (`POST /api/app/spaces/:id/messages`
  and `/uploads`, which the share sheet and Siri use, and
  `POST /api/app/voice/turns`).

  `:ok` when the words cannot reach an agent (`reaches_agent?/2`), when the
  person has already pressed Continue on this install, or when there is no
  person (`user` nil). Otherwise `{:error, :ai_disclosure_required}`: an
  interactive surface shows the notice, an API answers 403
  `ai_disclosure_required`, and nothing is posted.

  `user` is a loaded `%User{}`, a map with its `:id`, or a user id. The
  target is a `%Space{}` or a space id, or an `%Agent{}` for words spoken
  straight to that agent (the Voice tab). Agents posting never come here.
  """
  @spec check(
          User.t() | map() | binary() | nil,
          Space.t() | Agent.t() | binary() | nil,
          String.t() | nil
        ) ::
          :ok | {:error, :ai_disclosure_required}
  def check(nil, _target, _content), do: :ok

  def check(user, target, content) do
    cond do
      user_ack?(user) -> :ok
      not reaches?(target, content) -> :ok
      true -> {:error, :ai_disclosure_required}
    end
  end

  # Words addressed to an agent itself (the Voice tab's partner) always
  # reach it.
  defp reaches?(%Agent{}, _content), do: true
  defp reaches?(target, content), do: reaches_agent?(load_space(target), content)

  # A loaded user whose record already says yes costs no query; one that
  # says no is re-read, since consent may have been given on another device
  # after it was loaded.
  defp user_ack?(%User{id: id} = user), do: acknowledged?(user) or acknowledged?(id)
  defp user_ack?(%{id: id}), do: acknowledged?(id)
  defp user_ack?(user_id), do: acknowledged?(user_id)

  defp load_space(%Space{} = space), do: space

  defp load_space(space_id) when is_binary(space_id) do
    if Platform.UUID.valid?(space_id), do: Repo.get(Space, space_id), else: nil
  end

  defp load_space(_space), do: nil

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

  # The summon path's own rule (`Platform.Chat.MentionIdentity`): a bracketed
  # token naming a summonable agent by its name OR its slug. Matching names
  # only let `@[<slug>]` summon an agent with no notice (task 01a1934d
  # stage 7).
  defp mentions_agent?(space, content) when is_binary(content) do
    case AttentionRouter.extract_bracketed_tokens(String.downcase(content)) do
      {[], _legacy_zone} ->
        false

      {tokens, _legacy_zone} ->
        space
        |> Chat.summonable_agents_query()
        |> Repo.all()
        |> Enum.any?(&MentionIdentity.agent_named?(&1, tokens))
    end
  end

  defp mentions_agent?(_space, _content), do: false
end
