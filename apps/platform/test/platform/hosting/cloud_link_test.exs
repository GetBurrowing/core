defmodule Platform.Hosting.CloudLinkTest do
  @moduledoc """
  `Platform.Hosting.CloudLink` (task 01a22918 stage 1) against a `Req.Test`
  stub of Burrow Cloud: on -> off -> on cycles, acknowledgements that carry
  a sha256 prefix and never the token, and a cloud that is down or answers
  404 keeping the last applied state, including across a restart.

  `async: false`: the link runs in its own process (shared Req.Test and DB
  sandbox modes), and the route cache is node-wide.
  """

  use Platform.DataCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.GatewayRoute

  @stub CloudLink
  @cloud "https://cloud.link.test"
  @link_token "link-token-cloud-link-test-7a6b5c"
  @token "bgw_cloud-link-test-token-1f2e3d"
  @rotated "bgw_cloud-link-test-token-rotated"
  @gateway "https://cloud.link.test/api/gateway/v1"
  @purchase "https://cloud.link.test/credits/open/purchase-code-9a8b7c6d"
  @own "https://own-stt.link.test/v1"
  @own_key "own-stt-key-link-test-4d3c2b"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    saved = Application.fetch_env(:platform, :meetings_stt_customer)
    Application.delete_env(:platform, :meetings_stt_customer)
    GatewayRoute.reset_cache()

    on_exit(fn ->
      case saved do
        {:ok, value} -> Application.put_env(:platform, :meetings_stt_customer, value)
        :error -> Application.delete_env(:platform, :meetings_stt_customer)
      end

      GatewayRoute.reset_cache()
    end)

    :ok
  end

  # The cloud's answer for the next poll, and every ack it receives, as
  # messages to the test process.
  defp cloud!(answer_fun) do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      send(test, {:auth, Plug.Conn.get_req_header(conn, "authorization")})

      case conn.request_path do
        "/api/installs/v1/link" ->
          answer_fun.(conn)

        "/api/installs/v1/link/ack" ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          send(test, {:ack, body})
          Req.Test.json(conn, %{ok: true})
      end
    end)
  end

  # The cloud with a purchase page: `purchase` answers POST /link/purchase.
  defp selling!(link, purchase \\ fn conn -> Req.Test.json(conn, %{url: @purchase}) end) do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:cloud, conn.method, conn.request_path, body})

      case conn.request_path do
        "/api/installs/v1/link/purchase" -> purchase.(conn)
        "/api/installs/v1/link/purchase/check" -> Req.Test.json(conn, %{credit_purchase: nil})
        "/api/installs/v1/link/ack" -> Req.Test.json(conn, %{ok: true})
        "/api/installs/v1/link" -> Req.Test.json(conn, link.())
      end
    end)
  end

  defp linked! do
    Application.put_env(:platform, :burrow_cloud_link, url: @cloud, token: @link_token)
    on_exit(fn -> Application.delete_env(:platform, :burrow_cloud_link) end)
  end

  defp answering(link), do: cloud!(fn conn -> Req.Test.json(conn, link) end)

  defp link(on?, token) do
    %{
      agent_credits: on?,
      support_credits: on?,
      ai_usage_suspended: false,
      gateway: %{base_url: @gateway, token: token}
    }
  end

  defp start_link!(name \\ nil) do
    # A long poll interval: each test drives polls through refresh/1 (the
    # boot poll runs first and is drained by the caller's first refresh).
    pid =
      start_supervised!(
        {CloudLink, config: [url: @cloud, token: @link_token], poll_ms: 3_600_000, name: name}
      )

    pid
  end

  defp drain do
    receive do
      {:ack, _} -> drain()
      {:auth, _} -> drain()
    after
      0 -> :ok
    end
  end

  test "unlinked (no url or no token): start_link ignores" do
    assert CloudLink.start_link(config: []) == :ignore
    assert CloudLink.start_link(config: [url: @cloud]) == :ignore
    assert CloudLink.start_link(config: [token: @link_token]) == :ignore
  end

  test "a self-host or team install (no link config) runs no link and makes no HTTP to the cloud" do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      send(test, {:cloud_call, conn.request_path}) && Req.Test.json(conn, %{})
    end)

    assert Application.get_env(:platform, :burrow_cloud_link) == nil
    refute CloudLink.configured?()
    assert Process.whereis(CloudLink) == nil
    assert CloudLink.start_link() == :ignore
    assert CloudLink.refresh() == {:error, :not_linked}
    refute_received {:cloud_call, _}
  end

  test "polls with the link token as bearer" do
    answering(link(false, nil))
    pid = start_link!()
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert_received {:auth, ["Bearer " <> @link_token]}
  end

  test "on -> off -> on: store, drop, store; the ack carries a sha256 prefix, never the token" do
    answering(link(true, @token))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}

    assert_received {:ack, ack}

    assert Jason.decode!(ack) == %{
             "status" => "token_applied",
             "token_sha256_prefix" => GatewayRoute.fingerprint(@token)
           }

    refute ack =~ @token
    drain()

    # The same token again: no second ack.
    assert {:ok, :stored} = CloudLink.refresh(pid)
    refute_received {:ack, _}

    answering(link(false, nil))
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert GatewayRoute.current() == :none

    answering(link(true, @rotated))
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert GatewayRoute.resolve() == {:gateway, @gateway, @rotated}
    assert_received {:ack, ack2}
    assert Jason.decode!(ack2)["token_sha256_prefix"] == GatewayRoute.fingerprint(@rotated)
    refute ack2 =~ @rotated
  end

  test "off drops the token and the route" do
    answering(link(true, @token))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)
    assert {:gateway, _} = GatewayRoute.current()

    # Burrow Cloud still echoes a token, but credits are off: it is dropped.
    answering(link(false, @token))
    assert {:ok, :off} = CloudLink.refresh(pid)
    assert GatewayRoute.current() == :none
    refute GatewayRoute.entitlement().token_held

    GatewayRoute.reset_cache()
    assert GatewayRoute.current() == :none
  end

  test "credits on, no token sent and none held: acks token_missing" do
    answering(link(true, nil))
    pid = start_link!()
    assert {:ok, :token_missing} = CloudLink.refresh(pid)
    assert_received {:ack, ack}
    assert Jason.decode!(ack) == %{"status" => "token_missing"}
    assert GatewayRoute.current() == :none
  end

  test "a 404 and a timeout keep the last applied state and log a code" do
    answering(link(true, @token))
    pid = start_link!()
    assert {:ok, :stored} = CloudLink.refresh(pid)

    cloud!(fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    log =
      capture_log(fn -> assert {:error, :link_not_found} = CloudLink.refresh(pid) end)

    assert log =~ "[hosting] cloud_link link_not_found"
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}

    cloud!(fn conn -> Req.Test.transport_error(conn, :timeout) end)

    log =
      capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)

    assert log =~ "[hosting] cloud_link link_unreachable"
    refute log =~ @token
    refute log =~ @link_token
    assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
  end

  describe "a restart with Burrow Cloud unreachable" do
    test "a credit install still routes to the gateway from its cached state" do
      answering(link(true, @token))
      pid = start_link!()
      assert {:ok, :stored} = CloudLink.refresh(pid)
      stop_supervised!(CloudLink)

      # The restart: the in-memory copy is gone; the cloud now times out.
      GatewayRoute.reset_cache()
      cloud!(fn conn -> Req.Test.transport_error(conn, :timeout) end)
      pid = start_link!()

      capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)
      assert GatewayRoute.resolve() == {:gateway, @gateway, @token}
    end

    test "a non-credit install still routes to its own key" do
      Application.put_env(:platform, :meetings_stt_customer, %{base_url: @own, api_key: @own_key})
      answering(link(false, nil))
      pid = start_link!()
      assert {:ok, :off} = CloudLink.refresh(pid)
      stop_supervised!(CloudLink)

      GatewayRoute.reset_cache()
      cloud!(fn conn -> Plug.Conn.send_resp(conn, 500, "") end)
      pid = start_link!()

      capture_log(fn -> assert {:error, :link_error} = CloudLink.refresh(pid) end)
      assert GatewayRoute.resolve() == {:customer, @own, @own_key}
    end

    test "a non-credit install that never reached the cloud routes to its own key" do
      Application.put_env(:platform, :meetings_stt_customer, %{base_url: @own, api_key: @own_key})
      cloud!(fn conn -> Req.Test.transport_error(conn, :timeout) end)
      pid = start_link!()

      capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)
      assert GatewayRoute.resolve() == {:customer, @own, @own_key}
    end
  end

  describe "buying credits (task 01a29583 stage 4)" do
    setup do
      linked!()
      waits = Application.get_env(:platform, :credit_purchase_refresh_waits_ms)
      Application.put_env(:platform, :credit_purchase_refresh_waits_ms, [0, 1, 1, 1, 1])

      on_exit(fn ->
        if waits,
          do: Application.put_env(:platform, :credit_purchase_refresh_waits_ms, waits),
          else: Application.delete_env(:platform, :credit_purchase_refresh_waits_ms)
      end)
    end

    # T4. Mutant: return_to not checked here -> red.
    test "a way back off this install is refused and nothing is sent" do
      selling!(fn -> link(true, nil) end)

      for bad <- [
            "https://evil.test/a",
            "//evil.test",
            "/\\evil.test",
            "/%2F/evil.test",
            "/a?to=%252F%252Fevil.test",
            "/a?to=%25255Cevil",
            "/a b",
            "/a%0d%0aLocation:x",
            "/a%C2%85b",
            "/%FF",
            "admin",
            "/" <> String.duplicate("a", 512),
            nil
          ] do
        assert {bad, CloudLink.purchase_url(bad)} == {bad, {:error, :invalid_return}}
      end

      refute_received {:cloud, _, _, _}
    end

    test "the link, asked for with the way back" do
      selling!(fn -> link(true, nil) end)

      return_to = "/hosting/credits/returned?to=%2Fadmin%23agent-usage"
      assert CloudLink.purchase_url(return_to) == {:ok, @purchase}
      assert_received {:cloud, "POST", "/api/installs/v1/link/purchase", body}
      assert Jason.decode!(body) == %{"return_to" => return_to}
    end

    test "each refusal has its own code; anything unknown is unreachable" do
      refusal = fn status, code ->
        fn conn ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{error: %{code: code}})
        end
      end

      for {answer, code} <- [
            {refusal.(409, "sales_off"), :sales_off},
            {refusal.(409, "install_needs_update"), :install_needs_update},
            {refusal.(409, "install_cannot_be_checked"), :install_cannot_be_checked},
            {refusal.(409, "purchase_pending"), :purchase_pending},
            {refusal.(409, "something_new"), :unreachable},
            {refusal.(422, "invalid_return"), :invalid_return},
            {refusal.(401, "unauthorized"), :not_linked},
            {refusal.(403, "forbidden"), :not_linked},
            {refusal.(404, "not_found"), :unreachable},
            {refusal.(500, "oops"), :unreachable},
            {fn conn -> Req.Test.transport_error(conn, :timeout) end, :unreachable},
            {fn conn -> Req.Test.json(conn, %{}) end, :unreachable}
          ] do
        selling!(fn -> link(true, nil) end, answer)
        capture_log(fn -> assert CloudLink.purchase_url("/admin") == {:error, code} end)
      end
    end

    test "an install without a link asks nobody" do
      Application.delete_env(:platform, :burrow_cloud_link)
      selling!(fn -> link(true, nil) end)
      assert CloudLink.purchase_url("/admin") == {:error, :not_linked}
      assert CloudLink.check_purchase() == {:error, :not_linked}
      refute_received {:cloud, _, _, _}
    end

    # Mutant: the purchase asked through the link's process -> red.
    test "a slow poll holds up nobody who buys" do
      test = self()

      Req.Test.stub(@stub, fn conn ->
        if conn.request_path == "/api/installs/v1/link/purchase" do
          Req.Test.json(conn, %{url: @purchase})
        else
          send(test, {:polling, self()})

          receive do
            :go_on -> Req.Test.json(conn, link(false, nil))
          end
        end
      end)

      start_link!(CloudLink)
      assert_receive {:polling, poll}, 5_000
      assert CloudLink.purchase_url("/admin") == {:ok, @purchase}
      send(poll, :go_on)
    end

    # T13. Mutant: the url in a log line -> red.
    test "the purchase link is in no log line" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      selling!(fn -> link(true, nil) end)
      log = capture_log(fn -> assert {:ok, @purchase} = CloudLink.purchase_url("/admin") end)
      refute log =~ "purchase-code"
      refute log =~ @link_token
    end

    # T10. Mutant: a shorter default -> red.
    # The link process with a cloud that answers `suspended?`, its last poll `ms` ago.
    defp suspended_link!(suspended? \\ true) do
      test = self()

      cloud!(fn conn ->
        send(test, :polled)
        Req.Test.json(conn, %{link(true, @token) | ai_usage_suspended: suspended?})
      end)

      pid = start_link!(CloudLink)
      _ = :sys.get_state(pid)
      assert_received :polled
      pid
    end

    defp polled_ago!(pid, ms) do
      :sys.replace_state(pid, &%{&1 | polled_at: System.monotonic_time(:millisecond) - ms})
    end

    defp page!, do: spawn(fn -> receive do: (:close -> :ok) end)

    # Mutants: no limit, a failed poll not counted, no later poll, one for each
    # page, or one after another -> red.
    test "a recheck polls at once after 30 seconds, else once when they are over" do
      pid = suspended_link!()
      polled_ago!(pid, 30_000)
      assert CloudLink.recheck() == :ok
      _ = :sys.get_state(pid)
      assert_received :polled

      # Three pages, one of them twice: one poll, and not before its time.
      cloud!(fn conn ->
        send(Process.whereis(:recheck_test), :polled)
        Plug.Conn.send_resp(conn, 500, "")
      end)

      Process.register(self(), :recheck_test)
      polled_ago!(pid, 29_600)
      pages = [self(), self(), page!(), page!()]
      Enum.each(pages, &CloudLink.recheck/1)
      _ = :sys.get_state(pid)
      refute_received :polled
      assert_receive :polled, 5_000
      # It failed, and still asks for no other.
      _ = :sys.get_state(pid)
      refute_receive :polled, 600
      assert :sys.get_state(pid).recheck == nil
    end

    # Mutants: the closed page still counts; the state isn't looked at again; the
    # regular poll doesn't take its place -> red.
    test "a waiting recheck is dropped when its page closed, or nothing says unpaid" do
      pid = suspended_link!()
      waiting? = fn -> :sys.get_state(pid).recheck != nil end

      # The page is closed.
      page = page!()
      polled_ago!(pid, 29_600)
      CloudLink.recheck(page)
      assert waiting?.()
      ref = Process.monitor(page)
      send(page, :close)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      refute waiting?.()
      refute_receive :polled, 600

      # Another poll came first.
      polled_ago!(pid, 29_600)
      CloudLink.recheck()
      assert waiting?.()
      CloudLink.refresh()
      assert_received :polled
      refute waiting?.()
      refute_receive :polled, 600

      # Paid meanwhile, as another node may have written.
      polled_ago!(pid, 29_600)
      CloudLink.recheck()
      GatewayRoute.apply_link(link(true, @token))
      refute_receive :polled, 600
      refute waiting?.()
    end

    test "a recheck without a link asks nobody" do
      assert CloudLink.recheck() == :ok
    end

    test "the poll's own interval stays five minutes" do
      selling!(fn -> link(false, nil) end)
      pid = start_supervised!({CloudLink, name: nil})
      assert :sys.get_state(pid).poll_ms == 300_000
    end

    # ── The shorter interval after a purchase link ──

    # Burrow Cloud's answer, `purchase` as the latest one; nil doesn't answer.
    defp latest!(id, state) do
      purchase = %{id: id, state: state, age_seconds: 1}
      selling!(fn -> Map.put(link(true, @token), :credit_purchase, purchase) end)
    end

    # A purchase link was handed out; the link process with its real times.
    defp waiting_for_purchase!(id \\ "p1", state \\ "credited") do
      linked!()
      latest!(id, state)
      pid = start_link!(CloudLink)
      _ = :sys.get_state(pid)
      assert {:ok, _} = CloudLink.purchase_url("/admin")
      _ = :sys.get_state(pid)
      flush()
      pid
    end

    # Milliseconds until the next regular look, of the one timer.
    defp next_look(pid), do: Process.read_timer(:sys.get_state(pid).timer)

    defp link_age!(pid, seconds) do
      since = System.monotonic_time(:millisecond) - seconds * 1000
      :sys.replace_state(pid, &put_in(&1.purchase.since, since))
    end

    # Everything `pid` would still get from a timer, besides the one it keeps.
    defp look!(pid) do
      before = :sys.get_state(pid).timer
      send(pid, :poll)
      after_ = :sys.get_state(pid).timer
      assert before != after_
      # Mutant: a second timer -> red.
      assert Process.read_timer(before) == false
      after_
    end

    # Mutants: no end; the times of the link itself -> red.
    test "after a purchase link: 10 seconds, then 30, and after 35 minutes the regular one" do
      pid = waiting_for_purchase!()
      assert next_look(pid) in 5_000..10_000

      for {age, pause} <- [{60, 10_000}, {119, 10_000}, {121, 30_000}, {2_090, 30_000}] do
        link_age!(pid, age)
        look!(pid)
        assert {age, next_look(pid) in (pause - 5_000)..pause} == {age, true}
      end

      link_age!(pid, 2_101)
      look!(pid)
      assert next_look(pid) > 3_000_000
      assert :sys.get_state(pid).purchase == nil
    end

    test "a second link starts the time anew, with the one timer" do
      pid = waiting_for_purchase!()
      link_age!(pid, 1_000)
      look!(pid)
      assert next_look(pid) > 20_000
      before = :sys.get_state(pid).timer
      assert {:ok, _} = CloudLink.purchase_url("/admin")
      assert next_look(pid) in 5_000..10_000
      assert Process.read_timer(before) == false
    end

    # Mutant: what was known here before the link counts as the latest one -> red.
    test "a purchase that ended before the link, and that nobody here knew of, ends nothing" do
      linked!()
      latest!("p0", "credited")
      pid = start_link!(CloudLink)
      _ = :sys.get_state(pid)
      latest!("p1", "credited")
      assert {:ok, _} = CloudLink.purchase_url("/admin")
      _ = :sys.get_state(pid)
      look!(pid)
      assert next_look(pid) in 5_000..10_000
    end

    # Mutant: an earlier purchase's end counts -> red in the first test.
    test "it is over at once when this purchase is credited or failed" do
      for {state, over?} <- [
            {"open", false},
            {"confirming", false},
            {"unresolved", false},
            {"credited", true},
            {"failed", true}
          ] do
        pid = waiting_for_purchase!()
        before = :sys.get_state(pid).timer
        latest!("p2", state)
        # Whoever asks: here a person, not the timer.
        assert {:ok, _} = CloudLink.refresh()
        assert {state, :sys.get_state(pid).purchase == nil} == {state, over?}
        assert {state, next_look(pid) > 3_000_000} == {state, over?}
        assert {state, Process.read_timer(before) == false} == {state, over?}
        stop_supervised!(CloudLink)
      end
    end

    test "an answer that doesn't come, or says it's too much, ends it too" do
      for status <- [500, 429] do
        pid = waiting_for_purchase!()

        Req.Test.stub(@stub, fn conn -> Plug.Conn.send_resp(conn, status, "") end)
        capture_log(fn -> look!(pid) end)
        assert next_look(pid) > 3_000_000
        # And no link, no shorter interval.
        assert {:error, _} = CloudLink.purchase_url("/admin")
        assert next_look(pid) > 3_000_000
        stop_supervised!(CloudLink)
      end
    end

    test "after a restart the interval is the regular one, and the regular look is there" do
      _pid = waiting_for_purchase!()
      stop_supervised!(CloudLink)
      pid = start_link!(CloudLink)
      assert next_look(pid) > 3_000_000
      assert_received {:cloud, "GET", "/api/installs/v1/link", _}
    end

    # Mutant: no limit -> red.
    test "a page that opens asks only when the last look is 10 seconds old" do
      latest!("p1", "credited")
      pid = start_link!(CloudLink)
      _ = :sys.get_state(pid)
      flush()

      for {ago, asked?} <- [{0, false}, {9_000, false}, {10_000, true}] do
        polled_ago!(pid, ago)
        for _ <- 1..3, do: :ok = CloudLink.refresh_async()
        _ = :sys.get_state(pid)
        asked = for {:cloud, "GET", _, _} <- mailbox(), do: 1
        assert {ago, length(asked)} == {ago, if(asked?, do: 1, else: 0)}
      end

      # A person who presses Check again always gets an answer.
      assert {:ok, _} = CloudLink.refresh()
      assert_received {:cloud, "GET", _, _}
    end

    defp mailbox do
      receive do
        message -> [message | mailbox()]
      after
        0 -> []
      end
    end

    # Mutant: stop as soon as credits are on -> red (one poll).
    test "after a purchase: polls until this purchase is settled, whatever credits say" do
      states = :counters.new(1, [])

      selling!(fn ->
        :counters.add(states, 1, 1)
        state = if :counters.get(states, 1) < 4, do: "confirming", else: "credited"

        Map.put(link(true, @token), :credit_purchase, %{
          id: "p2",
          state: state,
          age_seconds: 1
        })
      end)

      start_link!(CloudLink)
      # The boot poll and two of the five end at "confirming".
      assert {:ok, :stored} = CloudLink.refresh()
      :ok = GatewayRoute.subscribe()
      :ok = CloudLink.refresh_after_purchase()
      assert_receive :hosting_entitlement, 2_000
      assert GatewayRoute.credit_purchase().state == :credited

      polls = :counters.get(states, 1)
      assert polls == 4
      idle!()
      assert :counters.get(states, 1) == polls
    end

    test "an unpaid purchase is asked about five times and no more" do
      polls = :counters.new(1, [])

      selling!(fn ->
        :counters.add(polls, 1, 1)
        Map.put(link(true, @token), :credit_purchase, %{id: "p", state: "open", age_seconds: 1})
      end)

      start_link!(CloudLink)
      _ = :sys.get_state(CloudLink)
      :counters.put(polls, 1, 0)
      :ok = CloudLink.refresh_after_purchase()
      idle!()
      assert :counters.get(polls, 1) == 5
      refute_received {:cloud, "POST", "/api/installs/v1/link/purchase/check", _}
    end

    # Mutant: a failed poll ends it on what was held before -> red.
    test "a poll that fails doesn't end it on an earlier purchase's state" do
      polls = :counters.new(1, [])
      credited = %{id: "p1", state: "credited", age_seconds: 900}
      {:ok, _} = GatewayRoute.apply_link(Map.put(link(true, @token), :credit_purchase, credited))

      cloud!(fn conn ->
        :counters.add(polls, 1, 1)
        Plug.Conn.send_resp(conn, 500, "")
      end)

      capture_log(fn ->
        start_link!(CloudLink)
        _ = :sys.get_state(CloudLink)
        :counters.put(polls, 1, 0)
        :ok = CloudLink.refresh_after_purchase()
        idle!()
      end)

      assert :counters.get(polls, 1) == 5
    end

    # Mutant: Check again doesn't ask the payment provider -> red.
    test "Check again has Burrow Cloud ask first, then polls" do
      selling!(fn -> link(false, nil) end)
      start_link!(CloudLink)
      _ = :sys.get_state(CloudLink)
      flush()
      :ok = CloudLink.refresh_after_purchase(check: true)
      idle!()
      assert_received {:cloud, method, path, _}
      assert {method, path} == {"POST", "/api/installs/v1/link/purchase/check"}
      assert_received {:cloud, "GET", "/api/installs/v1/link", _}
    end
  end

  # Everything started beside the page has ended.
  defp idle! do
    for {_, pid, _, _} <- Supervisor.which_children(Platform.TaskSupervisor), is_pid(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    end
  end

  defp flush do
    receive do
      {:cloud, _, _, _} -> flush()
    after
      0 -> :ok
    end
  end
end
