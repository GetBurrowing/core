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
    user_ids =
      Repo.all(
        from(p in Participant,
          where: p.space_id == ^space_id and p.participant_type == "user",
          distinct: true,
          select: p.participant_id
        )
      )

    {:humans, Enum.map(user_ids, &Tenancy.visibility(%{id: &1}))}
  end

  @doc """
  May `source` content appear in a destination with this `audience`?

    * A source with no org belongs to no tenant: always admitted.
    * A destination with an org admits a source of the same org only.
    * A destination with no org admits an org source only when EVERY human
      in it may see that org (a root-org member sees every org). A
      destination with no humans admits no org source.
  """
  @spec same_tenant?(%{org_id: term()}, audience()) :: boolean()
  def same_tenant?(%{org_id: nil}, _audience), do: true

  def same_tenant?(%{org_id: source_org}, {:org, destination_org}),
    do: source_org == destination_org

  def same_tenant?(_source, {:humans, []}), do: false

  def same_tenant?(%{org_id: source_org}, {:humans, visibilities}) do
    Enum.all?(visibilities, fn
      :root_all -> true
      {:orgs, org_ids} -> source_org in org_ids
      :none -> false
    end)
  end
end
