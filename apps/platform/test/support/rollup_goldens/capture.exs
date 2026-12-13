# Rollup goldens (task 01a23287 stage 3, ADR 0062, Done-when 4).
#
# ONE file, used two ways, so the pages are seeded, rendered and masked by the
# same code on both sides of the comparison:
#
#   * CAPTURE, at the BASE sha (the merge-base with main before stage 1, where
#     no rollup code exists). Copy this file into that checkout as
#     `apps/platform/test/rollup_goldens_capture_test.exs` and run, on the core
#     test rig, with an output directory:
#
#         ROLLUP_GOLDENS_OUT=/app/goldens_out \
#           mix test test/rollup_goldens_capture_test.exs
#
#     The goldens it writes are committed under
#     `apps/platform/test/support/rollup_goldens/<config>/`.
#
#   * COMPARE, on the branch: `rollup_unlinked_pages_identical_test.exs`
#     requires this file (no ROLLUP_GOLDENS_OUT, so no capture test is defined)
#     and compares the branch's renders against the committed goldens.
#
# Everything here must keep working at the BASE sha: it uses only APIs that
# existed before the rollup (users, org memberships, wiki pages, ConnTest,
# LiveViewTest and `Platform.Hosting.CloudLink`).

defmodule Platform.RollupGoldens do
  @moduledoc false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn

  alias Platform.Accounts.User
  alias Platform.Org.WikiPage
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @endpoint PlatformWeb.Endpoint

  # Fixed identities and times: nothing a page renders may come from a
  # generator or the clock.
  @admin_id "01a23287-0000-7000-8000-00000000ad01"
  @membership_id "01a23287-0000-7000-8000-00000000ad02"
  @page_id "01a23287-0000-7000-8000-00000000ad03"
  @stamp ~U[2026-01-05 12:00:00.000000Z]
  @page_key "org/page/goldens/opening-checklist.md"

  @configs [:none, :null_link]

  # The CLOSED mask list (stage 3 spec): the csrf meta token,
  # `data-phx-session`, `data-phx-static` and phx ids. Nothing else.
  @masks [
    {~r/(<meta name="csrf-token" content=")[^"]*(")/, "\\1MASKED\\2"},
    {~r/(data-phx-session=")[^"]*(")/, "\\1MASKED\\2"},
    {~r/(data-phx-static=")[^"]*(")/, "\\1MASKED\\2"},
    {~r/(\sid="phx-)[^"]*(")/, "\\1MASKED\\2"},
    {~r/(data-phx-id=")[^"]*(")/, "\\1MASKED\\2"},
    {~r/(data-phx-parent-id=")[^"]*(")/, "\\1MASKED\\2"}
  ]

  def configs, do: @configs
  def admin_id, do: @admin_id

  @doc "Where the committed goldens live."
  def golden_dir, do: __DIR__

  @doc "Seed the deterministic admin and the one org page every config renders."
  def seed! do
    org_id = Platform.Tenancy.get_org_by_slug!("acme").id

    stamped(%User{id: @admin_id})
    |> User.changeset(%{
      email: "goldens-admin@example.com",
      name: "Goldens Admin",
      oidc_sub: "oidc-goldens-admin"
    })
    |> Repo.insert!()

    stamped(%OrgMembership{id: @membership_id})
    |> OrgMembership.changeset(%{user_id: @admin_id, org_id: org_id, role: "admin"})
    |> Repo.insert!()

    stamped(%WikiPage{id: @page_id})
    |> WikiPage.changeset(%{
      file_key: @page_key,
      content: "# Opening checklist\n\nUnlock, lights, till float.\n"
    })
    |> Repo.insert!()

    :ok
  end

  # The fixed stamp in whatever type each schema's timestamps use.
  defp stamped(%schema{} = struct) do
    Enum.reduce([:inserted_at, :updated_at], struct, fn field, acc ->
      case schema.__schema__(:type, field) do
        nil -> acc
        type -> Map.put(acc, field, stamp_as(type))
      end
    end)
  end

  defp stamp_as(:utc_datetime_usec), do: @stamp
  defp stamp_as(:utc_datetime), do: DateTime.truncate(@stamp, :second)
  defp stamp_as(:naive_datetime_usec), do: DateTime.to_naive(@stamp)

  defp stamp_as(:naive_datetime),
    do: @stamp |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)

  @doc """
  Run `fun` with the given link configuration in place:

    * `:none` - no Burrow Cloud link configured at all;
    * `:null_link` - a configured link whose cloud answer carries
      `"rollup": null`, polled once before `fun` runs.

  `stub_name` is the `Req.Test` stub the link polls (CloudLink's module);
  every request it receives is sent to the caller as `{:cloud, path, body}`.
  """
  def with_config(:none, fun) do
    saved = Application.fetch_env(:platform, :burrow_cloud_link)
    Application.delete_env(:platform, :burrow_cloud_link)

    try do
      fun.()
    after
      restore(saved)
    end
  end

  def with_config(:null_link, fun) do
    saved = Application.fetch_env(:platform, :burrow_cloud_link)
    url = "http://cloud.test"
    token = "bcl_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    Application.put_env(:platform, :burrow_cloud_link, url: url, token: token)
    test = self()

    Req.Test.stub(Platform.Hosting.CloudLink, fn conn ->
      {:ok, body, conn} = read_body(conn)
      send(test, {:cloud, conn.request_path, body})

      case conn.request_path do
        "/api/installs/v1/link" ->
          Req.Test.json(conn, %{
            "agent_credits" => false,
            "support_credits" => false,
            "ai_usage_suspended" => false,
            "billing_mode" => "prepaid",
            "gateway" => nil,
            "rollup" => nil
          })

        _ ->
          send_resp(conn, 204, "")
      end
    end)

    pid =
      ExUnit.Callbacks.start_supervised!(
        {Platform.Hosting.CloudLink,
         config: [url: url, token: token], poll_ms: 3_600_000, name: nil}
      )

    {:ok, _} = Platform.Hosting.CloudLink.refresh(pid)

    try do
      fun.()
    after
      ExUnit.Callbacks.stop_supervised!(Platform.Hosting.CloudLink)
      restore(saved)
    end
  end

  defp restore({:ok, value}), do: Application.put_env(:platform, :burrow_cloud_link, value)
  defp restore(:error), do: Application.delete_env(:platform, :burrow_cloud_link)

  @doc "A conn signed in as the seeded admin, with optional extra session keys."
  def admin_conn(session \\ %{}) do
    build_conn() |> init_test_session(Map.merge(%{"current_user_id" => @admin_id}, session))
  end

  @doc """
  Render every route for the seeded admin. Returns `[{name, text}]` where
  `text` is `"status: <n>\\n"` followed by the MASKED body.
  """
  def capture(session \\ %{}) do
    pages = ["/admin", "/org_memory", "/org_memory/" <> @page_key, "/chat", "/tasks"]

    dead =
      for path <- pages do
        conn = get(admin_conn(session), path)
        {"dead" <> slug(path), record(conn.status, conn.resp_body)}
      end

    connected =
      for path <- pages do
        text =
          case live(admin_conn(session), path) do
            {:ok, _view, html} -> record(200, html)
            {:error, {kind, %{to: to}}} -> "#{kind}: #{to}\n"
          end

        {"connected" <> slug(path), text}
      end

    not_found =
      [
        {"get_rollup", fn -> get(admin_conn(session), "/rollup") end},
        {"get_admin_headquarters", fn -> get(admin_conn(session), "/admin/headquarters") end},
        {"post_api_rollup_v1_feed",
         fn ->
           build_conn()
           |> put_req_header("content-type", "application/x-ndjson")
           |> post("/api/rollup/v1/feed", "{}\n")
         end}
      ]
      |> Enum.map(fn {name, request} ->
        conn = request.()
        {"404_" <> name, record(conn.status, conn.resp_body)}
      end)

    dead ++ connected ++ not_found
  end

  defp record(status, body), do: "status: #{status}\n" <> mask(body)

  @doc "Apply the closed mask list."
  def mask(body) when is_binary(body) do
    Enum.reduce(@masks, body, fn {re, replacement}, acc ->
      Regex.replace(re, acc, replacement)
    end)
  end

  defp slug(path) do
    path
    |> String.replace(~r/[^A-Za-z0-9]+/, "_")
    |> String.trim_trailing("_")
  end

  @doc "Write captures to `dir/<config>/<name>.txt`."
  def write!(dir, config, captures) do
    config_dir = Path.join(dir, Atom.to_string(config))
    File.mkdir_p!(config_dir)

    for {name, text} <- captures do
      File.write!(Path.join(config_dir, name <> ".txt"), text)
    end

    :ok
  end

  @doc "Read the committed goldens for `config` as `%{name => text}`."
  def read!(config) do
    config_dir = Path.join(golden_dir(), Atom.to_string(config))

    config_dir
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".txt"))
    |> Map.new(fn file ->
      {Path.rootname(file), File.read!(Path.join(config_dir, file))}
    end)
  end
end

if out = System.get_env("ROLLUP_GOLDENS_OUT") do
  defmodule Platform.RollupGoldensCaptureTest do
    use PlatformWeb.ConnCase, async: false

    @out out

    setup context do
      Req.Test.set_req_test_to_shared(context)
      :ok
    end

    test "capture the goldens for every config" do
      :ok = Platform.RollupGoldens.seed!()

      for config <- Platform.RollupGoldens.configs() do
        captures = Platform.RollupGoldens.with_config(config, &Platform.RollupGoldens.capture/0)
        :ok = Platform.RollupGoldens.write!(@out, config, captures)
      end
    end
  end
end
