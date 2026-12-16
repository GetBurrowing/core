defmodule PlatformWeb.AdminPluginsLiveTest do
  @moduledoc """
  `/admin/plugins` (ADR 0065, task 01a241aa stage 3): runtime plugin
  status, read-only, design canvas states A1 to A6, plus the one notice on
  the `/admin` index when a plugin is off.

  Every state but A5 is produced by the real loader over real plugin
  folders. A5 needs a last good load on a different core build, which one
  test boot cannot produce, so its status is written through
  `Registry.put_status/2` as the loader would have stored it.

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Config, Jobs, Loader, Registry, Store}
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.AdminLive
  alias PlatformWeb.AdminPluginsLive

  defp acme_user!(role) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "admin-plugins-#{n}@example.com",
        name: "Admin plugins #{n}",
        oidc_sub: "admin-plugins-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Tenancy.get_org_by_slug!("acme").id,
      role: role
    })
    |> Repo.insert!()

    user
  end

  defp admin_conn(conn),
    do: init_test_session(conn, %{"current_user_id" => acme_user!("admin").id})

  defp row(view, name), do: element(view, "#plugin-#{name}")

  # A plugin with one collection, `items`, at `version`; `step` is the body
  # of the version 1 -> 2 upgrade.
  defp write_upgrader(root, version, step \\ nil) do
    upgrades = if step, do: "%{1 => &__MODULE__.step1/1}", else: "%{}"
    step_fun = if step, do: "def step1(body), do: #{step}", else: ""

    PluginFixtures.write_plugin!(root, "upgrader", [
      {"lib/extension.ex",
       """
       defmodule Plugins.Upgrader.Extension do
         @moduledoc false
         @behaviour Platform.Extension
         @impl true
         def collections, do: [%{name: "items", version: #{version}, upgrades: #{upgrades}}]
         #{step_fun}
         @impl true
         def canvas_kinds, do: []
         @impl true
         def mcp_tool_bundles, do: []
         @impl true
         def runtime_channel_events, do: []
         @impl true
         def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
         @impl true
         def runtime_disconnected(_runtime_id), do: :ok
         @impl true
         def live_hooks, do: []
         @impl true
         def experiment_surfaces, do: []
         @impl true
         def experiment_metrics, do: %{}
         @impl true
         def migrations_path, do: nil
       end
       """}
    ])
  end

  test "a member is refused by the admin live_session", %{conn: conn} do
    assert {:error, {_, %{to: "/access-denied?module=admin"}}} =
             conn
             |> init_test_session(%{"current_user_id" => acme_user!("member").id})
             |> live(~p"/admin/plugins")
  end

  @off_advice "To turn them on, remove the off value from PLATFORM_PLUGINS_DIR " <>
                "(or set it to a folder path) and recreate core."

  # The off block's visible text: tags stripped, whitespace collapsed.
  defp off_text(view) do
    view
    |> element("[data-state='plugins-off']")
    |> render()
    |> String.replace(~r/<[^>]*>/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  test "A1: plugins off names the env var, never a path", %{conn: conn} do
    previous = Application.get_env(:platform, :plugins_dir)
    Application.delete_env(:platform, :plugins_dir)
    on_exit(fn -> if previous, do: Application.put_env(:platform, :plugins_dir, previous) end)

    {:ok, view, html} = live(admin_conn(conn), ~p"/admin/plugins")

    assert html =~ "Runtime plugins are off on this install."
    assert html =~ Config.env_var()
    assert Config.env_var() == "PLATFORM_PLUGINS_DIR"
    assert off_text(view) =~ @off_advice
    refute html =~ "switches them on by setting"
    refute html =~ "/data/"
    refute has_element?(view, "[data-role='plugin-rows']")
  end

  describe "PLATFORM_PLUGINS_DIR=off and the default directory" do
    setup do
      previous = Application.fetch_env(:platform, :plugins_dir)
      previous_default = Application.fetch_env(:platform, :plugins_default_dir)

      on_exit(fn ->
        for {key, prev} <- [plugins_dir: previous, plugins_default_dir: previous_default] do
          case prev do
            {:ok, value} -> Application.put_env(:platform, key, value)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)

      root = Path.join(System.tmp_dir!(), "plugins-admin-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root}
    end

    test "A1: off names the setting, never a path, even with a default", %{
      conn: conn,
      root: root
    } do
      Application.put_env(:platform, :plugins_default_dir, root)
      Application.put_env(:platform, :plugins_dir, "off")

      {:ok, view, html} = live(admin_conn(conn), ~p"/admin/plugins")

      assert html =~ "Runtime plugins are off on this install."
      assert html =~ "PLATFORM_PLUGINS_DIR"
      assert off_text(view) =~ @off_advice
      refute html =~ "switches them on by setting"
      refute html =~ root
      refute html =~ "/data/"
      refute html =~ "No plugins in the plugins directory."
      refute has_element?(view, "[data-role='plugin-rows']")
    end

    test "A2: default-on with a missing folder that the loader creates", %{
      conn: conn,
      root: root
    } do
      dir = Path.join(root, "plugins")
      Application.put_env(:platform, :plugins_default_dir, dir)
      Application.delete_env(:platform, :plugins_dir)
      assert Loader.load_all(dir) == []

      {:ok, _view, html} = live(admin_conn(conn), ~p"/admin/plugins")
      assert html =~ "No plugins in the plugins directory."
      refute html =~ "Runtime plugins are off"
      refute html =~ dir
    end

    test "A2: default-on with a folder that cannot be created", %{conn: conn, root: root} do
      blocker = Path.join(root, "not-a-folder")
      File.write!(blocker, "")
      dir = Path.join(blocker, "plugins")
      Application.put_env(:platform, :plugins_default_dir, dir)
      Application.delete_env(:platform, :plugins_dir)

      ExUnit.CaptureLog.capture_log(fn -> assert Loader.load_all(dir) == [] end)

      {:ok, _view, html} = live(admin_conn(conn), ~p"/admin/plugins")
      assert html =~ "No plugins in the plugins directory."
      refute html =~ "Runtime plugins are off"
      refute html =~ root
    end
  end

  test "A2: the directory is set and empty", %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    assert Loader.load_all(root) == []

    {:ok, _view, html} = live(admin_conn(conn), ~p"/admin/plugins")
    assert html =~ "No plugins in the plugins directory."
    refute html =~ "Runtime plugins are off"
    refute html =~ root
  end

  test "A3: a plugin that is on", %{conn: conn} do
    PluginFixtures.load_counter!()
    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    html = view |> row("counter") |> render()
    assert html =~ ~s(data-state="on")
    assert html =~ "bg-success"
    assert view |> element("#plugin-counter [data-role='plugin-status']") |> render() =~ ">On<"
    assert html =~ "Loaded from the plugins directory"
    assert html =~ "Version 1.0.0"
    refute html =~ "Show full error"
    refute html =~ "Worked on the previous version"
  end

  test "A4: a plugin that is off shows its reason, three error lines in mono, a full-error expander, and relative paths",
       %{conn: conn} do
    root = PluginFixtures.plugins_dir!()

    # Four undefined variables: four diagnostics, so more than three lines.
    PluginFixtures.write_plugin!(root, "broken", [
      {"lib/broken.ex",
       """
       defmodule Plugins.Broken.Extension do
         def a, do: one
         def b, do: two
         def c, do: three
         def d, do: four
       end
       """}
    ])

    assert {:error, "Failed to compile", text} = Loader.load(root, "broken")
    assert length(String.split(String.trim(text), "\n")) > 3

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
    html = view |> row("broken") |> render()

    assert html =~ ~s(data-state="off")
    assert html =~ "bg-error"
    assert view |> element("#plugin-broken [data-role='plugin-status']") |> render() =~ ">Off<"

    assert view |> element("#plugin-broken [data-role='plugin-reason']") |> render() =~
             "Failed to compile"

    head = view |> element("#plugin-broken [data-role='plugin-error-head']") |> render()
    assert head =~ "font-mono"
    assert head =~ "lib/broken.ex"
    assert length(String.split(head, "\n")) <= 3
    assert view |> element("#plugin-broken details summary") |> render() =~ "Show full error"
    assert has_element?(view, "#plugin-broken [data-role='plugin-error-full']")

    # Paths are relative to the plugin folder, never the volume path.
    refute html =~ root
    # Read-only: nothing on the page writes.
    refute html =~ "phx-click"
    refute render(view) =~ ~r/<form|type="file"|phx-submit/
  end

  test "K1: a kit change shows the component in words, the compiler's text behind the expander",
       %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "kit_stale_attr")
    assert {:error, _, _} = Loader.load(root, "kit_stale_attr")

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    assert view |> element("#plugin-kit_stale_attr [data-role='plugin-status']") |> render() =~
             ">Off<"

    reason = view |> element("#plugin-kit_stale_attr [data-role='plugin-reason']") |> render()
    assert reason =~ "Uses the markdown block, which changed in this update."
    # Words, never a module path, in the reason line.
    refute reason =~ "Platform."
    refute reason =~ "Kit.markdown"
    refute reason =~ ~r/[A-Z]\w*\.[A-Z]/

    # The compiler's diagnostic, relative to the plugin folder, stays in the
    # error text.
    head = view |> element("#plugin-kit_stale_attr [data-role='plugin-error-head']") |> render()
    assert head =~ "lib/kit_stale_attr/page.ex"
    assert head =~ "tone"
    refute render(view) =~ root
  end

  test "a missing core call shows Off with the call named, the compiler's text behind the expander",
       %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "core_gone")
    assert {:error, _, _} = Loader.load(root, "core_gone")

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    assert view |> element("#plugin-core_gone [data-role='plugin-status']") |> render() =~
             ">Off<"

    reason = view |> element("#plugin-core_gone [data-role='plugin-reason']") |> render()
    assert reason =~ "Calls Platform.RetiredForTest.gone/1"
    assert reason =~ "this version of core does not have."
    # The call, never a file path, in the reason line.
    refute reason =~ "lib/"

    head = view |> element("#plugin-core_gone [data-role='plugin-error-head']") |> render()
    assert head =~ "lib/core_gone/page.ex"
    refute render(view) =~ root
  end

  test "A5: off after a core update says it worked on the previous version", %{conn: conn} do
    PluginFixtures.plugins_dir!()

    Registry.put_status("ledger", %{
      name: "ledger",
      status: :off,
      module: nil,
      reason: "Failed to compile",
      error: "lib/ledger.ex:14: syntax error before: ')'",
      last_error: nil,
      version: nil,
      loaded_at: ~U[2026-12-01 10:00:00Z],
      attempted_at: DateTime.utc_now(),
      core_commit: "0000000-an-older-core",
      last_changed_by: nil
    })

    on_exit(fn -> Registry.forget("ledger") end)

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
    html = view |> row("ledger") |> render()
    assert html =~ "Worked on the previous version"
    assert html =~ "lib/ledger.ex:14: syntax error before: &#39;)&#39;"
    assert html =~ "Show full error"
  end

  test "A4: a one-line error still offers the full-error expander", %{conn: conn} do
    PluginFixtures.plugins_dir!()

    Registry.put_status("oneliner", %{
      name: "oneliner",
      status: :off,
      module: nil,
      reason: "Failed to compile",
      error: "lib/oneliner.ex:3: boom",
      last_error: nil,
      version: nil,
      loaded_at: nil,
      attempted_at: DateTime.utc_now(),
      core_commit: nil,
      last_changed_by: nil
    })

    on_exit(fn -> Registry.forget("oneliner") end)

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    assert view |> element("#plugin-oneliner [data-role='plugin-error-more'] summary") |> render() =~
             "Show full error"

    assert view |> element("#plugin-oneliner [data-role='plugin-error-full']") |> render() =~
             "lib/oneliner.ex:3: boom"
  end

  test "A4: a syntax error shows the compiler's full diagnostic, relative to the plugin folder",
       %{conn: conn} do
    root = PluginFixtures.plugins_dir!()

    PluginFixtures.write_plugin!(root, "sheetish", [
      {"lib/sheetish/naming.ex",
       "defmodule Plugins.Sheetish.Naming do\n  def a(x) do\n    x + 1\n\n  def b, do: 2\n"}
    ])

    assert {:error, "Failed to compile", text} = Loader.load(root, "sheetish")
    # One summary line first, then the compiler's own diagnostic.
    assert text =~ ~r/\Alib\/sheetish\/naming\.ex:2: syntax error: missing terminator: end\n/

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    head = view |> element("#plugin-sheetish [data-role='plugin-error-head']") |> render()
    assert head =~ "lib/sheetish/naming.ex"
    assert head =~ "missing terminator: end"

    full = view |> element("#plugin-sheetish [data-role='plugin-error-full']") |> render()
    # The snippet with its markers, past the three-line head.
    assert full =~ "unclosed delimiter"
    assert full =~ "def b, do: 2"
    assert length(String.split(text, "\n")) > 3
    refute full =~ root
    refute text =~ root
    refute text =~ ~r{(^|[\s(])/}m
  end

  test "A6: a failed data upgrade, with the records unchanged", %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    write_upgrader(root, 1)
    assert {:ok, _} = Loader.load(root, "upgrader")
    assert {:ok, _} = Store.put("upgrader", "items", "r1", %{"n" => 1})
    :ok = Loader.unload("upgrader")

    write_upgrader(root, 2, ~s|raise "bad record"|)

    assert {:error, "Data upgrade failed: items version 1 -> 2", _} =
             Loader.load(root, "upgrader")

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
    html = view |> row("upgrader") |> render()

    assert html =~ ~s(data-state="off")
    assert html =~ "Data upgrade failed: items version 1 -&gt; 2"
    assert html =~ "Its records are unchanged at version 1."
    assert html =~ "bad record"
  end

  test "the quiet who-changed-it line, when the authoring path recorded it", %{conn: conn} do
    PluginFixtures.load_counter!()
    status = Registry.status("counter")

    Registry.put_status(
      "counter",
      Map.put(status, :last_changed_by, %{
        "agent" => "Builder",
        "for" => "Pat Admin",
        "at" => "2026-12-04T18:00:00Z"
      })
    )

    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

    assert view |> element("#plugin-counter [data-role='plugin-changed-by']") |> render() =~
             ~r/Last changed by Builder.*, for Pat Admin.*·\s+2026-12-04 18:00 UTC/s
  end

  test "a reload the page sees while open updates the row", %{conn: conn} do
    PluginFixtures.load_counter!()
    {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
    assert has_element?(view, "#plugin-counter[data-state='on']")

    :ok = Loader.unload("counter")
    assert has_element?(view, "#plugin-counter[data-state='off']")
  end

  test "row/1 shows the first three error lines and keeps the rest behind the expander" do
    row =
      AdminPluginsLive.row(%{
        name: "x",
        status: :off,
        reason: "Failed to compile",
        error: Enum.map_join(1..5, "\n", &"line #{&1}")
      })

    assert row.error_head == ["line 1", "line 2", "line 3"]
    assert row.error_full =~ "line 5"
  end

  describe "the /admin notice" do
    test "copy for one and for several" do
      assert AdminLive.plugins_off_line(0) == nil
      assert AdminLive.plugins_off_line(1) == "1 plugin is off. See Plugins."
      assert AdminLive.plugins_off_line(2) == "2 plugins are off. See Plugins."
    end

    test "shows when a plugin is off and links to Plugins; absent when every plugin is on",
         %{conn: conn} do
      root = PluginFixtures.load_counter!()
      conn = admin_conn(conn)

      {:ok, view, _html} = live(conn, ~p"/admin")
      refute has_element?(view, "[data-role='admin-plugins-off-notice']")
      assert has_element?(view, "[data-admin-card='plugins'][href='/admin/plugins']")

      PluginFixtures.copy_fixture!(root, "clash")
      assert {:error, _, _} = Loader.load(root, "clash")

      {:ok, view, _html} = live(conn, ~p"/admin")

      assert view |> element("[data-role='admin-plugins-off-notice']") |> render() =~
               "1 plugin is off. See Plugins."

      assert has_element?(view, "[data-role='admin-plugins-off-notice'][href='/admin/plugins']")
    end

    test "no notice and no Plugins card when runtime plugins are off", %{conn: conn} do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin")
      refute has_element?(view, "[data-role='admin-plugins-off-notice']")
      refute has_element?(view, "[data-admin-card='plugins']")
    end
  end

  # ── Jobs, API version, version warnings (task 01a25b38 stage 4) ───────

  describe "jobs on the plugin row (canvas J)" do
    setup do
      root = PluginFixtures.plugins_dir!()
      PluginFixtures.copy_fixture!(root, "digest")
      {:ok, _} = Loader.load(root, "digest")
      %{root: root, now: DateTime.utc_now()}
    end

    defp record(job, scheduled_for, status, error \\ nil, opts \\ []) do
      {:ok, id} =
        Jobs.claim("digest", job, scheduled_for, Keyword.merge([now: scheduled_for], opts))

      if status != "running", do: :ok = Jobs.finish(id, status, error)
      id
    end

    defp minute(at), do: %{at | second: 0, microsecond: {0, 6}}

    # The plugin was on when the run at `at` happened. Without this, its
    # `:on_since` is the moment setup loaded it (the wall clock), and when a
    # 02:00 slot falls between a run an hour ago and that moment (any time
    # between 02:00 and 03:00) the row rightly reads "Missed 1 run while
    # Digest was off" instead of the state under test.
    defp on_before!(at) do
      status = Map.put(Registry.status("digest"), :on_since, DateTime.add(at, -60, :second))
      :ok = Registry.put_status("digest", status)
    end

    defp jobs_text(view),
      do: view |> element("#plugin-digest [data-role='plugin-jobs']") |> render()

    test "the header names the plugin API version", %{conn: conn} do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
      assert view |> element("[data-role='plugin-api-version']") |> render() =~ "Plugin API 1"
    end

    test "J1: a job that never ran says when it first runs", %{conn: conn} do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

      assert has_element?(
               view,
               "#plugin-digest [data-role='plugin-job'][data-state='scheduled']",
               "Nightly digest · every day at 02:00 · first run "
             )
    end

    test "J2: a job that ran says when, and when it runs next", %{conn: conn, now: now} do
      at = minute(DateTime.add(now, -3600, :second))
      record("nightly_digest", at, "ok")
      on_before!(at)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

      assert has_element?(
               view,
               "#plugin-digest [data-role='plugin-job'][data-state='ok']",
               "Nightly digest · ran #{AdminPluginsLive.day_time(at, now)} · next "
             )
    end

    test "J4 + J5: a failing job says what failed, how often, and when it tries next",
         %{conn: conn, now: now} do
      first = minute(DateTime.add(now, -2 * 86_400, :second))
      last = minute(DateTime.add(now, -86_400, :second))
      record("fails", first, "failed", "the mail call timed out")

      record(
        "fails",
        last,
        "failed",
        "the mail call timed out\nlib/digest/mailer.ex:12: Plugins.Digest.Mailer.send/1"
      )

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

      failure =
        view
        |> element("#plugin-digest [data-role='plugin-job'][data-state='failed']")
        |> render()

      assert failure =~
               "Fails failed at #{AdminPluginsLive.at(last, now)}: the mail call timed out"

      assert failure =~ "Failed 2 runs in a row, since #{AdminPluginsLive.at(first, now)}"
      assert failure =~ "Next try "
      assert failure =~ "Show error"
      assert failure =~ "lib/digest/mailer.ex:12"
      assert has_element?(view, "#plugin-digest [data-role='plugin-job-error'] details summary")
    end

    test "J7: a run that caught up after a restart says so", %{conn: conn, now: now} do
      at = minute(DateTime.add(now, -3600, :second))
      record("nightly_digest", at, "ok", nil, late: true, now: DateTime.add(at, 420, :second))
      on_before!(at)

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

      assert view
             |> element("#plugin-digest [data-role='plugin-job'][data-state='late']")
             |> render() =~ ", late, after a restart"
    end

    test "J8: an Off plugin counts the jobs that won't run, with no next-run times",
         %{conn: conn, now: now} do
      at = minute(DateTime.add(now, -3600, :second))
      record("nightly_digest", at, "ok")
      record("fails", at, "ok")
      :ok = Loader.unload("digest")

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
      off = view |> element("#plugin-digest [data-role='plugin-jobs-off']") |> render()
      assert off =~ "2 jobs won&#39;t run while Digest is off"
      refute render(row(view, "digest")) =~ "next "
    end

    test "J11: back on, the row counts the runs missed while it was off", %{conn: conn, now: now} do
      today = DateTime.to_date(now)
      last = DateTime.new!(Date.add(today, -3), ~T[02:00:00.000000], "Etc/UTC")
      record("nightly_digest", last, "ok")
      on_since = DateTime.new!(today, ~T[01:00:00.000000], "Etc/UTC")
      Registry.put_status("digest", Map.put(Registry.status("digest"), :on_since, on_since))

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

      assert has_element?(
               view,
               "#plugin-digest [data-role='plugin-job'][data-state='missed']",
               "Nightly digest · Missed 2 runs while Digest was off"
             )
    end

    test "failed jobs come first; past three, the rest sit behind 'and N more'",
         %{conn: conn, root: root, now: now} do
      jobs =
        Enum.map_join(~w(alpha bravo charlie delta), ",\n", fn name ->
          ~s(%{name: "#{name}", schedule: "0 3 * * *", label: "every day at 03:00", run: fn _ -> :ok end})
        end)

      PluginFixtures.write_plugin!(root, "quad", [
        {"lib/quad/extension.ex",
         """
         defmodule Plugins.Quad.Extension do
           @moduledoc false
           @behaviour Platform.Extension
           @impl true
           def jobs, do: [#{jobs}]
           @impl true
           def canvas_kinds, do: []
           @impl true
           def mcp_tool_bundles, do: []
           @impl true
           def runtime_channel_events, do: []
           @impl true
           def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
           @impl true
           def runtime_disconnected(_runtime_id), do: :ok
           @impl true
           def live_hooks, do: []
           @impl true
           def experiment_surfaces, do: []
           @impl true
           def experiment_metrics, do: %{}
           @impl true
           def migrations_path, do: nil
         end
         """}
      ])

      {:ok, _} = Loader.load(root, "quad")
      at = minute(DateTime.add(now, -3600, :second))
      {:ok, id} = Jobs.claim("quad", "delta", at, now: at)
      :ok = Jobs.finish(id, "failed", "boom")

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
      html = view |> element("#plugin-quad [data-role='plugin-jobs']") |> render()

      [first | _] =
        html
        |> Floki.parse_fragment!()
        |> Floki.find("[data-role='plugin-job']")
        |> Enum.map(&Floki.attribute(&1, "data-state"))

      assert first == ["failed"]
      assert html =~ "Delta failed at"

      assert view |> element("#plugin-quad [data-role='plugin-job-more'] summary") |> render() =~
               "and 1 more"
    end

    test "V3: a deprecated use shows the warning with what to do", %{conn: conn} do
      status = Registry.status("digest")

      Registry.put_status(
        "digest",
        Map.put(status, :api_warnings, ["Uses children/0, which the next plugin API removes."])
      )

      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")

      assert view |> element("#plugin-digest [data-role='plugin-api-warning']") |> render() =~
               "Uses children/0, which the next plugin API removes. Ask its author to update it."
    end

    test "a job that newly fails while the page is open is announced once", %{
      conn: conn,
      now: now
    } do
      {:ok, view, _html} = live(admin_conn(conn), ~p"/admin/plugins")
      refute view |> element("#plugin-jobs-live") |> render() =~ "failed"

      record("fails", minute(DateTime.add(now, -60, :second)), "failed", "boom")
      send(view.pid, {:plugin_changed, "digest", :job_ran})

      assert view |> element("#plugin-jobs-live") |> render() =~ "Fails failed"
    end
  end
end
