# The core side of scripts/credits-refusal-lines-e2e.sh (task 01a29c15): starts
# core's dev server, a stub Burrow Cloud and stand-in engines, all on 127.0.0.1,
# and drives ONE pass, named in E2E_PASS. Lines starting `E2E ` are the result;
# everything else is core's own log. Exits non-zero when a check failed.
#
# It runs against an older core as the control: a core without the Gemini route
# (task 01a29ad3) is driven on the other two only.
if Mix.env() != :dev, do: raise("dev only")

defmodule Rig.Cloud do
  @moduledoc "Burrow Cloud's usage gateway: counts calls, answers what `set/1` says."
  @behaviour Plug
  import Plug.Conn

  @port 4999
  def base_url, do: "http://127.0.0.1:#{@port}/api/gateway/v1"

  def start do
    {:ok, _} = Agent.start_link(fn -> %{mode: :answer, calls: %{}} end, name: __MODULE__)
    {:ok, _} = Bandit.start_link(plug: __MODULE__, ip: {127, 0, 0, 1}, port: @port)
    :ok
  end

  @doc "`:answer`, `{:refuse, status, code, extra}` or `{:raw, status, body}`."
  def set(mode), do: Agent.update(__MODULE__, &%{&1 | mode: mode})
  def calls(agent_id), do: Agent.get(__MODULE__, &Map.get(&1.calls, agent_id, 0))

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", path_info: path} = conn, _opts) do
    case List.last(path) do
      "models" -> json(conn, 200, %{default_model: "stub-claude", models: models()})
      "balance" -> json(conn, 200, %{used_pct: 100, monthly_limit_millicredits: 50_000})
      "usage" -> json(conn, 200, %{by_agent: []})
      _ -> json(conn, 404, %{})
    end
  end

  def call(conn, _opts) do
    {:ok, _body, conn} = read_body(conn, length: 40_000_000)
    [agent_id] = get_req_header(conn, "x-burrow-agent-ref")

    mode =
      Agent.get_and_update(__MODULE__, fn state ->
        {state.mode, update_in(state.calls, &Map.update(&1, agent_id, 1, fn n -> n + 1 end))}
      end)

    case mode do
      {:refuse, status, code, extra} -> json(conn, status, %{error: Map.put(extra, :code, code)})
      {:raw, status, body} -> json(conn, status, body)
      :answer -> answer(conn, List.last(conn.path_info))
    end
  end

  defp answer(conn, "messages") do
    json(conn, 200, %{
      type: "message",
      content: [%{type: "text", text: "On it."}],
      usage: %{input_tokens: 10, output_tokens: 2}
    })
  end

  defp answer(conn, "responses") do
    json(conn, 200, %{
      object: "response",
      output: [%{type: "message", content: [%{type: "output_text", text: "On it."}]}],
      usage: %{input_tokens: 10, output_tokens: 2}
    })
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end

  # `<model>:streamGenerateContent`
  defp answer(conn, _model_action) do
    chunk = %{
      candidates: [%{content: %{role: "model", parts: [%{text: "On it."}]}, finishReason: "STOP"}],
      usageMetadata: %{promptTokenCount: 10, candidatesTokenCount: 2}
    }

    conn
    |> put_resp_content_type("text/event-stream")
    |> send_resp(200, "data: #{Jason.encode!(chunk)}\n\n")
  end

  # Made-up models and prices.
  defp models do
    for {provider, label, wire, model} <- [
          {"anthropic", "Anthropic", "anthropic_messages", "stub-claude"},
          {"openai", "OpenAI", "openai_responses", "stub-gpt"},
          {"google", "Google", "gemini_generate_content", "stub-gemini"}
        ] do
      %{
        provider: provider,
        provider_label: label,
        wire: wire,
        model: model,
        label: model,
        good_for: "Tests",
        is_default: model == "stub-claude",
        price_per_million_micros: %{input_token: "1000000", output_token: "1000000"}
      }
    end
  end
end

defmodule Rig.Engine do
  @moduledoc """
  A stand-in for an agent's runtime and its engine. It is online in
  RuntimePresence, receives core's real attention broadcast, renders the
  `<channel>` tag from that payload the way burrow-cli's bridge does
  (`renderAttention` / `renderBatch` in src/codex/bridge.ts), and calls core's
  relay over HTTP on its route, with the whole conversation in every request.
  """
  use GenServer

  alias Platform.Chat
  alias Platform.Federation.{AttentionDispatch, RuntimePresence}

  # The bridge's META_KEYS, in its order.
  @meta ~w(space_id message_id task_id task_status reason author author_id
           responsibility_key feature trigger_kind plan_id stage_id project_id)

  def start(agent, runtime_id, route, key) do
    state = %{
      agent: agent,
      runtime_id: runtime_id,
      route: route,
      key: key,
      mode: :auto,
      repeat: {1, 1},
      reply: :post,
      turns: [],
      held: [],
      seen: [],
      done: MapSet.new(),
      answers: []
    }

    {:ok, pid} = GenServer.start_link(__MODULE__, state)
    pid
  end

  @doc "`mode:` :auto, :hold (busy in a turn) or :silent; `repeat:` {calls, at once}; `reply:` :post or :react."
  def set(pid, opts), do: GenServer.call(pid, {:set, Map.new(opts)}, 120_000)
  def info(pid), do: GenServer.call(pid, :info, 120_000)

  @doc "End the turn: everything held goes out as ONE request with one tag each."
  def release(pid), do: GenServer.call(pid, :release, 120_000)

  @doc "The agent's own work: a turn with no channel tag of its own."
  def own_work(pid), do: GenServer.call(pid, :own_work, 120_000)

  @impl true
  def init(state) do
    :ok = PlatformWeb.Endpoint.subscribe(AttentionDispatch.topic(state.runtime_id))
    RuntimePresence.track(state.runtime_id)
    :timer.send_interval(10_000, :heartbeat)
    {:ok, state}
  end

  @impl true
  def handle_info(:heartbeat, state) do
    RuntimePresence.touch(state.runtime_id)
    {:noreply, state}
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: "attention", payload: payload}, state) do
    # What the runtime socket would have carried.
    payload = payload |> Map.take([:signal, :message]) |> Jason.encode!() |> Jason.decode!()
    state = %{state | seen: state.seen ++ [payload["signal"]]}

    case state.mode do
      :auto -> {:noreply, turn(state, [payload])}
      :hold -> {:noreply, %{state | held: state.held ++ [payload]}}
      :silent -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:set, opts}, _from, state), do: {:reply, :ok, Map.merge(state, opts)}

  def handle_call(:info, _from, state) do
    {:reply,
     %{
       seen: Enum.map(state.seen, & &1["message_id"]),
       reasons: Map.new(state.seen, &{&1["message_id"], &1["reason"]}),
       held: Enum.map(state.held, & &1["signal"]["message_id"]),
       done: state.done,
       answers: state.answers
     }, state}
  end

  def handle_call(:release, _from, state),
    do: {:reply, :ok, turn(%{state | held: [], mode: :auto}, state.held)}

  def handle_call(:own_work, _from, state) do
    state = request(%{state | turns: state.turns ++ ["Tidy up your notes."]})
    {:reply, Enum.flat_map(state.turns, &tag_ids/1), state}
  end

  defp turn(state, payloads) do
    # A real engine takes longer than this to turn a message into a request.
    Process.sleep(100)
    ids = Enum.map(payloads, & &1["signal"]["message_id"])

    header =
      if length(payloads) > 1,
        do: ["#{length(payloads)} messages arrived in this space while your previous turn was running."],
        else: []

    text = Enum.join(header ++ Enum.map(payloads, &render/1), "\n\n")
    state = request(%{state | turns: state.turns ++ [text]})
    if List.last(state.answers) == :answered, do: Enum.each(payloads, &answer(state, &1))
    %{state | done: MapSet.union(state.done, MapSet.new(ids))}
  end

  defp render(%{"signal" => signal, "message" => message}) do
    attrs =
      for key <- @meta,
          value = if(key in ["author", "author_id"], do: message[key], else: signal[key]),
          is_binary(value) and value != "",
          do: ~s( #{key}="#{escape(value)}")

    ~s(<channel source="burrow"#{attrs}>\n#{message["content"]}\n</channel>)
  end

  defp escape(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp tag_ids(text),
    do: ~r/<channel [^>]*message_id="([^"]+)"/ |> Regex.scan(text) |> Enum.map(&List.last/1)

  defp request(state) do
    {total, at_once} = state.repeat

    answers =
      1..total
      |> Task.async_stream(fn _ -> post(state) end, max_concurrency: at_once, timeout: 60_000)
      |> Enum.map(fn {:ok, answer} -> answer end)

    %{state | answers: state.answers ++ answers}
  end

  defp post(%{route: :claude} = state) do
    messages = for text <- state.turns, do: %{role: "user", content: [%{type: "text", text: text}]}
    body = %{model: "x", max_tokens: 1024, stream: true, messages: messages}

    case send_to("/v1/messages", [{"x-api-key", state.key}], body) do
      %{status: 200} -> :answered
      %{status: status, body: body} -> {status, Jason.decode!(body)["error"]["type"]}
    end
  end

  defp post(%{route: :codex} = state) do
    input =
      for text <- state.turns,
          do: %{type: "message", role: "user", content: [%{type: "input_text", text: text}]}

    headers = [{"authorization", "Bearer " <> state.key}]

    case send_to("/openai/v1/responses", headers, %{model: "x", stream: true, input: input}) do
      %{status: 200, body: "event: response.created\n" <> _ = sse} ->
        if sse =~ ~s("output":[]) and sse =~ "event: response.completed\n",
          do: {200, "empty turn"},
          else: {200, "unexpected stream"}

      %{status: 200} ->
        :answered

      %{status: status, body: body} ->
        {status, Jason.decode!(body)["error"]["code"]}
    end
  end

  defp post(%{route: :gemini} = state) do
    contents = for text <- state.turns, do: %{role: "user", parts: [%{text: text}]}
    headers = [{"authorization", "Bearer " <> state.key}]
    path = "/google/v1beta/models/stub-gemini:streamGenerateContent?alt=sse"

    case send_to(path, headers, %{contents: contents}) do
      %{status: 200, body: "data: " <> json} ->
        [%{"content" => %{"parts" => parts}, "finishReason" => "STOP"}] =
          Jason.decode!(json)["candidates"]

        if parts == [%{"text" => ""}], do: {200, "empty turn"}, else: :answered

      %{status: status, body: body} ->
        {status, Jason.decode!(body)["error"]["code"]}
    end
  end

  defp send_to(path, headers, body) do
    Req.post!("http://127.0.0.1:4000/api/agents/llm" <> path,
      headers: [{"content-type", "application/json"} | headers],
      body: Jason.encode!(body),
      decode_body: false,
      retry: false,
      receive_timeout: 60_000
    )
  end

  # The gateway answered, so the agent does what its instructions say.
  defp answer(state, %{"signal" => signal}) do
    me = Chat.get_agent_participant(signal["space_id"], state.agent.id)

    case state.reply do
      :post ->
        {:ok, _} =
          Chat.post_message(%{
            space_id: signal["space_id"],
            participant_id: me.id,
            content_type: "text",
            content: "On it."
          })

      :react ->
        {:ok, _} =
          Chat.add_reaction(%{
            message_id: signal["message_id"],
            participant_id: me.id,
            emoji: "👍"
          })
    end
  end
end

defmodule Rig do
  @moduledoc "People, agents, posts, and what each message got."
  import Ecto.Query

  alias Platform.Agents.NativeAgents
  alias Platform.Chat
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}
  alias Platform.Chat.ReplyFailure.Watchdog
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Hosting.GatewayRoute
  alias Platform.Repo

  @token "bgw_stub_" <> String.duplicate("0", 32)

  def say(line \\ ""), do: IO.puts("E2E " <> line)

  def check(what, ok?, seen \\ nil) do
    Process.put(:checks, Process.get(:checks, 0) + 1)
    unless ok?, do: Process.put(:failed, Process.get(:failed, 0) + 1)
    say("  #{if ok?, do: "ok  ", else: "FAIL"} #{what}#{unless ok?, do: "; got " <> inspect(seen)}")
  end

  def link(overrides \\ %{}) do
    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(
        Map.merge(
          %{agent_credits: true, gateway: %{base_url: Rig.Cloud.base_url(), token: @token}},
          overrides
        )
      )

    :ok
  end

  def person(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      email: "rig-#{System.os_time()}-#{n}@example.com",
      name: name,
      oidc_sub: "rig-#{System.os_time()}-#{n}"
    })
  end

  @models %{claude: "stub-claude", codex: "stub-gpt", gemini: "stub-gemini"}

  @doc "`{name, route}` for every route the core under test has."
  def routes do
    gemini? = function_exported?(Platform.Hosting.AgentUsage, :gemini_wire?, 1)
    [{"Ada", :claude}, {"Cody", :codex}] ++ if(gemini?, do: [{"Gem", :gemini}], else: [])
  end

  # A Gemini agent can be created only while an agent host that runs Google's
  # wire is connected. It is gone again before any call is made: the relay must
  # not need it, and the watchdog would wait for its answers.
  defp with_agent_host(:gemini, fun) do
    rig = self()

    host =
      spawn(fn ->
        hello = %{"profile" => "full_machine", "features" => ["claude_login", "gemini_wire"]}
        :ok = Platform.AgentHost.Reconciler.host_joined(self(), hello)
        send(rig, {:host_up, self()})
        Process.sleep(:infinity)
      end)

    receive do: ({:host_up, ^host} -> :ok)
    result = fun.()
    Process.exit(host, :kill)
    wait("the agent host to go", fn -> not Platform.AgentHost.connected?() end)
    result
  end

  defp with_agent_host(_route, fun), do: fun.()

  @doc "A metered agent on `route`, online through its stand-in engine."
  def agent(owner, name, route) do
    model = Map.fetch!(@models, route)

    # Slugs are unique across the passes' one database; the name is what people read.
    unique = "#{name} #{System.os_time(:millisecond)}#{System.unique_integer([:positive])}"

    {:ok, agent, runtime} =
      with_agent_host(route, fn ->
        NativeAgents.create(owner.id, %{name: unique, usage: :metered, model: model})
      end)

    agent = agent |> Platform.Agents.Agent.changeset(%{name: name}) |> Repo.update!()
    {:ok, key, agent} = RelayKey.mint(agent)
    engine = Rig.Engine.start(agent, runtime.runtime_id, route, key)
    %{id: agent.id, name: name, slug: agent.slug, row: agent, route: route, engine: engine}
  end

  def channel(name, people, agents) do
    {:ok, space} =
      Chat.create_space(%{
        name: name,
        slug: "rig-#{System.unique_integer([:positive])}-#{System.os_time()}",
        kind: "channel"
      })

    for person <- people do
      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: person.id,
          display_name: person.name,
          joined_at: DateTime.utc_now()
        })
    end

    for agent <- agents do
      {:ok, _} = Chat.ensure_space_agent(space.id, agent.id, role: "member")
      {:ok, _} = Chat.add_agent_participant(space.id, agent.row, display_name: agent.name)
    end

    space
  end

  def dm(person, agent, text) do
    {:ok, space, message} = Chat.post_to_agent_dm(person.id, agent.id, text)
    drain()
    {space, message}
  end

  def post(space, author, text) do
    participant =
      Enum.find(Chat.list_participants(space.id), &(&1.participant_id == author.id)) ||
        raise("#{author.name} is not in the space")

    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: text
      })

    drain()
    message
  end

  # The router has decided about everything posted so far.
  def drain, do: :ok = GenServer.call(AttentionRouter, :__drain__, 60_000)

  def wait(what, fun, ms \\ 60_000) do
    cond do
      fun.() ->
        :ok

      ms <= 0 ->
        say("  FAIL timed out waiting for #{what}")
        System.halt(1)

      true ->
        Process.sleep(100)
        wait(what, fun, ms - 100)
    end
  end

  @doc "Wait until the engine has had the answer to its calls for `message`."
  def handled(agent, message) do
    wait("#{agent.name}'s call for #{message.id}", fn ->
      MapSet.member?(Rig.Engine.info(agent.engine).done, message.id)
    end)
  end

  def held(agent, message) do
    wait("#{agent.name} to hold #{message.id}", fn ->
      message.id in Rig.Engine.info(agent.engine).held
    end)
  end

  @doc "Every message in `space`, oldest first."
  def messages(space),
    do: Repo.all(from(m in Message, where: m.space_id == ^space.id, order_by: m.id))

  def lines(space), do: space |> messages() |> Enum.filter(&ReplyFailure.notice?/1)

  @doc "`{message id, text}` of each line, in the order of the messages."
  def told(space),
    do: space |> lines() |> Enum.map(&{&1.metadata["message_id"], &1.content}) |> Enum.sort()

  def show(title, space) do
    names = Map.new(Chat.list_participants(space.id), &{&1.id, &1.display_name})
    say("  #{title}")
    all = messages(space)

    for message <- all, not ReplyFailure.notice?(message), message.content_type == "text" do
      say("    #{message.id}  #{names[message.participant_id]}: #{message.content}")

      for line <- all,
          ReplyFailure.notice?(line),
          line.metadata["message_id"] == message.id do
        say("      line #{line.id} (message_id #{line.metadata["message_id"]})")
        for text <- String.split(line.content, "\n"), do: say("        | #{text}")
      end
    end
  end

  def watched(agents) do
    ids = Enum.map(agents, & &1.id)
    Enum.filter(Watchdog.watches(), &(&1.agent_id in ids))
  end

  # ── The passes ─────────────────────────────────────────────────────────

  # Typed out here, never taken from the code under test.
  def headline(name), do: "#{name} couldn't reply to this message.\n"
  def out_of_credits(name),
    do: headline(name) <> "#{name} can't reply: this install has no agent credits left. Ask an admin."

  @refused {:refuse, 402, "out_of_credits", %{}}

  def pass("1") do
    say("Case 1. Two DMs from one person, back to back, each refused: a line under each,")
    say("        on every route, for every code.")

    causes = [
      {"out_of_credits", @refused, 402,
       &"#{&1} can't reply: this install has no agent credits left. Ask an admin."},
      {"monthly_cap_reached", {:refuse, 402, "monthly_cap_reached", %{mode: "prepaid"}}, 402,
       &"#{&1} can't reply: this install reached its monthly limit. Ask an admin to raise it."},
      {"price_not_configured", {:refuse, 404, "price_not_configured", %{}}, 404,
       &"#{&1} can't reply: its model isn't available right now."},
      {"gateway_provider_unavailable", {:refuse, 503, "gateway_provider_unavailable", %{}}, 503,
       &"#{&1} can't reply right now: the model service is down."},
      {"agent_paused", :paused, 403,
       &"#{&1} is paused for spending too fast. Ask an admin to resume it."},
      {"agent_usage_off", :suspended, 403,
       fn _ -> "Agent usage is off for this install. Ask an admin." end}
    ]

    for {{cause, how, status, line}, n} <- Enum.with_index(causes, 1) do
      say()
      say("-- #{cause}")
      link()
      person = person("Pat")
      agents = for {name, route} <- routes(), do: agent(person, "#{name} #{n}", route)

      case how do
        :paused ->
          Rig.Cloud.set(:answer)
          for a <- agents, do: {:ok, _} = Platform.Hosting.AgentGuard.trip(a.row, "spend")

        :suspended ->
          Rig.Cloud.set(:answer)
          link(%{ai_usage_suspended: true})

        mode ->
          Rig.Cloud.set(mode)
      end

      for agent <- agents do
        {space, first} = dm(person, agent, "first question")
        handled(agent, first)
        {_, second} = dm(person, agent, "second question")
        handled(agent, second)
        show("DM with #{agent.name} (#{agent.route})", space)

        expected = headline(agent.name) <> line.(agent.name)
        want = [{first.id, expected}, {second.id, expected}]
        check("exactly one line under each message, with today's words", told(space) == want, told(space))

        answers = Rig.Engine.info(agent.engine).answers

        if agent.route in [:codex, :gemini] do
          check("#{agent.route} got two HTTP 200 empty turns", answers == [{200, "empty turn"}, {200, "empty turn"}], answers)
        else
          check("Claude got HTTP #{status} twice", match?([{^status, _}, {^status, _}], answers), answers)
        end

        calls = Rig.Cloud.calls(agent.id)
        want = if how in [:paused, :suspended], do: 0, else: 2
        check("gateway calls: #{want}", calls == want, calls)
      end
    end

    link()
  end

  def pass("2") do
    say("Case 2. Two people at once; two messages in one request; the agent's own work.")
    Rig.Cloud.set(@refused)
    {a, b} = {person("Pat"), person("Robin")}
    ada = agent(a, "Ada", :claude)
    cody = agent(a, "Cody", :codex)
    rest = for {name, :gemini} <- routes(), do: agent(a, name, :gemini)

    for agent <- [ada, cody | rest] do
      say()
      say("-- both DM #{agent.name} (#{agent.route}) back to back")
      {space_a, first} = dm(a, agent, "a question from Pat")
      {space_b, second} = dm(b, agent, "a question from Robin")
      for message <- [first, second], do: handled(agent, message)
      show("Pat's DM", space_a)
      show("Robin's DM", space_b)
      check("Pat's DM has its line", told(space_a) == [{first.id, out_of_credits(agent.name)}], told(space_a))
      check("Robin's DM has its line", told(space_b) == [{second.id, out_of_credits(agent.name)}], told(space_b))
    end

    say()
    say("-- both mention Cody in a channel while it is held in a turn: ONE request, two tags")
    space = channel("Rig two tags", [a, b], [cody])
    Rig.Engine.set(cody.engine, mode: :hold)
    first = post(space, a, "@#{cody.slug} can you look at this?")
    second = post(space, b, "@#{cody.slug} and at this?")
    for message <- [first, second], do: held(cody, message)
    before = Rig.Cloud.calls(cody.id)
    :ok = Rig.Engine.release(cody.engine)
    show("the channel", space)
    check("one request for both", Rig.Cloud.calls(cody.id) - before == 1, Rig.Cloud.calls(cody.id) - before)
    want = for m <- [first, second], do: {m.id, out_of_credits("Cody")}
    check("one line under Pat's message and one under Robin's", told(space) == want, told(space))

    for agent <- [ada, cody | rest] do
      say()
      say("-- #{agent.name}'s own work is refused while a new DM from Pat waits")
      Rig.Engine.set(agent.engine, mode: :hold)
      {space, message} = dm(a, agent, "one more thing")
      held(agent, message)
      before = length(lines(space))
      in_body = Rig.Engine.own_work(agent.engine)
      check("the refused request did not carry the waiting DM", message.id not in in_body, in_body)
      check("it added no line", length(lines(space)) == before, told(space))
      :ok = Rig.Engine.release(agent.engine)
      show("Pat's DM", space)
      mine = Enum.filter(told(space), &(elem(&1, 0) == message.id))
      check("the DM's own refused request gave it one line", mine == [{message.id, out_of_credits(agent.name)}], mine)
      check("and no other line was added", length(lines(space)) == before + 1, told(space))
    end
  end

  def pass("3") do
    say("Case 3, part 1. 20 messages nobody addressed to the agent: at most one line. A")
    say("        mention inside the same window (300 s) gets its own.")
    {a, b} = {person("Pat"), person("Robin")}

    for {name, route} <- routes() do
      {agent, space, opener} = held_channel(a, b, name, route)
      ambient = for n <- 1..10, p <- [a, b], do: post(space, p, "chatter #{n} from #{p.name}")
      for message <- ambient, do: handled(agent, message)
      reasons = Rig.Engine.info(agent.engine).reasons
      check("all 20 reached the agent unaddressed", Enum.all?(ambient, &(reasons[&1.id] == "active_agent")), reasons)
      mention = post(space, b, "@#{agent.slug} are you there?")
      handled(agent, mention)
      show("the channel, #{route}", space)
      ids = Enum.map(told(space), &elem(&1, 0))
      check("the answered opener has none", opener.id not in ids, ids)
      check("the 20 share exactly one line, under the first", Enum.count(ambient, &(&1.id in ids)) == 1 and hd(ambient).id in ids, ids)
      check("the mention has its own line", Enum.count(ids, &(&1 == mention.id)) == 1, ids)
      check("gateway calls: 22", Rig.Cloud.calls(agent.id) == 22, Rig.Cloud.calls(agent.id))
    end
  end

  def pass("3-short-window") do
    window = Platform.Chat.ReplyFailure.dedupe_window_ms()
    say("Case 3, part 2. The limit still expires (window #{window} ms for this pass).")
    {a, b} = {person("Pat"), person("Robin")}

    for {name, route} <- routes() do
      {agent, space, _opener} = held_channel(a, b, name, route)
      first = post(space, a, "chatter, first")
      handled(agent, first)
      second = post(space, b, "chatter, inside the window")
      handled(agent, second)
      Process.sleep(window + 500)
      third = post(space, a, "chatter, after the window")
      handled(agent, third)
      show("the channel, #{route}", space)
      ids = Enum.map(told(space), &elem(&1, 0))
      check("lines under the first and the third only", ids == [first.id, third.id], ids)
    end
  end

  def pass("4") do
    say("Case 4. A provider outage, 30 requests per message, five at a time, and a watchdog")
    say("        shortened to #{Watchdog.window_ms()} ms (busy limit #{Watchdog.busy_max_ms()} ms).")
    outage = %{provider: "openai", provider_label: "OpenAI"}
    # The 90 requests must not pause the agent.
    Application.put_env(:platform, Platform.Hosting.AgentGuard, max_requests_per_min: 10_000)
    [a, b, c] = Enum.map(["Pat", "Robin", "Sam"], &person/1)

    for {name, route} <- routes() do
      say()
      say("-- #{name} (#{route})")
      Rig.Cloud.set({:refuse, 503, "gateway_provider_unavailable", outage})
      agent = agent(a, name, route)
      Rig.Engine.set(agent.engine, repeat: {30, 5})
      space = channel("Rig outage", [b, c], [agent])
      dm = Task.async(fn -> dm(a, agent, "a question") end)
      mention = post(space, b, "@#{agent.slug} can you help?")
      ambient = post(space, c, "I had that too")
      {dm_space, dm} = Task.await(dm, 60_000)

      # The watchdog works in this pass: nobody calls for this one.
      control = agent(a, name <> " Control", route)
      Rig.Engine.set(control.engine, mode: :silent)
      {control_space, unheard} = dm(a, control, "a question nobody sees")

      for message <- [dm, mention, ambient], do: handled(agent, message)
      wait("the watchdog's verdicts", fn -> watched([agent, control]) == [] end, 120_000)
      Process.sleep(1_000)
      show("Pat's DM", dm_space)
      show("the channel", space)
      show("the control's DM", control_space)
      say("  gateway calls: #{Rig.Cloud.calls(agent.id)}")
      down = headline(name) <> "#{name} can't reply right now: OpenAI's model service is down."
      check("90 requests reached the gateway", Rig.Cloud.calls(agent.id) == 90, Rig.Cloud.calls(agent.id))
      check("one line under the DM", told(dm_space) == [{dm.id, down}], told(dm_space))
      {addressed, rest} = Enum.split_with(told(space), &(elem(&1, 0) == mention.id))
      check("one line under the mention", addressed == [{mention.id, down}], addressed)
      check("at most one line for the message nobody addressed", rest in [[], [{ambient.id, down}]], rest)

      check(
        "control: the watchdog posts its own line where nothing else did",
        match?([{id, _}] when id == unheard.id, told(control_space)) and
          elem(hd(told(control_space)), 1) =~ "Something went wrong before",
        told(control_space)
      )
    end

    notes(a)
  end

  def pass("5") do
    say("Case 5, part 1. Two failing agents address each other, 10 messages each way.")
    Rig.Cloud.set(@refused)
    person = person("Pat")
    ada = agent(person, "Ada", :claude)
    cody = agent(person, "Cody", :codex)
    space = channel("Rig two agents", [person], [ada, cody])

    sent =
      for n <- 1..10, {from, to} <- [{ada, cody}, {cody, ada}] do
        {to, post(space, from, "@#{to.slug} ping #{n}")}
      end

    for {to, message} <- sent, do: handled(to, message)
    {dm_space, dm} = dm(person, cody, "are you there?")
    handled(cody, dm)
    drain()
    Process.sleep(1_000)
    show("the channel", space)
    show("Pat's DM with Cody", dm_space)
    by_agent = Enum.frequencies_by(lines(space), & &1.metadata["agent_id"])
    check("at most one line per agent for the 20 messages", by_agent == %{ada.id => 1, cody.id => 1}, by_agent)

    for agent <- [ada, cody] do
      want = for {to, message} <- sent, to.id == agent.id, do: message.id
      want = if agent == cody, do: want ++ [dm.id], else: want
      seen = Rig.Engine.info(agent.engine).seen
      check("no line woke #{agent.name}: it was handed only the messages sent to it", Enum.sort(seen) == Enum.sort(want), seen)
    end

    check("the person's DM has its own line, inside the window", told(dm_space) == [{dm.id, out_of_credits("Cody")}], told(dm_space))

    for {name, route} <- routes(), reply <- [:post, :react] do
      say()
      how = if reply == :post, do: "answers a DM", else: "answers a DM with a reaction only"
      say("Case 5, part 2. #{name} (#{route}) #{how}, then its own work is refused.")
      Rig.Cloud.set(:answer)
      agent = agent(person("Pat"), name, route)
      Rig.Engine.set(agent.engine, reply: reply)
      {space, message} = dm(person("Pat"), agent, "thanks")
      handled(agent, message)
      Rig.Cloud.set(@refused)
      in_body = Rig.Engine.own_work(agent.engine)
      show("the DM", space)
      check("the refused request still carried the DM's tag", message.id in in_body, in_body)
      check("the refused request reached the gateway", Rig.Cloud.calls(agent.id) == 2, Rig.Cloud.calls(agent.id))
      check("the answered DM has no line", told(space) == [], told(space))
    end
  end

  # A channel where the agent holds the conversation: it was mentioned and
  # answered, so what people post next reaches it although nobody addressed it.
  # From here on the gateway refuses.
  defp held_channel(a, b, name, route) do
    say()
    say("-- #{name} (#{route})")
    Rig.Cloud.set(:answer)
    agent = agent(a, name, route)
    space = channel("Rig ambient", [a, b], [agent])
    opener = post(space, a, "@#{agent.slug} hello")
    handled(agent, opener)
    Rig.Cloud.set(@refused)
    {agent, space, opener}
  end

  # Not checks: what a person reads today when the failure is not a refusal.
  defp notes(person) do
    passed_through = {:raw, 400, %{type: "error", error: %{type: "invalid_request_error", message: "no"}}}

    for {what, prepare} <- [
          {"the provider's own error is passed through", fn -> Rig.Cloud.set(passed_through) end},
          {"the gateway cannot be reached",
           fn -> link(%{gateway: %{base_url: "http://127.0.0.1:9/api/gateway/v1", token: @token}}) end}
        ],
        {name, route} <- routes() do
      link()
      agent = agent(person, name, route)
      prepare.()
      {space, message} = dm(person, agent, "a question")
      handled(agent, message)
      at_once = told(space)
      wait("the watchdog's verdict", fn -> watched([agent]) == [] end, 120_000)
      Process.sleep(1_000)
      later = Enum.map(told(space), &elem(&1, 1))
      say()
      say("note (not a check): #{what}, #{route}: the engine got #{inspect(Rig.Engine.info(agent.engine).answers)};")
      say("     lines at once #{inspect(at_once)}, after the watchdog's limit #{inspect(later)}")
    end

    link()
  end
end

# ── Start ────────────────────────────────────────────────────────────────

config = Application.get_env(:platform, PlatformWeb.Endpoint)

Application.put_env(
  :platform,
  PlatformWeb.Endpoint,
  Keyword.merge(config, server: true, watchers: [], code_reloader: false)
)

{:ok, _} = Application.ensure_all_started(:platform)
:ok = Rig.Cloud.start()

# Linked, as Burrow Cloud's poll would leave it; the poller itself is not started.
Application.put_env(:platform, :burrow_cloud_link, url: "http://127.0.0.1:4999", token: "blt_unused")
:ok = Rig.link()
true = Platform.Hosting.AgentUsage.metered_available?()

Rig.say("")
Rig.say("notice window: #{Platform.Chat.ReplyFailure.dedupe_window_ms()} ms")
Rig.pass(System.fetch_env!("E2E_PASS"))
{checks, failed} = {Process.get(:checks, 0), Process.get(:failed, 0)}
Rig.say("")
Rig.say("Case #{System.fetch_env!("E2E_PASS")} done: #{checks - failed} of #{checks} checks ok")
System.halt(if failed == 0 and checks > 0, do: 0, else: 1)
