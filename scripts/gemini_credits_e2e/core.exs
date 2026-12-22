# Core's side of scripts/gemini-credits-e2e.sh (core task 01a29ad3), and its
# driver: the dev server, a person, a Gemini agent on credits, and what the
# person reads in each case. Prints `E2E ` lines; exits non-zero on a failure.
if Mix.env() != :dev, do: raise("dev only")

import Ecto.Query
alias Platform.AgentHost.Reconciler
alias Platform.Agents.NativeAgents
alias Platform.Chat
alias Platform.Chat.{Message, ReplyFailure}
alias Platform.Hosting.GatewayRoute
alias Platform.Repo

config = Application.get_env(:platform, PlatformWeb.Endpoint)

Application.put_env(
  :platform,
  PlatformWeb.Endpoint,
  Keyword.merge(config, server: true, watchers: [], code_reloader: false)
)

{:ok, _} = Application.ensure_all_started(:platform)

say = fn line -> IO.puts("E2E " <> line) end
Process.put(:failed, 0)

check = fn what, ok?, seen ->
  unless ok?, do: Process.put(:failed, Process.get(:failed) + 1)
  say.("#{if ok?, do: "ok   ", else: "FAIL "} #{what}#{unless ok?, do: ": " <> inspect(seen)}")
end

wait = fn wait, what, fun, ms ->
  case fun.() do
    x when x in [nil, false, []] and ms <= 0 ->
      say.("FAIL  timed out waiting for #{what}")
      System.halt(1)

    x when x in [nil, false, []] ->
      Process.sleep(200)
      wait.(wait, what, fun, ms - 200)

    x ->
      x
  end
end

wait.(wait, "Burrow Cloud", fn -> File.exists?("/rig/cloud.up") end, 1_800_000)

cloud = fn path -> Req.post!("http://cloud:4999" <> path).body end
fake = fn json -> 200 = Req.post!("http://cloud:4123/dev/fake-gemini/_set", json: json).status end
fake_get = fn path -> Req.get!("http://cloud:4123/dev/fake-gemini" <> path).body end

# ── The link: the real route store, holding the real gateway token ─────────
token = File.read!("/rig/secret.gateway-token")

{:ok, {:stored, _}} =
  GatewayRoute.apply_link(%{
    agent_credits: true,
    gateway: %{base_url: "http://cloud:4123/api/gateway/v1", token: token}
  })

Application.put_env(:platform, :burrow_cloud_link, url: "http://cloud:4123", token: "blt_unused")
true = Platform.Hosting.AgentUsage.metered_available?()

# The real limit on notices: every refused DM below must still get its line.
300_000 = ReplyFailure.dedupe_window_ms()

Req.get!("http://localhost:4000/dev/login?as=e2e", redirect: false)
person = Repo.get_by!(Platform.Accounts.User, email: "e2e@localhost")

# ── The agent host: this process, saying what a full_machine host says ────
driver = self()

host =
  spawn(fn ->
    hello = %{"profile" => "full_machine", "features" => ["claude_login", "gemini_wire"]}
    :ok = Reconciler.host_joined(self(), hello)
    :ok = Reconciler.inventory(self(), %{"profile" => "full_machine", "agents" => []})
    send(driver, :host_up)

    loop = fn loop ->
      receive do
        {:agent_host_push, "agent.start", payload} ->
          key = payload["env"]["OPENAI_COMPATIBLE_API_KEY"]
          File.write!("/rig/secret.relay-key-#{payload["endpoint"]["model"]}", key)
          File.write!("/rig/secret.runtime-token-#{payload["endpoint"]["model"]}", payload["runtime_token"])
          File.write!("/rig/start.tmp", Jason.encode!(payload))
          File.rename!("/rig/start.tmp", "/rig/start.json")

          Reconciler.agent_state(self(), %{
            "agent_id" => payload["agent_id"],
            "state" => "running",
            "detail" => nil
          })

        _ ->
          :ok
      end

      loop.(loop)
    end

    loop.(loop)
  end)

receive do: (:host_up -> :ok)
true = Process.alive?(host)

counts = %{prompt_tokens: 1000, cached_tokens: 200, candidates_tokens: 100, thoughts_tokens: 38}
# 800 x 2 + 200 x 0.1 + 138 x 10 = 3_000 micros at cloud.exs's made-up prices.
charge = -30

for model <- String.split(System.fetch_env!("E2E_MODELS")) do
  say.("== #{model}")
  Req.post!("http://cloud:4123/dev/fake-gemini/_reset")
  cloud.("/key/good")

  {:ok, agent, _} =
    NativeAgents.create(person.id, %{name: "Gem #{model}", usage: :metered, model: model},
      actor: person.id,
      path: "control_center"
    )

  {:ok, space} = Chat.find_or_create_dm(person.id, "agent", agent.id)
  me = Enum.find(Chat.list_participants(space.id), &(&1.participant_id == person.id))
  :ok = Platform.AgentHost.start_agent(agent)
  wait.(wait, "the agent to connect", fn -> ReplyFailure.runtime_alive?(agent) end, 90_000)

  # Everything posted after the person's message, as {who, text}.
  posted = fn since ->
    for m <-
          Repo.all(
            from(m in Message,
              where: m.space_id == ^space.id and m.id > ^since,
              order_by: m.id
            )
          ) do
      {if(ReplyFailure.notice?(m),
         do: :system,
         else: if(m.author_agent_id == agent.id, do: :agent, else: :other)), m.content}
    end
  end

  tools = fn ->
    Repo.all(
      from(t in Platform.Federation.ToolCallRecord,
        where: t.agent_id == ^agent.id,
        order_by: t.id,
        select: {t.tool, t.status}
      )
    )
  end

  books = fn -> cloud.("/books") end

  # Say `text`, wait for something to be posted, then long enough for the
  # engine's own first two retries (2 s and 4 s) to show up if there were any.
  turn = fn text ->
    before = %{calls: fake_get.("/_calls")["calls"], lines: length(books.()["lines"])}

    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: me.id,
        content_type: "text",
        content: text
      })

    wait.(wait, "an answer to #{inspect(text)}", fn -> posted.(message.id) end, 90_000)
    Process.sleep(8_000)
    b = books.()

    %{
      posted: posted.(message.id),
      google: fake_get.("/_calls")["calls"] - before.calls,
      lines: b["lines"] |> Enum.drop(before.lines),
      holds: b["holds"],
      disabled: b["disabled"]
    }
  end

  show = fn name, t ->
    say.("#{name}: provider requests #{t.google}, ledger lines #{length(t.lines)}, open holds #{t.holds}")
    for {who, text} <- t.posted, do: say.("      #{who}: #{inspect(text)}")
  end

  unbilled = fn name, t, requests ->
    show.(name, t)
    check.("#{name}: #{requests} provider request(s), nothing billed", {t.google, t.lines} == {requests, []}, t)
    check.("#{name}: no hold left open", t.holds == 0, t.holds)
    check.("#{name}: one system line, nothing from the agent", match?([{:system, _}], t.posted), t.posted)
  end

  billed = fn name, t, requests, text ->
    show.(name, t)
    check.("#{name}: one ledger line per request", {t.google, length(t.lines)} == {requests, requests}, t)

    check.(
      "#{name}: each line is the hand-computed charge, names the agent, and no two share a request",
      Enum.all?(t.lines, &(&1["delta"] == charge and &1["agent_ref"] == agent.id and &1["note"] == nil)) and
        length(Enum.uniq_by(t.lines, & &1["request_id"])) == length(t.lines),
      t.lines
    )

    check.("#{name}: no hold left open, no model disabled", {t.holds, t.disabled} == {0, []}, t)
    check.("#{name}: the agent answers once", t.posted == [{:agent, text}], t.posted)
  end

  if books.()["lines"] == [] do
    unbilled.("no credits", turn.("are you there?"), 0)
    cloud.("/grant/40000")
  end

  # A deferred Burrow tool: found with tool_search, then called for real.
  fake.(
    Map.merge(counts, %{
      answer: "function_call",
      text: "You are in one space.",
      function_calls: [
        %{name: "tool_search", args: %{query: "list the spaces I am in"}},
        %{name: "mcp__burrow__space_list", args: %{}}
      ]
    })
  )

  t = turn.("Which spaces are you in?")
  billed.("tool turn", t, 3, "You are in one space.")
  check.("tool turn: core ran the Burrow tool for this agent", {"space_list", "ok"} in tools.(), tools.())
  last = fake_get.("/_last_request")

  check.(
    "tool turn: both calls went back with their thought signatures",
    last["thought_signatures"] == 2,
    last["thought_signatures"]
  )

  check.(
    "tool turn: tool_search loaded the tool; what reached Google",
    "mcp__burrow__space_list" in last["function_names"],
    last["function_names"]
  )

  say.("      declared at the end: #{Enum.join(last["function_names"], " ")}")
  say.("      sent to Google: keys #{inspect(last["keys"])} #{inspect(last["generation_config"])}")

  # The same conversation: the earlier calls go through the gateway's
  # allow-list again.
  fake.(%{answer: "text", text: "Still one."})
  billed.("second turn", turn.("And now?"), 1, "Still one.")
  last = fake_get.("/_last_request")

  check.(
    "second turn: the earlier calls and signatures are in it",
    last["thought_signatures"] >= 2,
    last["thought_signatures"]
  )

  fake.(%{answer: "429"})
  unbilled.("provider 429", turn.("one"), 3)
  fake.(%{answer: "503"})
  unbilled.("provider 503", turn.("two"), 3)

  fake.(%{answer: "text"})
  cloud.("/key/bad")
  unbilled.("bad key", turn.("three"), 1)
  cloud.("/key/good")

  fake.(%{answer: "text", text: "Back again."})
  billed.("after the failures", turn.("four"), 1, "Back again.")

  # Three messages at once, while the provider is down: the bridge runs one
  # turn after the other, and each message gets its own line.
  fake.(%{answer: "503"})
  before = fake_get.("/_calls")["calls"]

  sent =
    for text <- ["five", "six", "seven"] do
      {:ok, m} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: me.id,
          content_type: "text",
          content: text
        })

      m.id
    end

  told = fn ->
    Repo.all(from(m in Message, where: m.space_id == ^space.id and m.id > ^hd(sent), order_by: m.id))
    |> Enum.filter(&ReplyFailure.notice?/1)
    |> Enum.map(& &1.metadata["message_id"])
  end

  wait.(wait, "a line for each of three", fn -> length(told.()) >= 3 end, 60_000)
  Process.sleep(8_000)
  check.("three at once: one line under each, in order", told.() == sent, {told.(), sent})
  calls = fake_get.("/_calls")["calls"] - before
  check.("three at once: 3 provider requests each", calls == 9, calls)
  check.("three at once: nothing from the agent", not Enum.any?(posted.(hd(sent)), &match?({:agent, _}, &1)), posted.(hd(sent)))
  check.("three at once: no hold left open", books.()["holds"] == 0, books.()["holds"])

  # Streams that end with no finish reason. Google bills what such a call
  # reported, and the engine asks again: 4 times for each step of a turn, by its
  # own default (retry.maxRetries 3). The usage differs per call here, so a line
  # that charged the hold, or another call's usage, cannot pass.
  cut_turn = fn name, text, plan, want ->
    before = %{calls: fake_get.("/_calls")["calls"], lines: length(books.()["lines"])}
    fake.(Map.put(hd(plan), :delay_ms, 1_500))

    {:ok, m} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: me.id,
        content_type: "text",
        content: text
      })

    held =
      for {next, n} <- Enum.with_index(tl(plan) ++ [nil], 1) do
        wait.(wait, "request #{n} of #{name}", fn -> fake_get.("/_calls")["calls"] == before.calls + n end, 60_000)
        # The hold is open while the provider takes its time.
        held = books.()["held"]
        if next, do: fake.(next)
        held
      end

    wait.(wait, "the end of #{name}", fn -> posted.(m.id) end, 60_000)
    Process.sleep(12_000)
    after_ = books.()
    lines = Enum.drop(after_["lines"], before.lines)
    deltas = Enum.map(lines, & &1["delta"])
    say.("#{name}: provider requests #{length(plan)}, charged #{inspect(deltas)}, held meanwhile #{inspect(held)}")
    check.("#{name}: no more requests than that", fake_get.("/_calls")["calls"] == before.calls + length(plan), fake_get.("/_calls"))
    check.("#{name}: each line is the charge for the usage THAT call reported", deltas == want, deltas)
    check.("#{name}: and far from the amount held for it", Enum.zip(held, want) |> Enum.all?(fn {h, w} -> is_integer(h) and h > 10 * -w end), {held, want})
    check.("#{name}: no hold left open, no model disabled", {after_["holds"], after_["disabled"]} == {0, []}, after_["holds"])
    check.("#{name}: the bridge says so, once", posted.(m.id) == [{:agent, "I can't reach my model right now."}], posted.(m.id))
    fake.(%{delay_ms: 0})
  end

  # (prompt - 200) x 2 + 200 x 0.1 + (50 + 38) x 10 micros: a cut stream has
  # reported half of its 100 answer tokens, and its thinking.
  cut = fn prompt -> Map.merge(counts, %{answer: "cut", prompt_tokens: prompt}) end
  cut_turn.("cut streams", "eight", Enum.map([1000, 2000, 3000, 4000], cut), [-25, -45, -65, -85])

  # A tool call that worked starts the engine's count again.
  tool = Map.merge(counts, %{answer: "function_call", function_calls: [%{name: "tool_search", args: %{query: "spaces"}}]})
  cut_turn.("cut after a tool call", "nine", [tool | Enum.map([1000, 2000, 3000, 4000], cut)], [charge, -25, -45, -65, -85])

  :ok = Platform.AgentHost.stop_agent(agent)
end

failed = Process.get(:failed)
say.(if failed == 0, do: "DONE every check passed", else: "FAILED #{failed} check(s)")
System.halt(if failed == 0, do: 0, else: 1)
