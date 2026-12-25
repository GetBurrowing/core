defmodule PlatformWeb.HealthControllerTest do
  @moduledoc """
  `GET /health` reports the build commit (task 01a089d5). The response must
  be shown to TRACK the build input: two injected shas produce two different
  bodies, and with nothing injected the fallback file path is exercised (the
  test env ships no `priv/build_commit`, asserted rather than assumed).
  """

  # async: false — mutates Application env.
  use PlatformWeb.ConnCase, async: false

  import Platform.UpdaterFixtures

  @sha_a "0123456789abcdef0123456789abcdef01234567"
  @sha_b "fedcba9876543210fedcba9876543210fedcba98"

  setup do
    on_exit(fn -> Application.delete_env(:platform, :build_commit) end)
    :ok
  end

  # Every body carries the meetings readiness object (task 01a223a2 stage 1);
  # the tests below that pin the rest of the body exactly compare it without
  # that key, after checking its shape.
  defp health(conn) do
    conn = get(conn, "/health")
    assert conn.status == 200
    assert [content_type | _] = get_resp_header(conn, "content-type")
    assert content_type =~ "application/json"
    conn.resp_body |> Jason.decode!() |> without_workers() |> without_meetings()
  end

  # Every body carries the count of resting workers too (task 01a2aa81).
  defp without_workers(body) do
    assert is_integer(body["workers_resting"])
    Map.delete(body, "workers_resting")
  end

  defp without_meetings(body) do
    assert %{"status" => status, "pieces" => pieces} = body["meetings"]
    assert is_binary(status) and is_map(pieces)
    Map.delete(body, "meetings")
  end

  test "reports the injected commit and tracks it when it changes", %{conn: conn} do
    Application.put_env(:platform, :build_commit, @sha_a)
    body_a = health(conn)
    assert body_a == %{"status" => "ok", "commit" => @sha_a}

    Application.put_env(:platform, :build_commit, @sha_b)
    body_b = health(conn)
    assert body_b == %{"status" => "ok", "commit" => @sha_b}
    refute body_a == body_b
  end

  describe "workers_resting (task 01a2aa81)" do
    alias Platform.BackgroundWorkers

    setup do
      BackgroundWorkers.forget_rests()
      on_exit(&BackgroundWorkers.forget_rests/0)
    end

    # Mutants: names in the answer, only there when a worker rests -> red.
    test "is the number and nothing else, and the answer stays 200 and ok", %{conn: conn} do
      assert get(conn, "/health") |> json_response(200) |> Map.fetch!("workers_resting") == 0

      BackgroundWorkers.note_rest(Platform.Mail.Outbox)
      BackgroundWorkers.note_rest(:meetings_sender_seed)
      conn = get(conn, "/health")
      assert %{"status" => "ok", "workers_resting" => 2} = json_response(conn, 200)
      refute conn.resp_body =~ "Outbox"
      refute conn.resp_body =~ "seed"
    end

    # Mutant: a failed read ends the whole answer, or reads as 0 -> red.
    test "says unavailable when it can't be read, and the rest stays whole", %{conn: conn} do
      Application.put_env(:platform, :build_commit, @sha_a)

      Application.put_env(:platform, :health_workers_resting_reader, fn ->
        raise RuntimeError, "secret-detail-never-logged"
      end)

      on_exit(fn -> Application.delete_env(:platform, :health_workers_resting_reader) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          body = conn |> get("/health") |> json_response(200)
          assert %{"status" => "ok", "workers_resting" => "unavailable"} = body
          assert %{"commit" => @sha_a, "meetings" => %{"status" => _}} = body
        end)

      assert log =~ "resting workers read failed: RuntimeError"
      refute log =~ "secret-detail-never-logged"
    end
  end

  # Task 01a2aa81 stage 2. One word, for an operator who otherwise sees an install
  # that was given a token and uses no gateway.
  test "says that the stored gateway route can't be read, on a linked install", %{conn: conn} do
    alias Platform.Hosting.GatewayRoute
    GatewayRoute.reset_cache()

    on_exit(fn ->
      Application.delete_env(:platform, :burrow_cloud_link)
      GatewayRoute.reset_cache()
    end)

    link = %{agent_credits: true, gateway: %{base_url: "https://g.test", token: "bgw_health"}}
    {:ok, {:stored, _}} = GatewayRoute.apply_link(link)
    corrupt = "UPDATE vault_credentials SET encrypted_data = '\\x00ff' WHERE slug = $1"

    refute Map.has_key?(health(conn), "gateway_route")
    Platform.Repo.query!(corrupt, ["hosting.gateway_route"])
    GatewayRoute.reset_cache()
    refute Map.has_key?(health(conn), "gateway_route")

    Application.put_env(:platform, :burrow_cloud_link, url: "https://c.test", token: "t")
    body = health(conn)
    assert body["gateway_route"] == "unreadable"
    assert body["status"] == "ok"
    refute inspect(body) =~ "bgw_health"

    # A database that is away is something else, and so is no row.
    GatewayRoute.reset_cache()
    Platform.DatabaseFaults.with_fault!(:refused, fn -> refute GatewayRoute.unreadable?() end)

    Platform.Repo.query!("DELETE FROM vault_credentials WHERE slug = $1", [
      "hosting.gateway_route"
    ])

    GatewayRoute.reset_cache()
    refute Map.has_key?(health(conn), "gateway_route")
  end

  test "falls back to unknown when no commit is injected and no build file exists", %{conn: conn} do
    Application.delete_env(:platform, :build_commit)

    refute File.exists?(Application.app_dir(:platform, "priv/build_commit")),
           "test env unexpectedly ships priv/build_commit — the fallback path is not what this exercises"

    assert health(conn) == %{"status" => "ok", "commit" => "unknown"}
  end

  describe "?deep=memory (task 01a18f76)" do
    @key "test-static-api-key-0123456789"

    defmodule OkProvider do
      @behaviour Platform.Memory.Provider
      @impl true
      def ingest(_entries, _config), do: {:ok, 0}
      @impl true
      def search(query, _opts, config) do
        send(Keyword.fetch!(config, :test_pid), {:searched, query})
        {:ok, []}
      end

      @impl true
      def delete(_ids, _config), do: {:ok, 0}
      @impl true
      def health(_c), do: :ok
    end

    defmodule ErrorProvider do
      @behaviour Platform.Memory.Provider
      @impl true
      def ingest(_entries, _config), do: {:ok, 0}
      @impl true
      def search(_query, _opts, _config), do: {:error, {:http, 503}}
      @impl true
      def delete(_ids, _config), do: {:ok, 0}
      @impl true
      def health(_c), do: :ok
    end

    defmodule SlowProvider do
      @behaviour Platform.Memory.Provider
      @impl true
      def ingest(_entries, _config), do: {:ok, 0}
      @impl true
      def search(_query, _opts, _config) do
        Process.sleep(5_000)
        {:ok, []}
      end

      @impl true
      def delete(_ids, _config), do: {:ok, 0}
      @impl true
      def health(_c), do: :ok
    end

    setup do
      prev = Application.get_env(:platform, :memory_service, [])
      Application.put_env(:platform, :sign_in_admin_api_key, @key)
      Application.put_env(:platform, :build_commit, @sha_a)

      on_exit(fn ->
        Application.put_env(:platform, :memory_service, prev)
        Application.delete_env(:platform, :sign_in_admin_api_key)
        Application.delete_env(:platform, :health_deep_memory_timeout_ms)
      end)

      :ok
    end

    defp use_provider(mod),
      do: Application.put_env(:platform, :memory_service, provider: mod, test_pid: self())

    defp deep(conn, auth) do
      conn = if auth, do: put_req_header(conn, "authorization", auth), else: conn
      conn = get(conn, "/health?deep=memory")
      assert conn.status == 200
      conn.resp_body |> Jason.decode!() |> without_workers() |> without_meetings()
    end

    @plain %{"status" => "ok", "commit" => @sha_a}

    test "no auth or a wrong key gets exactly the old body and triggers no search", %{conn: conn} do
      use_provider(OkProvider)

      for auth <- [nil, "Bearer wrong-key", "Bearer ", @key, "Basic " <> @key] do
        assert deep(conn, auth) == @plain
      end

      refute_received {:searched, _}
      # And the plain /health never searches either.
      assert health(conn) == @plain
      refute_received {:searched, _}
    end

    test "the right key with deep=memory runs one search and says ok", %{conn: conn} do
      use_provider(OkProvider)
      assert deep(conn, "Bearer " <> @key) == Map.put(@plain, "memory", "ok")
      assert_received {:searched, "probe"}
      # Without deep=memory the right key changes nothing.
      assert health(put_req_header(conn, "authorization", "Bearer " <> @key)) == @plain
    end

    test "a provider error is unavailable", %{conn: conn} do
      use_provider(ErrorProvider)
      assert deep(conn, "Bearer " <> @key) == Map.put(@plain, "memory", "unavailable")
    end

    test "a provider slower than the bound is unavailable", %{conn: conn} do
      use_provider(SlowProvider)
      Application.put_env(:platform, :health_deep_memory_timeout_ms, 50)
      assert deep(conn, "Bearer " <> @key) == Map.put(@plain, "memory", "unavailable")
    end

    test "no memory provider configured is unavailable", %{conn: conn} do
      use_provider(Platform.Memory.Providers.Noop)
      assert deep(conn, "Bearer " <> @key) == Map.put(@plain, "memory", "unavailable")
    end

    test "with no key configured, no bearer value unlocks it", %{conn: conn} do
      use_provider(OkProvider)
      Application.put_env(:platform, :sign_in_admin_api_key, nil)
      assert deep(conn, "Bearer ") == @plain
      assert deep(conn, "Bearer " <> @key) == @plain
      refute_received {:searched, _}
    end
  end

  # Task 01a1b7b6 stage 3: the host updater's status, for a fleet dashboard.
  describe "update status" do
    setup :setup_updater_dirs

    setup do
      Application.put_env(:platform, :build_commit, @sha_a)
      :ok
    end

    test "absent when the updater is not installed; the body is unchanged", %{conn: conn} do
      assert health(conn) == %{"status" => "ok", "commit" => @sha_a}
    end

    test "absent (still 200, still ok) when status.json is unreadable", ctx do
      File.write!(ctx.status_path, "{not json")
      assert health(ctx.conn) == %{"status" => "ok", "commit" => @sha_a}
    end

    test "present with the six fields; commits only, never a digest", ctx do
      digest = "sha256:" <> String.duplicate("e", 64)

      write_status!(ctx.status_path, %{
        "channel" => "edge",
        "auto_update" => false,
        "last_result" => "rolled_back",
        "last_checked_at" => "2026-11-07T20:00:00Z",
        "current" => %{"digest" => "ghcr.io/example/core@" <> digest, "commit" => @sha_b},
        "available" => %{"digest" => "ghcr.io/example/core@" <> digest},
        "last_rollback" => %{"at" => "2026-11-07T03:10:00Z", "from" => @sha_b, "to" => @sha_a},
        "last_request" => %{"request_id" => "r-123", "result" => "accepted", "reason" => nil},
        "dump" => "/var/lib/burrow-updater/state/pre-update.dump"
      })

      body = health(ctx.conn)
      assert body["status"] == "ok"
      assert body["commit"] == @sha_a

      assert body["update"] == %{
               "channel" => "edge",
               "auto_update" => false,
               "last_result" => "rolled_back",
               "last_checked_at" => "2026-11-07T20:00:00Z",
               "last_rollback" => %{
                 "at" => "2026-11-07T03:10:00Z",
                 "from" => @sha_b,
                 "to" => @sha_a
               },
               "disk" => nil,
               "updater_version" => nil,
               "held" => nil,
               "agent_host" => nil
             }

      raw = ctx.conn |> get("/health") |> Map.fetch!(:resp_body)
      refute raw =~ "sha256:"
      refute raw =~ "r-123"
      refute raw =~ "/var/lib"
      refute raw =~ "/run/burrow"
    end

    # Task 01a25c59 stage 3: the updater's free-disk floor.
    test "/health update.disk carries free_bytes, floor_bytes, low and no paths", ctx do
      write_status!(ctx.status_path, %{
        "last_result" => "low_disk",
        "disk" => %{
          "free_bytes" => 1_073_741_824,
          "floor_bytes" => 4_294_967_296,
          "low" => true,
          "checked_at" => "2026-12-09T20:00:00Z",
          "path" => "/var/lib/docker"
        }
      })

      conn = get(ctx.conn, "/health")
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "ok"
      assert body["update"]["last_result"] == "low_disk"

      assert body["update"]["disk"] == %{
               "free_bytes" => 1_073_741_824,
               "floor_bytes" => 4_294_967_296,
               "low" => true
             }

      refute conn.resp_body =~ "/var/lib"
      refute conn.resp_body =~ "sha256:"
    end

    # Task 01a25c59 stage 4: the host updater's own version.
    test "/health update.updater_version", ctx do
      write_status!(ctx.status_path, %{
        "updater" => %{
          "version" => 2,
          "available_version" => 3,
          "replaced_at" => "2026-12-09T21:00:00Z",
          "error" => nil
        }
      })

      body = health(ctx.conn)
      assert body["update"]["updater_version"] == 2
      refute Map.has_key?(body["update"], "updater")
      refute Jason.encode!(body) =~ "replaced_at"

      write_status!(ctx.status_path)
      assert Map.has_key?(health(ctx.conn)["update"], "updater_version")
      assert health(ctx.conn)["update"]["updater_version"] == nil
    end

    test "a rollback end recorded as an image ref is reported as nil", ctx do
      ref = "ghcr.io/example/core@sha256:" <> String.duplicate("f", 64)

      write_status!(ctx.status_path, %{
        "last_rollback" => %{"at" => "2026-11-07T03:10:00Z", "from" => ref, "to" => @sha_a}
      })

      body = health(ctx.conn)

      assert body["update"]["last_rollback"] == %{
               "at" => "2026-11-07T03:10:00Z",
               "from" => nil,
               "to" => @sha_a
             }

      refute Jason.encode!(body) =~ "sha256:"
    end
  end

  # Task 01a27828 stage 4: agent-host drift, and the updater's refresh block.
  describe "agent-host drift" do
    @tree_t1 "1111111111111111111111111111111111111111"
    @tree_t2 "2222222222222222222222222222222222222222"
    @host_token "agent-host-token-01a27828-health"

    setup do
      previous_token = Application.get_env(:platform, :agent_host_token)
      Application.put_env(:platform, :agent_host_token, @host_token)
      Application.put_env(:platform, :agent_host_tree, @tree_t2)
      Application.put_env(:platform, :build_commit, @sha_a)

      on_exit(fn ->
        if previous_token,
          do: Application.put_env(:platform, :agent_host_token, previous_token),
          else: Application.delete_env(:platform, :agent_host_token)

        Application.delete_env(:platform, :agent_host_tree)
      end)

      :ok
    end

    # A process standing in for the host's channel process, joined with `hello`.
    defp join_host!(hello) do
      test = self()

      pid =
        spawn(fn ->
          send(test, {:joined, Platform.AgentHost.Reconciler.host_joined(self(), hello)})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:joined, :ok}

      on_exit(fn ->
        ref = Process.monitor(pid)
        send(pid, :stop)

        receive do
          {:DOWN, ^ref, :process, _, _} -> :ok
        end
      end)

      pid
    end

    # Every drift body is a 200 with status "ok" and the build commit.
    defp drift(conn) do
      conn = get(conn, "/health")
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["status"] == "ok"
      assert body["commit"] == @sha_a
      refute conn.resp_body =~ @host_token
      refute conn.resp_body =~ "/opt/"
      body
    end

    test "configured, no host connected: running and in_sync are null", %{conn: conn} do
      body = drift(conn)
      assert Map.has_key?(body, "agent_host")

      assert body["agent_host"] == %{
               "expected" => @tree_t2,
               "running" => nil,
               "in_sync" => nil
             }
    end

    test "a host whose hello build is the expected tree is in sync", %{conn: conn} do
      join_host!(%{"profile" => "full_machine", "build" => @tree_t2})

      assert drift(conn)["agent_host"] == %{
               "expected" => @tree_t2,
               "running" => @tree_t2,
               "in_sync" => true
             }
    end

    test "a host on another tree is out of sync, both trees shown, still 200 and ok",
         %{conn: conn} do
      join_host!(%{"profile" => "full_machine", "build" => @tree_t1})

      assert drift(conn)["agent_host"] == %{
               "expected" => @tree_t2,
               "running" => @tree_t1,
               "in_sync" => false
             }
    end

    test "a host built before the hello carried build reads unknown and out of sync",
         %{conn: conn} do
      join_host!(%{"profile" => "full_machine"})

      assert drift(conn)["agent_host"] == %{
               "expected" => @tree_t2,
               "running" => "unknown",
               "in_sync" => false
             }
    end

    test "a malformed hello build reads unknown", %{conn: conn} do
      join_host!(%{"profile" => "full_machine", "build" => "../../etc/passwd"})
      assert drift(conn)["agent_host"]["running"] == "unknown"
      assert drift(conn)["agent_host"]["in_sync"] == false
    end

    test "an unknown expected tree gives in_sync null, whatever the host runs", %{conn: conn} do
      Application.put_env(:platform, :agent_host_tree, "unknown")
      join_host!(%{"profile" => "full_machine", "build" => @tree_t1})

      assert drift(conn)["agent_host"] == %{
               "expected" => "unknown",
               "running" => @tree_t1,
               "in_sync" => nil
             }
    end

    test "not configured: no agent_host key, the body is unchanged", %{conn: conn} do
      Application.delete_env(:platform, :agent_host_token)
      join_host!(%{"profile" => "full_machine", "build" => @tree_t1})
      assert health(conn) == %{"status" => "ok", "commit" => @sha_a}
    end

    test "update.agent_host carries the refresh, setup_rewritten and a failed-unit COUNT, no ids",
         %{conn: conn} = ctx do
      ctx = Map.merge(ctx, setup_updater_dirs())

      write_status!(ctx.status_path, %{
        "agent_host" => %{
          "expected" => @tree_t2,
          "result" => "refreshed",
          "tree" => @tree_t2,
          "previous_tree" => @tree_t1,
          "refreshed_at" => "2026-12-15T15:00:00Z",
          "error" => nil,
          "setup_rewritten" => false,
          "agents_restart_pending" => @tree_t2,
          "agents_restarted_at" => nil,
          "agents_restart_failed" => [
            "burrow-agent@0193a1b2-0000-7000-8000-000000000003.service",
            "burrow-agent@0193a1b2-0000-7000-8000-000000000005.service"
          ]
        }
      })

      raw = conn |> get("/health") |> Map.fetch!(:resp_body)
      refute raw =~ "burrow-agent@"

      refute Regex.match?(
               ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/i,
               raw
             )

      assert drift(conn)["update"]["agent_host"] == %{
               "result" => "refreshed",
               "tree" => @tree_t2,
               "refreshed_at" => "2026-12-15T15:00:00Z",
               "setup_rewritten" => false,
               "agents_restart_pending" => @tree_t2,
               "agents_restarted_at" => nil,
               "agents_restart_failed_count" => 2
             }
    end
  end

  # Task 01a223a2 stage 1: the meetings readiness object.
  describe "meetings readiness" do
    @key "test-static-api-key-0123456789"
    @livekit_secret "health-livekit-secret-abcdef0123456789"

    setup do
      saved =
        Map.new(
          [:livekit, :meetings_rendered, :meetings_enabled],
          &{&1, Application.fetch_env(:platform, &1)}
        )

      Application.put_env(:platform, :sign_in_admin_api_key, @key)
      # A complete call server reads ok only with the meetings switch on
      # (task 01a28642 stage 3); config/test.exs pins it off.
      Application.put_env(:platform, :meetings_enabled, true)

      Application.put_env(:platform, :livekit,
        api_key: "health-livekit-key",
        api_secret: @livekit_secret,
        url: "wss://livekit.health.test"
      )

      Application.put_env(:platform, :meetings_rendered, %{
        transcription: "off",
        off_reason: "pending_key"
      })

      Application.put_env(:platform, :meetings_readiness_req_options,
        plug: {Req.Test, PlatformWeb.HealthControllerTest.Meetings}
      )

      Req.Test.stub(PlatformWeb.HealthControllerTest.Meetings, &Req.Test.json(&1, %{}))
      Platform.Meetings.Readiness.Cache.clear()

      on_exit(fn ->
        Enum.each(saved, fn
          {key, {:ok, value}} -> Application.put_env(:platform, key, value)
          {key, :error} -> Application.delete_env(:platform, key)
        end)

        Application.delete_env(:platform, :sign_in_admin_api_key)
        Application.delete_env(:platform, :meetings_readiness_req_options)
        Platform.Meetings.Readiness.Cache.clear()
      end)

      :ok
    end

    defp raw(conn, path, auth \\ nil) do
      conn = if auth, do: put_req_header(conn, "authorization", auth), else: conn
      conn = get(conn, path)
      assert conn.status == 200
      conn.resp_body
    end

    @reason_codes ~w(pending_key stt_not_rendered livekit_not_rendered no_media_server
                     turn_not_rendered no_backup backup_not_answerable assistant_not_seeded
                     voice_runtime_missing intent_no_assignee transcription_off)

    test "the public body carries state words for every piece and no reason code", %{conn: conn} do
      body = conn |> raw("/health") |> Jason.decode!()

      assert body["status"] == "ok"
      meetings = body["meetings"]
      assert meetings["status"] == "missing"

      assert Map.keys(meetings["pieces"]) |> Enum.sort() ==
               Platform.Meetings.Readiness.piece_names() |> Enum.map(&to_string/1) |> Enum.sort()

      assert meetings["pieces"]["livekit"] == "ok"
      assert meetings["pieces"]["transcription_primary"] == "missing"

      for {_piece, word} <- meetings["pieces"] do
        assert word in ~w(ok switched reduced down missing)
      end

      text = Jason.encode!(body)
      for code <- @reason_codes, do: refute(text =~ code)
      refute text =~ "livekit.health.test"
      refute text =~ "health-livekit-key"
      refute text =~ @livekit_secret
    end

    test "meetings switched off: livekit reads down in words, no code, no host or key", %{
      conn: conn
    } do
      Application.put_env(:platform, :meetings_enabled, false)

      body = conn |> raw("/health") |> Jason.decode!()
      assert body["status"] == "ok"
      assert body["meetings"]["pieces"]["livekit"] == "down"

      text = Jason.encode!(body)
      refute text =~ "meetings_switched_off"
      refute text =~ "MEETINGS_ENABLED"
      refute text =~ "livekit.health.test"
      refute text =~ "health-livekit-key"
      refute text =~ @livekit_secret
    end

    test "status stays 200 and ok while a meetings piece is down", %{conn: conn} do
      Application.put_env(:platform, :meetings_rendered, %{
        transcription: "off",
        off_reason: "disabled_by_owner"
      })

      body = conn |> raw("/health") |> Jason.decode!()
      assert body["status"] == "ok"
      assert body["meetings"]["status"] == "down"
    end

    test "a wrong or missing bearer with deep=meetings gets the plain body", %{conn: conn} do
      plain = conn |> raw("/health") |> Jason.decode!()

      for auth <- [nil, "Bearer wrong-key", "Bearer ", @key, "Basic " <> @key] do
        assert conn |> raw("/health?deep=meetings", auth) |> Jason.decode!() == plain
      end
    end

    test "the right bearer with deep=meetings runs the probe and adds reason codes", %{conn: conn} do
      test_pid = self()

      Req.Test.stub(PlatformWeb.HealthControllerTest.Meetings, fn conn ->
        send(test_pid, {:probed, conn.request_path})
        Req.Test.json(conn, %{})
      end)

      body = conn |> raw("/health?deep=meetings", "Bearer " <> @key) |> Jason.decode!()
      assert_received {:probed, "/twirp/livekit.RoomService/ListRooms"}

      assert body["meetings"]["pieces"]["livekit"] == %{"state" => "ok", "reason" => nil}

      assert body["meetings"]["pieces"]["transcription_primary"] == %{
               "state" => "missing",
               "reason" => "pending_key"
             }

      refute Jason.encode!(body) =~ @livekit_secret

      # Task 01a223a2 stage 6: the live rooms' tiers, counts and ids only.
      assert %{"count" => _, "transcription" => _, "assistant" => _, "not_normal" => _} =
               body["meetings"]["rooms"]

      refute Map.has_key?(Jason.decode!(raw(conn, "/health"))["meetings"], "rooms")
    end

    # Task 01a2865d stage 3: rooms waiting on the transcriber, ids only.
    test "deep=meetings lists a room waiting on the transcriber, with no participant name",
         %{conn: conn} do
      Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})
      saved = Application.fetch_env(:platform, :livekit_req_client)
      saved_backoff = Application.fetch_env(:platform, :transcriber_redispatch_backoff_ms)

      on_exit(fn ->
        for {key, value} <- [
              livekit_req_client: saved,
              transcriber_redispatch_backoff_ms: saved_backoff
            ] do
          case value do
            {:ok, v} -> Application.put_env(:platform, key, v)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)

      n = System.unique_integer([:positive])
      human_name = "Waiting Human #{n}"

      {:ok, space} =
        Platform.Chat.create_space(%{name: "HR #{n}", slug: "hr-#{n}", kind: "channel"})

      # Created before the stub is the client, like the redispatcher's own
      # tests; no test reaches a real LiveKit.
      Application.put_env(:platform, :livekit_req_client, Req.new(plug: {Req.Test, __MODULE__}))
      Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"id" => "AD_test"}))
      Application.put_env(:platform, :transcriber_redispatch_backoff_ms, [60_000])
      {:ok, room} = Platform.Meetings.ensure_room(space.id)
      {:ok, room} = Platform.Meetings.activate_room(room)
      on_exit(fn -> Platform.Meetings.TranscriberRedispatcher.room_closed(room.id) end)

      user =
        Platform.Repo.insert!(%Platform.Accounts.User{
          email: "hr-#{n}@example.com",
          name: human_name,
          oidc_sub: "oidc-hr-#{n}"
        })

      {:ok, _} =
        Platform.Meetings.upsert_live_participant(room, %{
          identity: "user:#{user.id}",
          name: human_name
        })

      redispatcher = Process.whereis(Platform.Meetings.TranscriberRedispatcher)
      Req.Test.allow(__MODULE__, self(), redispatcher)
      Platform.Meetings.TranscriberRedispatcher.transcriber_left(room)
      _ = :sys.get_state(redispatcher)

      body = conn |> raw("/health?deep=meetings", "Bearer " <> @key) |> Jason.decode!()

      assert %{"rooms_waiting" => waiting, "rooms" => rooms} =
               body["meetings"]["transcriber_redispatch"]

      assert is_integer(waiting) and waiting >= 1
      assert [row] = Enum.filter(rooms, &(&1["room_id"] == room.id))

      assert Map.keys(row) |> Enum.sort() ==
               ~w(attempts last_result room_id waiting_since)

      assert is_integer(row["attempts"])
      assert {:ok, _, _} = DateTime.from_iso8601(row["waiting_since"])

      text = Jason.encode!(body)
      refute text =~ human_name
      refute text =~ room.livekit_room_name
      refute text =~ space.name

      # The plain body never carries it.
      refute Map.has_key?(
               Jason.decode!(raw(conn, "/health"))["meetings"],
               "transcriber_redispatch"
             )
    end

    test "a probe timeout reads down in the deep body, still 200", %{conn: conn} do
      Req.Test.stub(
        PlatformWeb.HealthControllerTest.Meetings,
        &Req.Test.transport_error(&1, :timeout)
      )

      body = conn |> raw("/health?deep=meetings", "Bearer " <> @key) |> Jason.decode!()
      assert body["status"] == "ok"

      assert body["meetings"]["pieces"]["livekit"] == %{
               "state" => "down",
               "reason" => "livekit_unreachable"
             }

      assert body["meetings"]["status"] == "down"
    end
  end

  describe "modules (task 01a252b4)" do
    defmodule ProbeApp do
      @moduledoc false
      use Application

      @impl true
      def start(_type, _args),
        do: Supervisor.start_link([{Agent, fn -> :idle end}], strategy: :one_for_one)
    end

    defmodule ProbeExtension do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: []
      def mcp_tool_bundles, do: []
      def runtime_channel_events, do: []
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def experiment_surfaces, do: []
      def experiment_metrics, do: %{}
      def migrations_path, do: nil
    end

    # Configured but owned by no loaded application: not in the build.
    defmodule UnownedExtension do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: []
      def mcp_tool_bundles, do: []
      def runtime_channel_events, do: []
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def experiment_surfaces, do: []
      def experiment_metrics, do: %{}
      def migrations_path, do: nil
    end

    setup do
      previous = Application.fetch_env(:platform, :extensions)
      app = :"health_module_probe_#{System.unique_integer([:positive])}"

      :ok =
        :application.load(
          {:application, app,
           [
             description: ~c"probe",
             vsn: ~c"1",
             modules: [ProbeExtension],
             registered: [],
             applications: [:kernel, :stdlib],
             mod: {ProbeApp, []}
           ]}
        )

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:platform, :extensions, value)
          :error -> Application.delete_env(:platform, :extensions)
        end

        _ = Application.stop(app)
        _ = :application.unload(app)
      end)

      {:ok, _} = Application.ensure_all_started(app, :temporary)
      %{app: app, key: Atom.to_string(app)}
    end

    defp health_body(conn) do
      conn = get(conn, "/health")
      assert conn.status == 200
      Jason.decode!(conn.resp_body)
    end

    # Kills the probe's only child until its supervisor reaches the default
    # restart intensity and gives up, as a module's top supervisor would.
    defp give_up!(app) do
      {:ok, sup} = :application.get_supervisor(app)
      give_up_sup!(sup)
    end

    # Returns on the top supervisor's :DOWN only. The application controller
    # drops the application later, a few process hops away (the master's
    # loop_it process exits, the master exits, the controller handles the
    # master's EXIT), so a read of Application.started_applications/0 right
    # after this can still list the application. Use await_stopped!/2 for that.
    defp give_up_sup!(sup) do
      ref = Process.monitor(sup)

      ExUnit.CaptureLog.capture_log(fn ->
        Enum.each(1..10, fn _ -> kill_child(sup) end)
        assert_receive {:DOWN, ^ref, :process, ^sup, :shutdown}, 2_000
      end)
    end

    # Waits until the application controller no longer lists `app` as started.
    defp await_stopped!(app, timeout_ms \\ 2_000) do
      Enum.find_value(1..max(div(timeout_ms, 10), 1), fn _ ->
        if List.keymember?(Application.started_applications(), app, 0),
          do: Process.sleep(10) && nil,
          else: true
      end) ||
        flunk(
          "#{inspect(app)} was still in Application.started_applications/0 #{timeout_ms} ms " <>
            "after its top supervisor went DOWN: the application controller never handled " <>
            "the application master's exit"
        )
    end

    defp kill_child(sup) do
      case Supervisor.which_children(sup) do
        [{_, child, _, _}] when is_pid(child) -> Process.exit(child, :kill)
        _ -> :ok
      end

      Process.sleep(20)
    catch
      :exit, _ -> :ok
    end

    test "a configured, started module reads running", %{conn: conn, key: key} do
      Application.put_env(:platform, :extensions, [ProbeExtension])

      body = health_body(conn)
      assert body["status"] == "ok"
      assert body["modules"] == %{key => "running"}
    end

    test "a module whose supervisor gave up reads stopped, and status stays ok and 200",
         %{conn: conn, app: app, key: key} do
      Application.put_env(:platform, :extensions, [ProbeExtension])
      give_up!(app)
      # /health reads the application controller's started list, which lags
      # the supervisor's :DOWN by a few process hops; wait on the controller.
      await_stopped!(app)

      body = health_body(conn)
      assert body["status"] == "ok"
      assert body["modules"] == %{key => "stopped"}
      assert is_binary(body["commit"])
    end

    # /health reads the application controller's started list, so it can read
    # "running" for an instant after the top supervisor dies, until the
    # controller handles the master's exit. That lag is transient and the next
    # read is right; do not "fix" ModuleAppWatch.states/0 by reading the
    # supervisor instead. This holds the master to read the window
    # deterministically.
    test "/health reads running until the application master exits (control, task 01a2547d)",
         %{conn: conn, app: app, key: key} do
      Application.put_env(:platform, :extensions, [ProbeExtension])

      # Both pids before the hold: get_supervisor is a call to the master.
      master = :application_controller.get_master(app)
      {:ok, sup} = :application.get_supervisor(app)

      # The BIF, not :sys.suspend: the master's main loop is a bare receive.
      # Suspending the controller instead would block /health itself. If this
      # process dies mid-hold, its suspends are released automatically, so the
      # on_exit Application.stop cannot wedge on a held master.
      true = :erlang.suspend_process(master)

      try do
        give_up_sup!(sup)
        assert health_body(conn)["modules"] == %{key => "running"}
        assert_raise ExUnit.AssertionError, fn -> await_stopped!(app, 100) end
      after
        true = :erlang.resume_process(master)
      end

      await_stopped!(app)
      body = health_body(conn)
      assert body["status"] == "ok"
      assert body["modules"] == %{key => "stopped"}
    end

    test "no modules configured omits the key", %{conn: conn} do
      Application.put_env(:platform, :extensions, [])
      refute Map.has_key?(health_body(conn), "modules")

      Application.delete_env(:platform, :extensions)
      refute Map.has_key?(health_body(conn), "modules")
    end

    test "a configured module no application owns is absent, never stopped",
         %{conn: conn, key: key} do
      Application.put_env(:platform, :extensions, [UnownedExtension])
      refute Map.has_key?(health_body(conn), "modules")

      Application.put_env(:platform, :extensions, [UnownedExtension, ProbeExtension])
      assert health_body(conn)["modules"] == %{key => "running"}
    end

    test "a failed module state read reports unavailable, and status stays ok and 200",
         %{conn: conn} do
      Application.put_env(:platform, :extensions, [ProbeExtension])

      Application.put_env(:platform, :health_module_states_reader, fn ->
        raise RuntimeError, "secret-detail-never-logged"
      end)

      on_exit(fn -> Application.delete_env(:platform, :health_module_states_reader) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          body = health_body(conn)
          assert body["modules"] == "unavailable"
          assert body["status"] == "ok"
        end)

      assert log =~ "RuntimeError"
      refute log =~ "secret-detail-never-logged"
    end
  end
end
