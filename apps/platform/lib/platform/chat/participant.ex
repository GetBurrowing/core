defmodule Platform.Chat.Participant do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  # "system" types the synthetic per-space TaskRouter participant minted by
  # `Platform.Orchestration.ExecutionSpace.ensure_system_participant/1`. It is
  # a distinct kind, not an agent: no `agents` row resolves it, so counting it
  # in an agent roster inflates every space health denominator. Rejected
  # alternative: a metadata flag or id prefix — every consumer would have to
  # remember a filter, and the ones that forget fail silently.
  @participant_types ~w(user agent system)
  @roles ~w(member admin observer principal)
  # "off" is the human-only, per-space Off setting (task 01a14a91): only a
  # direct mention of the person notifies. `Platform.Chat.AttentionRouter`
  # applies it as gate 3 of its human gate order. Meaningless on agent rows.
  @attention_modes ~w(mention heartbeat active all off)

  schema "chat_participants" do
    field(:space_id, :binary_id)
    field(:participant_type, :string)
    field(:participant_id, :binary_id)
    field(:role, :string, default: "member")
    field(:display_name, :string)
    field(:avatar_url, :string)
    field(:last_read_message_id, :binary_id)
    field(:attention_mode, :string, default: "mention")
    field(:attention_config, :map, default: %{})
    field(:joined_at, :utc_datetime_usec)

    # NULL = unbounded history (pre-existing row, or a dispatch-side add via
    # `Platform.Chat.DispatchMembership.ensure_writable/3`). A timestamp means
    # the row was created by a mention grant and its history is bounded from
    # that instant (task 01a0ac64-a959-7001-9ca2-e429535a1bb2).
    field(:history_visible_from, :utc_datetime_usec)

    # An agent participant a space member has silenced (task 01a1557a-8f80
    # stage 1): mention-only. `Platform.Chat.AttentionRouter` never hands it
    # an un-mentioned message; an @mention still routes. Written only by
    # `Platform.Chat.set_agent_silenced/4`. Meaningless on a user row.
    field(:silenced, :boolean, default: false)
  end

  def changeset(participant, attrs) do
    participant
    |> cast(attrs, [
      :space_id,
      :participant_type,
      :participant_id,
      :role,
      :display_name,
      :avatar_url,
      :last_read_message_id,
      :attention_mode,
      :attention_config,
      :joined_at,
      :history_visible_from,
      :silenced
    ])
    |> validate_required([:space_id, :participant_type, :participant_id, :role, :joined_at])
    |> validate_inclusion(:participant_type, @participant_types)
    |> validate_inclusion(:role, @roles)
    |> validate_inclusion(:attention_mode, @attention_modes)
    |> unique_constraint(:participant_id, name: :chat_participants_unique)
  end

  # The person deliberately picked their per-space notification mode (task
  # 01a2c911). Written only by `Platform.Chat.set_notification_mode/3` and
  # removed only by `Platform.Chat.reset_notification_mode/2`, inside the
  # existing `attention_config` map (no column of its own). Read only where a
  # space kind has a default other than the stored "mention": a people-only
  # group, see `Platform.Chat.effective_notification_mode/3`.
  @notification_mode_chosen_key "notification_mode_chosen"

  @doc "The `attention_config` key that marks an explicitly chosen notification mode."
  @spec notification_mode_chosen_key() :: String.t()
  def notification_mode_chosen_key, do: @notification_mode_chosen_key

  @doc """
  Whether this row's notification mode was explicitly chosen by its person,
  as opposed to following the space's default. Pure. Rows written before the
  marker existed carry none and count as following the default.
  """
  @spec notification_mode_chosen?(term()) :: boolean()
  def notification_mode_chosen?(%__MODULE__{
        attention_config: %{@notification_mode_chosen_key => true}
      }),
      do: true

  def notification_mode_chosen?(_participant), do: false
end
