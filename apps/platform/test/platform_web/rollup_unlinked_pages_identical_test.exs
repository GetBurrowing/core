Code.require_file("../support/rollup_goldens/capture.exs", __DIR__)

defmodule PlatformWeb.RollupUnlinkedPagesIdenticalTest do
  @moduledoc """
  The franchise rollup's never-linked guarantee (task 01a23287 stage 3,
  ADR 0062, Done-when 4): an install that was never rollup-linked renders
  byte-for-byte what it rendered before any rollup code existed.

  The goldens under `test/support/rollup_goldens/<config>/` were captured
  at the BASE sha (the merge-base with main before stage 1) by the
  committed `test/support/rollup_goldens/capture.exs`, on the moon test rig.
  This test requires the same file, so seeding, rendering and masking are
  the same code on both sides. Routes: the dead and connected renders of
  `/admin`, `/org_memory`, `/org_memory/<a seeded page>`, `/chat` and
  `/tasks`, and the 404 bodies of `GET /rollup`, `GET /admin/headquarters`
  and `POST /api/rollup/v1/feed`, for a deterministic seeded admin.

  Two configurations must each equal their golden: (i) no Burrow Cloud link
  at all, and (ii) a link whose cloud answer carries `"rollup": null`. In
  both, no Rollup process runs, no `hosting.rollup_link` vault row exists
  and no rollup request leaves the install.

  The mask is the CLOSED list in `capture.exs` (the csrf meta token,
  `data-phx-session`, `data-phx-static` and phx ids) and nothing else.

  POSITIVE CONTROL: an "Enterprise" teaser planted into the same render
  through a test-only session input (the flash the layout renders) makes
  the comparison FAIL, so a page that grew a rollup teaser could not pass.

  The goldens are UI-wide: a later change to any of these pages on main
  changes them. Refresh them by re-running `capture.exs` at the new base
  and say so in that change.

  `async: false`: the link config, the link state cache and the `Req.Test`
  stubs are node-wide.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query

  alias Platform.RollupGoldens

  setup context do
    Req.Test.set_req_test_to_shared(context)
    Platform.Rollup.Link.reset_cache()
    Platform.Hosting.GatewayRoute.reset_cache()

    on_exit(fn ->
      Platform.Rollup.Link.reset_cache()
      Platform.Hosting.GatewayRoute.reset_cache()
    end)

    # Every request a rollup push would make, counted.
    test = self()

    Req.Test.stub(Platform.Rollup.Pusher, fn conn ->
      send(test, {:rollup_request, conn.request_path})
      Plug.Conn.send_resp(conn, 500, "")
    end)

    :ok = RollupGoldens.seed!()
    :ok
  end

  defp compare(captures, goldens) do
    for {name, text} <- captures, Map.get(goldens, name) != text, do: name
  end

  defp assert_no_rollup_footprint do
    refute_received {:rollup_request, _}
    assert Process.whereis(Platform.Rollup.Pusher) == nil
    assert Process.whereis(Platform.Rollup.Sweeper) == nil
    assert Platform.Rollup.Link.state() == :none

    rows =
      Platform.Repo.aggregate(
        from(c in Platform.Vault.Credential, where: c.slug == ^Platform.Rollup.Link.vault_key()),
        :count
      )

    assert rows == 0
  end

  test "the goldens cover every route in both configurations" do
    names = RollupGoldens.capture() |> Enum.map(&elem(&1, 0)) |> Enum.sort()

    for config <- RollupGoldens.configs() do
      assert config |> RollupGoldens.read!() |> Map.keys() |> Enum.sort() == names
    end

    assert length(names) == 13
  end

  test "(i) no Burrow Cloud link: every route equals its golden" do
    goldens = RollupGoldens.read!(:none)
    captures = RollupGoldens.with_config(:none, &RollupGoldens.capture/0)

    assert compare(captures, goldens) == []
    assert_no_rollup_footprint()
  end

  test "(ii) a cloud answer with rollup: null: every route equals its golden" do
    goldens = RollupGoldens.read!(:null_link)
    captures = RollupGoldens.with_config(:null_link, &RollupGoldens.capture/0)

    # The link really polled (positive control for this configuration) and
    # acked nothing for the rollup.
    assert_received {:cloud, "/api/installs/v1/link", _}
    refute_received {:cloud, "/api/installs/v1/link/ack", _}

    assert compare(captures, goldens) == []
    assert_no_rollup_footprint()
  end

  test "positive control: a planted Enterprise teaser fails the comparison" do
    goldens = RollupGoldens.read!(:none)
    teaser = %{"phoenix_flash" => %{"info" => "Enterprise: roll up every location"}}

    captures = RollupGoldens.with_config(:none, fn -> RollupGoldens.capture(teaser) end)
    differing = compare(captures, goldens)

    assert "dead_admin" in differing
    {_, planted} = List.keyfind(captures, "dead_admin", 0)
    assert planted =~ "Enterprise: roll up every location"
    refute goldens["dead_admin"] =~ "Enterprise: roll up every location"
  end
end
