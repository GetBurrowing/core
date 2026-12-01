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
  """

  @doc """
  True unless `source` and `destination` both belong to an org and the orgs
  differ.

  A space with no org (DMs and groups are minted with `org_id = NULL`, see
  `Platform.Chat.create_space/1` callers) belongs to no tenant, so it is
  never "another tenant's" content and never another tenant's room:
  treating nil as a tenant of its own would keep every channel excerpt out
  of every DM, which is the block's main use.
  """
  @spec same_tenant?(%{org_id: term()}, %{org_id: term()}) :: boolean()
  def same_tenant?(%{org_id: source_org}, %{org_id: destination_org}) do
    is_nil(source_org) or is_nil(destination_org) or source_org == destination_org
  end
end
