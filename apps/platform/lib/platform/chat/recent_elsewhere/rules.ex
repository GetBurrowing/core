defmodule Platform.Chat.RecentElsewhere.Rules do
  @moduledoc """
  The one admissibility check on a source space of the "Recently, elsewhere"
  block (task 01a233b6).

  There is no flow rule: the block is not filtered by who is asking, and
  content from any of the agent's channel, dm or group spaces may appear in
  any space the agent is addressed in (ruled 2026-12-01: "No rules").

  `same_tenant?/2` is not a privacy rule. It keeps one tenant's content out
  of another tenant's spaces, because an agent with no org of its own may
  sit in spaces of two tenants today.

  ## A destination's audience

  A destination with an org is that org's room. A destination with no org
  (DMs and groups are minted with `org_id = NULL`) belongs to whoever is in
  it, so its tenancy is read from its HUMAN participants, each resolved with
  `Platform.Tenancy.visibility/1`, the single answer to "which orgs may this
  person see". It is resolved at build time, once per dispatch, so a
  membership change applies to the next dispatch.

  ## A source's audience

  A source is resolved the same way (stage 4): a DM or group belongs to the
  orgs of the humans in it, so an org-A-only person's DM never reaches an
  org-B room or a conversation with an org-B-only person, while within one
  company DM content flows freely.

  ## Root membership is a reader's, never a source's (stage 5)

  Root membership widens what a reader sees, never where a member's DM
  goes. On the destination side a root-org member is `:root_all` (from
  `Platform.Tenancy.visibility/1`) and may be shown every org's content.
  On the source side the same person is resolved to the orgs they are
  actually a member of (`Platform.Tenancy.viewer_org_ids_query/1`: root
  plus any others), so their DM reaches root rooms and any room whose
  readers all share one of those orgs, and never another company's room.
  On a normal install every signed-in human is a root member, so there
  everything still flows.
  """

  import Ecto.Query

  alias Platform.Chat.Participant
  alias Platform.Repo
  alias Platform.Tenancy

  @typedoc """
  `{:org, org_id}` for a destination with an org; `{:humans, visibilities}`
  for one without, one `t:Platform.Tenancy.visibility/0` per human.
  """
  @type audience :: {:org, Ecto.UUID.t()} | {:humans, [Tenancy.visibility()]}

  @doc """
  The audience of `destination`: its org, or for a space with no org the
  visibility of each human participant in it.
  """
  @spec audience(%{id: Ecto.UUID.t(), org_id: term()}) :: audience()
  def audience(%{org_id: org_id}) when is_binary(org_id), do: {:org, org_id}

  def audience(%{id: space_id}) when is_binary(space_id) do
    {:humans, space_id |> human_ids() |> Enum.map(&Tenancy.visibility(%{id: &1}))}
  end

  defp human_ids(space_id) do
    Repo.all(
      from(p in Participant,
        where: p.space_id == ^space_id and p.participant_type == "user",
        distinct: true,
        select: p.participant_id
      )
    )
  end

  @doc """
  May `source` content appear in a destination with this `audience`?

  `source` is a space (`%{id, org_id}`); its own audience is resolved as
  `audience/1` does, so a source with no org (a DM or group) belongs to the orgs
  of the humans in it, exactly as a destination with no org does. Each side
  is then a list of visibilities (an org space is the one visibility
  `{:orgs, [org_id]}`), and the source is admitted only when every pair of
  a source visibility and a destination visibility is compatible:

    * the two share an org, or
    * the destination one is a root-org member (`:root_all`, who may see
      every org). A source human is never `:root_all`: a root member is
      resolved to the orgs they belong to, so root membership widens what
      a reader sees, never where a member's DM goes.

  A side with no humans (an empty list) or a human with no org (`:none`)
  admits nothing: a space nobody of any company is in belongs to no
  company that could be shown to be the same.
  """
  @spec same_tenant?(%{id: Ecto.UUID.t(), org_id: term()}, audience()) :: boolean()
  def same_tenant?(%{org_id: source_org}, {:org, destination_org}) when is_binary(source_org),
    do: source_org == destination_org

  def same_tenant?(source, audience) do
    case {source_visibilities(source), visibilities(audience)} do
      {[], _} ->
        false

      {_, []} ->
        false

      {sources, destinations} ->
        Enum.all?(sources, fn s -> Enum.all?(destinations, &share?(s, &1)) end)
    end
  end

  defp visibilities({:org, org_id}), do: [{:orgs, [org_id]}]
  defp visibilities({:humans, visibilities}), do: visibilities

  # A source's visibilities: as `audience/1` resolves them, except that a
  # root member (`:root_all`, a READER's widening) is narrowed back to the
  # orgs they are a member of, so it never broadcasts their DM.
  defp source_visibilities(%{org_id: org_id}) when is_binary(org_id), do: [{:orgs, [org_id]}]

  defp source_visibilities(%{id: space_id}) when is_binary(space_id) do
    space_id
    |> human_ids()
    |> Enum.map(&source_visibility/1)
  end

  defp source_visibility(user_id) do
    case Tenancy.visibility(%{id: user_id}) do
      :root_all -> {:orgs, Repo.all(Tenancy.viewer_org_ids_query(user_id))}
      visibility -> visibility
    end
  end

  # Only a destination reader may be `:root_all`; a source never is.
  defp share?(_, :root_all), do: true
  defp share?({:orgs, a}, {:orgs, b}), do: Enum.any?(a, &(&1 in b))
  defp share?(_, _), do: false
end
