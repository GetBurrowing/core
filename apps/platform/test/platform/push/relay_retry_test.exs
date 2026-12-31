defmodule Platform.Push.RelayRetryTest do
  @moduledoc """
  What happens to a notification the push relay doesn't take (task 01a2b0fc):
  `Platform.Push.Relay` and `Platform.Push.RelayRetry`.

  Faults these name:

    * no second try after a 502 or a 503 -> "away for a while" goes red;
    * a second try after a 401, a 409 or a 422 -> "never tried again" goes red;
    * the waits have no random part, or too much -> "each wait" goes red;
    * no cap -> "the oldest are dropped" goes red;
    * a later try goes to a signed-out phone -> "gone in the meantime" goes red;
    * an old address refused counts against the new one -> "before the address changed".
  """
  # async: false: the retries run in processes of their own, on shared stubs and database.
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Platform.AsyncAssertions
  import Platform.PushRelayFixtures

  alias Platform.Push
  alias Platform.Push.Notification
  alias Platform.Push.Relay
  alias Platform.Push.RelayRetry

  @credential "made-up-retry-credential-0123456789"
  @sent {200, %{"results" => [%{"status" => "sent"}]}}

  setup context do
    Req.Test.set_req_test_to_shared(context)
    isolate_push_env!()
    relay!(@credential)
    waits!([10, 10, 10, 10, 10])
    :ok
  end

  defp relay!(credential) do
    Application.put_env(:platform, :push_relay,
      url: "https://relay.example.test",
      credential: credential
    )
  end

  defp waits!(ms), do: Application.put_env(:platform, :push_relay_retry_schedule_ms, ms)

  # The relay gives these answers one after the other, then `:sent` for ever.
  # `:away` is a broken connection. Every request goes to the test.
  defp relay_answers!(answers) do
    test = self()
    {:ok, left} = Agent.start_link(fn -> answers end)

    Req.Test.stub(Platform.Push.Relay, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      send(test, {:request, auth, Jason.decode!(raw)["notifications"]})

      case Agent.get_and_update(left, &List.pop_at(&1, 0)) do
        :away ->
          Req.Test.transport_error(conn, :econnrefused)

        nil ->
          answer(conn, @sent)

        status when is_integer(status) ->
          answer(conn, {status, %{"error" => "made up"}})

        {_status, _body} = answer ->
          answer(conn, answer)
      end
    end)
  end

  defp answer(conn, {status, body}),
    do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  defp person! do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      name: "Robin",
      email: "retry-#{n}@example.com",
      oidc_sub: "retry-#{n}"
    })
  end

  defp phone!(user),
    do: insert_apns_device!(user, token: Base.encode16(:crypto.strong_rand_bytes(32)))

  defp notification(more \\ %{}) do
    Notification.new(
      Map.merge(%{kind: "chat_mention", title: "ZEBRA-1", body: "ZEBRA-2", url: "/chat"}, more)
    )
  end

  defp send!(user), do: Relay.deliver_to_user(user.id, notification(), :ios)

  defp send_and_settle!(user) do
    send!(user)
    settled!()
  end

  defp requests(found \\ []) do
    receive do
      {:request, auth, items} -> requests([{auth, items} | found])
    after
      0 -> Enum.reverse(found)
    end
  end

  defp settled! do
    assert_eventually(fn -> RelayRetry.waiting() == 0 end, 5_000)
    # The last try may still be on its way.
    Process.sleep(100)
  end

  test "the relay is away for a while: tried again until it is there, and delivered once" do
    for answers <- [[:away, :away, :away], [502, 503, 504], [429, :away, 503, 502, 429]] do
      user = person!()
      device = phone!(user)
      relay_answers!(answers)
      log = capture_log(fn -> send_and_settle!(user) end)
      tries = requests()
      assert length(tries) == length(answers) + 1, inspect(answers)
      # The same notification every time.
      assert [{_auth, [%{"token" => token}]}] = Enum.uniq(tries)
      assert token == device.token
      refute log =~ "given up"
    end
  end

  test "the waits outlast a relay that is away for 40 seconds, and end within three minutes" do
    Application.delete_env(:platform, :push_relay_retry_schedule_ms)
    assert RelayRetry.schedule_ms() == [2_000, 5_000, 15_000, 30_000, 60_000]
    longest = for ms <- RelayRetry.schedule_ms(), do: div(ms * 13, 10)
    assert Enum.sum(Enum.take(RelayRetry.schedule_ms(), 4)) > 40_000
    assert Enum.sum(longest) < 180_000
  end

  test "each wait is up to 30 percent longer, at random" do
    waits!([1_000, 60_000])

    for {ms, tries} <- [{1_000, 1}, {60_000, 2}] do
      waits = for _ <- 1..500, do: RelayRetry.wait_ms(tries)
      assert Enum.min(waits) >= ms
      assert Enum.max(waits) <= div(ms * 13, 10)
      # They use the room: 500 draws all in its lower half would be no chance.
      assert Enum.max(waits) > div(ms * 115, 100)
      assert length(Enum.uniq(waits)) > 100
    end

    assert RelayRetry.wait_ms(3) == nil
  end

  test "never tried again: 401, another address, 422, and anything else" do
    for answer <- [
          401,
          {409, %{"error" => "host_mismatch"}},
          {422, %{"error" => "invalid_field"}},
          400,
          404,
          500,
          302
        ] do
      user = person!()
      phone!(user)
      relay_answers!([answer])

      capture_log(fn ->
        send!(user)
        assert RelayRetry.waiting() == 0
        Process.sleep(60)
      end)

      assert length(requests()) == 1, inspect(answer)
      Relay.forget_refusal()
    end
  end

  test "given up after the last try, with one line that holds nothing of it" do
    waits!([5, 5])
    user = person!()
    device = phone!(user)
    relay_answers!(List.duplicate(503, 9))
    log = capture_log(fn -> send_and_settle!(user) end)
    assert length(requests()) == 3
    assert [_, _] = String.split(log, "given up after 3 tries")
    assert log =~ "relay answered 503"

    for value <- [@credential, device.token, "ZEBRA", "relay.example.test"],
        do: refute(String.contains?(log, value), "the log holds something of the notification")
  end

  test "at most 256 wait: the oldest are dropped, and the log says how many" do
    waits!([60_000])
    user = person!()
    device = phone!(user)
    job = &%{user_id: user.id, platform: :ios, pairs: [{device, %{"n" => &1}}], tries: 1}
    for n <- 1..300, do: RelayRetry.later(job.(n))
    assert RelayRetry.waiting() == RelayRetry.max_waiting()
    assert RelayRetry.max_waiting() == 256

    %{waiting: waiting} = :sys.get_state(RelayRetry)
    left = for {_n, {%{pairs: [{_device, %{"n" => n}}]}, _timer}} <- waiting, do: n
    assert Enum.sort(left) == Enum.to_list(45..300)

    log =
      capture_log(fn ->
        send(RelayRetry, :count_dropped)
        RelayRetry.waiting()
      end)

    assert log =~ "44 notifications dropped"
  end

  test "gone in the meantime: a signed-out phone, and one with a new token, get nothing" do
    waits!([150])
    user = person!()
    [stays, signed_out, renewed] = for _ <- 1..3, do: phone!(user)
    relay_answers!([503])
    send!(user)
    assert [{_, all}] = requests()
    assert length(all) == 3

    Repo.delete!(signed_out)
    Repo.update!(Ecto.Changeset.change(renewed, token: Base.encode16("a new token")))
    settled!()
    assert [{_, [%{"token" => token}]}] = requests()
    assert token == stays.token

    # Nobody left: no request at all.
    relay_answers!([503])
    send!(user)
    Repo.delete_all(Platform.Mobile.ApnsDevice)
    settled!()
    assert [_first] = requests()
  end

  test "a later try uses the credential held by then" do
    waits!([150])
    user = person!()
    phone!(user)
    relay_answers!([503])
    send!(user)
    relay!("made-up-new-credential-0123456789")
    settled!()

    assert ["Bearer " <> @credential, "Bearer made-up-new-credential-0123456789"] =
             for({auth, _} <- requests(), do: auth)
  end

  test "refused for an address from before the address changed: dropped, and nobody is told" do
    user = person!()
    phone!(user)
    old = notification(%{install_host: "old.example"})
    relay_answers!([{409, %{"error" => "host_mismatch"}}])
    log = capture_log(fn -> Relay.deliver_to_user(user.id, old, :ios) end)
    assert length(requests()) == 1
    assert Relay.refusal() == nil
    refute log =~ "refused this server"

    # Control: with its present address it counts.
    relay_answers!([{409, %{"error" => "host_mismatch"}}])
    assert capture_log(fn -> send!(user) end) =~ "refused this server"
    assert Relay.refusal() == :address
  end

  test "the last refusal is remembered, said once, and forgotten with the next success" do
    user = person!()
    phone!(user)
    relay_answers!([401, 401, :away])

    log = capture_log(fn -> for _ <- 1..2, do: send!(user) end)
    assert [_, _] = String.split(log, "refused this server: credential not valid")
    assert Relay.refusal() == :credential
    # Away for a moment says nothing about it, the delivery that follows does.
    send!(user)
    assert Relay.refusal() == :credential
    settled!()
    assert Relay.refusal() == nil
  end

  test "neither the sender nor web push waits for the relay" do
    Application.put_env(:platform, :push_relay_in_caller, false)
    user = person!()
    phone!(user)
    test = self()

    Req.Test.stub(Platform.Push.Relay, fn conn ->
      send(test, {:relay_has_it, self()})

      receive do
        :go -> answer(conn, @sent)
      end
    end)

    assert Push.send_to_user(user.id, notification()) == :ok
    assert_receive {:relay_has_it, relay}, 5_000
    refute relay == test
    ref = Process.monitor(relay)
    send(relay, :go)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end
end
