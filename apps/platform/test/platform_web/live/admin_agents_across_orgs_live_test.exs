defmodule PlatformWeb.AdminAgentsAcrossOrgsLiveTest do
  @moduledoc """
  `/admin/agents-across-orgs` (task 01a23366 stage 4): root admin only,
  read-only, both report sections rendered from the dev seed.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureIO
  import Phoenix.LiveViewTest

  alias Platform.TenancyFixtures

  @seed Path.expand("../../../dev/cross_org_report_seed.exs", __DIR__)
  @path "/admin/agents-across-orgs"

  setup do
    _root = TenancyFixtures.acme_org_id()
    {ids, _output} = with_io(fn -> @seed |> Code.eval_file() |> elem(0) end)
    %{ids: ids}
  end

  defp authed(user_id), do: build_conn() |> init_test_session(current_user_id: user_id)

  test "a root admin sees both sections and nothing that removes", %{ids: ids} do
    admin = TenancyFixtures.root_admin!()
    {:ok, view, html} = live(authed(admin.id), @path)

    assert html =~ "Agents in another organisation&#39;s channels"
    assert html =~ "Read-only. Nothing here is removed automatically."
    assert html =~ "To remove an agent from a channel, use the channel&#39;s members list."
    assert has_element?(view, "[data-role=report-totals]", "2 agents in 1 channel")

    assert has_element?(
             view,
             ~s([data-role=section-outside-org] [data-agent-id="#{ids.outside}"]),
             "belongs to Report Org A"
           )

    assert has_element?(
             view,
             ~s([data-role=section-outside-org] [data-agent-id="#{ids.outside}"] [data-space-id="#{ids.b_channel}"]),
             "#report-b-general"
           )

    assert has_element?(
             view,
             ~s([data-role=section-unrecorded] [data-agent-id="#{ids.legacy}"]),
             "owner's organisation Report Org A (derived)"
           )

    # Positive controls for exclusion: the same-org agent appears nowhere,
    # and the legacy agent's own-org channel is not listed.
    refute has_element?(view, ~s([data-agent-id="#{ids.same_org}"]))

    refute has_element?(
             view,
             ~s([data-role=section-unrecorded] [data-space-id="#{ids.a_channel}"])
           )

    # Read-only: no handler, no checkbox, no button inside the report.
    doc = LazyHTML.from_document(html)
    assert doc |> LazyHTML.query("[data-role=agents-across-orgs]") |> Enum.count() == 1

    for selector <- ["[phx-click]", "button", "input", "form"] do
      assert doc
             |> LazyHTML.query("[data-role=agents-across-orgs] #{selector}")
             |> Enum.count() == 0,
             selector
    end
  end

  test "the owner label names the owner's organisation, or says there is none" do
    names = %{"org-1" => "Org One"}

    assert PlatformWeb.AdminAgentsAcrossOrgsLive.owner_label(names, "org-1") ==
             "owner's organisation Org One (derived)"

    assert PlatformWeb.AdminAgentsAcrossOrgsLive.owner_label(names, nil) ==
             "owner has no organisation (derived)"
  end

  test "an org admin is redirected", %{ids: ids} do
    assert {:error, {kind, %{to: to}}} = live(authed(ids.b_admin), @path)
    assert kind in [:redirect, :live_redirect]
    refute to == @path
  end
end
