Code.require_file("../support/rollup_goldens/capture.exs", __DIR__)

defmodule PlatformWeb.RollupUnlinkedPagesIdenticalTest do
  @moduledoc """
  The franchise rollup's never-linked guarantee (task 01a23287 stage 3,
  ADR 0062, Done-when 4): an install that was never rollup-linked renders
  what it rendered before any rollup code existed: the same tags, the same
  attributes with the same values, the same text.

  The goldens under `test/support/rollup_goldens/<config>/` were captured
  at the BASE sha (the merge-base with main before stage 1) by the
  committed `test/support/rollup_goldens/capture.exs`, on the core test rig.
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

  The ORDER of the attributes inside a start tag is not compared: both sides
  go through `RollupGoldens.sort_attributes/1`. That order is not a property
  of the page. A component's extra attributes reach the renderer as a map
  with atom keys, and such a map iterates in the order its key atoms were
  first created in the running VM, which follows module load order. Run
  alone, this file used to fail on untouched code with every name and value
  equal and two attributes swapped. The "attribute order" cases below pin
  both halves: a swap alone is equal, and a changed value, an added
  attribute or a removed one is not.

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
    # Node-wide caches /admin reads, emptied so every render computes from
    # this test's own state as the base capture (an isolated run) did. The
    # meetings readiness summary is cached for 60 s, so a test that ran just
    # before could otherwise put its own meetings line on /admin.
    Platform.Rollup.Link.reset_cache()
    Platform.Hosting.GatewayRoute.reset_cache()
    Platform.Meetings.Readiness.Cache.clear()

    on_exit(fn ->
      Platform.Rollup.Link.reset_cache()
      Platform.Hosting.GatewayRoute.reset_cache()
      Platform.Meetings.Readiness.Cache.clear()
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

  # On a mismatch, name each differing route with its first changed lines
  # (the texts are masked renders of a seeded test install).
  defp assert_equal(captures, goldens) do
    case compare(captures, goldens) do
      [] ->
        :ok

      differing ->
        detail =
          Enum.map_join(differing, "\n", fn name ->
            {_, got} = List.keyfind(captures, name, 0)
            "#{name}:\n" <> first_changes(Map.get(goldens, name, ""), got)
          end)

        flunk("renders differ from the base goldens:\n" <> detail)
    end
  end

  defp first_changes(want, got) do
    String.split(want, "\n")
    |> List.myers_difference(String.split(got, "\n"))
    |> Enum.reject(fn {op, _} -> op == :eq end)
    |> Enum.take(6)
    |> Enum.map_join("\n", fn {op, lines} ->
      "  #{op}: " <> (lines |> Enum.take(4) |> Enum.map_join(" | ", &String.slice(&1, 0, 240)))
    end)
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

  describe "attribute order" do
    @row ~s(<a href="/tasks" class="sidebar-row" data-destination="tasks" data-nav-label="Tasks">)

    test "the same attributes in another order compare equal" do
      swapped =
        ~s(<a href="/tasks" data-nav-label="Tasks" data-destination="tasks" class="sidebar-row">)

      refute swapped == @row
      assert RollupGoldens.sort_attributes(swapped) == RollupGoldens.sort_attributes(@row)
    end

    test "a changed value, an added attribute and a removed one all differ" do
      sorted = RollupGoldens.sort_attributes(@row)

      for other <- [
            String.replace(@row, ~s(data-nav-label="Tasks"), ~s(data-nav-label="Task")),
            String.replace(@row, ~s( class="sidebar-row"), ~s( class="sidebar-row" hidden)),
            String.replace(@row, ~s( data-destination="tasks"), "")
          ] do
        refute other == @row
        refute RollupGoldens.sort_attributes(other) == sorted
      end
    end

    test "only the order inside a start tag changes" do
      page =
        ~s(<div id="b" class="a">b a <!-- z y --> <b z="1" y>text z y</b></div>) <>
          ~s|<script type="x" defer>if (a<b z y && c>d) {}</script>| <>
          ~s(<p title='single "quoted"' class="k">kept</p>)

      assert RollupGoldens.sort_attributes(page) ==
               ~s(<div class="a" id="b">b a <!-- z y --> <b y z="1">text z y</b></div>) <>
                 ~s|<script type="x" defer>if (a<b z y && c>d) {}</script>| <>
                 ~s(<p title='single "quoted"' class="k">kept</p>)
    end

    test "a value holding > or a line break stays whole" do
      tag = ~s(<div data-b="x > y\nz" class="[&>li]:p-1" aria-hidden>)

      assert RollupGoldens.sort_attributes(tag) ==
               ~s(<div aria-hidden class="[&>li]:p-1" data-b="x > y\nz">)
    end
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

    assert_equal(captures, goldens)
    assert_no_rollup_footprint()
  end

  test "(ii) a cloud answer with rollup: null: every route equals its golden" do
    goldens = RollupGoldens.read!(:null_link)
    captures = RollupGoldens.with_config(:null_link, &RollupGoldens.capture/0)

    # The link really polled (positive control for this configuration) and
    # acked nothing for the rollup.
    assert_received {:cloud, "/api/installs/v1/link", _}
    refute_received {:cloud, "/api/installs/v1/link/ack", _}

    assert_equal(captures, goldens)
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
