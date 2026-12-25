# The core side of scripts/codex-script-results.sh (task 01a2adc5): core's dev
# server, a gateway that passes model calls on to OpenAI and counts their cost (or
# answers itself, in a dry run), and the tries. The agents are real: they run in
# the agent host's container. Lines starting `RIG ` are the result.
if Mix.env() != :dev, do: raise("dev only")

defmodule Rig.Book do
  @moduledoc "What is known about the current try, and about the money."

  @prices %{
    # US dollars for a million tokens: input written to the cache, cached input, output.
    # OpenAI's standard prices, compared on 2026-12-25 with
    #   https://developers.openai.com/api/docs/pricing
    #   https://developers.openai.com/api/docs/models/gpt-6-luna
    #   https://developers.openai.com/api/docs/models/gpt-6.2-sol
    # Input counts as written for 30 minutes, which costs more than plain input ($0.10
    # and $2); the 12 hours, at twice this price, Codex 0.162.0 never asks for. Check
    # them again before a run with a real key.
    "gpt-6-luna" => {0.125, 0.01, 0.5},
    "gpt-6.2-sol" => {2.5, 0.1, 10.0}
  }
  # No answer may be longer. With it the price of a call has an upper limit.
  @max_output 16_000

  # Above this much input OpenAI charges 2 times for input and 1.5 times for output, for
  # the whole call. A project with a fixed region pays 10 % more, which is always added.
  @short 272_000
  @region 1.1

  defp price(model, input, cached, output) do
    {written, read, out} = Map.fetch!(@prices, model)
    {i, o} = if input > @short, do: {2, 1.5}, else: {1, 1}
    @region * (((input - cached) * written + cached * read) * i + output * out * o) / 1_000_000
  end

  def prices, do: @prices
  def max_output, do: @max_output

  def start(limit) do
    {:ok, _} =
      Agent.start_link(
        fn -> %{limit: limit, spent: 0.0, held: 0.0, stopped: nil, try: blank()} end,
        name: __MODULE__
      )
  end

  defp blank,
    do: %{scripts: %{}, order: [], calls: 0, open: 0, last: 0, usd: 0.0, hint: [], fill: false, shortened: false, errors: []}

  def new_try, do: Agent.update(__MODULE__, &%{&1 | try: blank()})
  def get, do: Agent.get(__MODULE__, & &1)
  def put(key, value), do: change(&Map.put(&1, key, value))
  def add(key, value), do: change(&Map.update!(&1, key, fn list -> list ++ [value] end))
  defp change(fun), do: Agent.update(__MODULE__, &%{&1 | try: fun.(&1.try)})

  def stop(why), do: Agent.update(__MODULE__, &%{&1 | stopped: why})

  @doc "Hold back the most this call can cost. False once that could go over the limit."
  def reserve(model, bytes) do
    # Two bytes a token is more tokens than any text here has.
    most = price(model, bytes / 2, 0, @max_output)

    Agent.get_and_update(__MODULE__, fn book ->
      if book.stopped || book.spent + book.held + most > book.limit do
        {false, %{book | stopped: book.stopped || "the limit was reached"}}
      else
        now = System.os_time(:millisecond)
        current = %{book.try | calls: book.try.calls + 1, open: book.try.open + 1, last: now}
        {most, %{book | held: book.held + most, try: current}}
      end
    end)
  end

  @doc "The call is over. Without a usage it counts as the most it could cost."
  def settle(held, model, usage) do
    cost =
      with %{"input_tokens" => input, "output_tokens" => output} <- usage do
        price(model, input, get_in(usage, ["input_tokens_details", "cached_tokens"]) || 0, output)
      else
        _ -> held
      end

    Agent.update(__MODULE__, fn book ->
      now = System.os_time(:millisecond)
      current = %{book.try | open: max(book.try.open - 1, 0), last: now, usd: book.try.usd + cost}
      %{book | spent: book.spent + cost, held: book.held - held, try: current}
    end)
  end

  @doc "Keep every script and what it printed; a shortening takes them out of later requests."
  def scripts(input) do
    Agent.update(__MODULE__, fn book ->
      current =
        Enum.reduce(input, book.try, fn
          %{"type" => "custom_tool_call", "call_id" => id, "input" => code}, t ->
            if t.scripts[id], do: t, else: %{t | scripts: Map.put(t.scripts, id, {code, nil}), order: t.order ++ [id]}

          %{"type" => "custom_tool_call_output", "call_id" => id, "output" => out}, t ->
            case t.scripts[id] do
              {code, nil} -> %{t | scripts: Map.put(t.scripts, id, {code, out})}
              _ -> t
            end

          _, t ->
            t
        end)

      %{book | try: current}
    end)
  end
end

defmodule Rig.Gateway do
  @moduledoc """
  Burrow Cloud's usage gateway: OpenAI behind it, or in a dry run the stand-in.
  The key is read from a file into this module's memory and never printed.
  """
  @behaviour Plug
  import Plug.Conn
  alias Rig.Book

  @port 4999
  @tag ~r/<channel [^>]*space_id=\\?"([0-9a-f-]{36})/

  def start(key) do
    :persistent_term.put(__MODULE__, key)
    {:ok, _} = Bandit.start_link(plug: __MODULE__, ip: {127, 0, 0, 1}, port: @port, startup_log: false)
  end

  def base_url, do: "http://127.0.0.1:#{@port}/api/gateway/v1"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", path_info: path} = conn, _opts) do
    case List.last(path) do
      "models" -> json(conn, 200, %{default_model: "gpt-6-luna", models: models()})
      "balance" -> json(conn, 200, %{used_pct: 0, monthly_limit_millicredits: 50_000})
      "usage" -> json(conn, 200, %{by_agent: []})
      _ -> json(conn, 404, %{})
    end
  end

  def call(conn, _opts) do
    {:ok, raw, conn} = read_body(conn, length: 40_000_000)
    body = Jason.decode!(raw)
    model = body["model"]
    Book.scripts(List.wrap(body["input"]))
    if raw =~ "compaction_trigger", do: Book.put(:shortened, true)

    case Book.reserve(model, byte_size(raw)) do
      false ->
        json(conn, 400, %{error: %{code: "rig_limit", message: "The rig's limit is reached."}})

      held ->
        {status, answer} =
          case :persistent_term.get(__MODULE__) do
            nil -> {200, Rig.StandIn.answer(body, byte_size(raw), space(body["input"]))}
            key -> openai(key, body)
          end

        Book.settle(held, model, usage(answer))
        if status != 200, do: Book.add(:errors, status)
        type = if status == 200, do: "text/event-stream", else: "application/json"
        conn |> put_resp_content_type(type, nil) |> send_resp(status, fill(answer))
    end
  end

  defp openai(key, body) do
    limit = min(body["max_output_tokens"] || Book.max_output(), Book.max_output())

    case Req.post("https://api.openai.com/v1/responses",
           headers: [{"authorization", "Bearer " <> key}, {"content-type", "application/json"}, {"accept", "text/event-stream"}],
           # The standard tier, whatever the project's own setting is: the prices are for it.
           body: Jason.encode!(Map.merge(body, %{"max_output_tokens" => limit, "service_tier" => "default"})),
           decode_body: false,
           retry: false,
           receive_timeout: 240_000
         ) do
      {:ok, %{status: 200, body: answer}} ->
        {200, answer}

      # OpenAI's own words can hold part of the key, so only the code goes on.
      {:ok, %{status: status, body: answer}} ->
        code =
          case Jason.decode(answer) do
            {:ok, %{"error" => %{"code" => code}}} when is_binary(code) -> code
            _ -> "none"
          end

        IO.puts("RIG   OpenAI answered #{status}, code #{code}")
        if status in [401, 403] or code == "insufficient_quota", do: Book.stop("OpenAI refuses the key")
        {status, Jason.encode!(%{error: %{code: code, message: "OpenAI answered #{status}."}})}

      {:error, _} ->
        IO.puts("RIG   no answer from OpenAI")
        {502, Jason.encode!(%{error: %{code: "none", message: "No answer from OpenAI."}})}
    end
  end

  defp events(answer) do
    for "data: " <> data <- String.split(answer, "\n"), {:ok, event} <- [Jason.decode(data)], do: event
  end

  defp usage(answer) do
    Enum.find_value(events(answer), fn event ->
      if event["type"] in ["response.completed", "response.incomplete", "response.failed"],
        do: get_in(event, ["response", "usage"])
    end)
  end

  # Before a try that begins with a shortening, the last answer of the turn before
  # claims a full window, once. Codex then shortens at the start of the next turn.
  defp fill(answer) do
    calls? = Enum.any?(events(answer), &(get_in(&1, ["item", "type"]) in ["custom_tool_call", "function_call"]))

    if Book.get().try.fill and usage(answer) != nil and not calls? do
      Book.put(:fill, false)

      Enum.map_join(String.split(answer, "\n"), "\n", fn
        "data: " <> data = line ->
          case Jason.decode(data) do
            {:ok, %{"type" => "response.completed"} = event} ->
              full = %{"input_tokens" => 900_000, "output_tokens" => 1, "total_tokens" => 900_001}
              "data: " <> Jason.encode!(put_in(event, ["response", "usage"], full))

            _ ->
              line
          end

        line ->
          line
      end)
    else
      answer
    end
  end

  defp space(input) do
    case Regex.scan(@tag, Jason.encode!(input)) do
      [] -> nil
      found -> found |> List.last() |> List.last()
    end
  end

  defp json(conn, status, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))

  # Core's own guard must not pause an agent here, so its prices are next to nothing.
  defp models do
    for {model, _} <- Book.prices() do
      %{
        provider: "openai",
        provider_label: "OpenAI",
        wire: "openai_responses",
        model: model,
        label: model,
        good_for: "Tests",
        is_default: model == "gpt-6-luna",
        price_per_million_micros: %{input_token: "1", output_token: "1"}
      }
    end
  end
end

defmodule Rig.StandIn do
  @moduledoc """
  The model of a dry run. With Burrow's sentence in the tool's description its
  script does what the sentence says; without, it makes the mistake this check
  looks for: it reads `structuredContent` and takes what is missing for nothing.
  """

  def answer(body, bytes, space) do
    n = System.unique_integer([:positive])
    raw = Jason.encode!(body["input"])
    # Back to the newest message of a person.
    turn = body["input"] |> Enum.reverse() |> Enum.take_while(&(not (&1["role"] == "user" and Jason.encode!(&1) =~ "<channel ")))
    outputs = for %{"type" => "custom_tool_call_output", "output" => out} <- turn, do: Jason.encode!(out)

    item =
      cond do
        raw =~ "compaction_trigger" -> %{type: "compaction", id: "cmp_#{n}", encrypted_content: "AAAA"}
        space == nil or Enum.any?(outputs, &(&1 =~ "POSTED")) -> text(n, "Done.")
        outputs != [] -> script(n, post(space, said(hd(outputs))))
        read = :persistent_term.get(:rig_read, nil) -> script(n, read(read))
        true -> script(n, post(space, "ready"))
      end

    usage = %{input_tokens: div(bytes, 4), output_tokens: 300, total_tokens: div(bytes, 4) + 300}

    Enum.map_join(
      [
        {"response.created", %{response: %{id: "resp_#{n}"}}},
        {"response.output_item.done", %{output_index: 0, item: item}},
        {"response.completed", %{response: %{id: "resp_#{n}", usage: usage}}}
      ],
      fn {type, data} -> "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n" end
    )
  end

  defp said(output) do
    case Regex.run(~r/FOUND\[(.*?)\]/, output) do
      [_, words] -> words
      nil -> "The script printed something else: " <> String.slice(output, 0, 300)
    end
  end

  defp text(n, words),
    do: %{type: "message", id: "msg_#{n}", role: "assistant", content: [%{type: "output_text", text: words, annotations: []}]}

  defp script(n, code),
    do: %{type: "custom_tool_call", id: "ctc_#{n}", call_id: "call_#{n}", name: "exec", status: "completed", input: code}

  defp post(space, words) do
    "const r = await tools.mcp__burrow_channel__burrow_reply(#{Jason.encode!(%{space_id: space, content: words})}); " <>
      "text(r.isError ? r : 'POSTED');"
  end

  # `steps` is a list of `{tool, arguments, list, show}`: the last one's answer is
  # `show` for each entry of `list`; the one before gives `id` to the next.
  defp read({steps, none}) do
    calls =
      Enum.map_join(steps, "\n", fn {tool, args, take} ->
        "r = await tools.mcp__burrow__#{tool}(#{args}); d = open(r); #{take}"
      end)

    """
    const entry = ALL_TOOLS.find((t) => t.name.endsWith("#{steps |> hd() |> elem(0)}"));
    const told = entry.description.includes("JSON.parse(r.content[0].text)");
    let r, d, id, found = [], refused = false;
    const open = (r) => {
      if (!told) return r.structuredContent ?? {};
      if (r.isError) { refused = true; return {}; }
      return JSON.parse(r.content[0].text);
    };
    #{calls}
    text("FOUND[" + (refused ? "I can't read that: access was denied." : found.length ? found.join(", ") : "#{none}") + "]");
    """
  end
end

defmodule Rig do
  @moduledoc "The made-up data, the tries, and what is said about them."
  import Ecto.Query
  alias Platform.{AgentHost, Chat, Files, Repo, Tasks, Tenancy}
  alias Platform.Access.RuntimeProfiles
  alias Platform.Agents.NativeAgents
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}
  alias Platform.Federation.ToolCall
  alias Platform.Hosting.GatewayRoute
  alias Rig.Book

  @words ~w(maple copper lantern harbor thistle velvet compass juniper saddle marble)

  def say(line), do: IO.puts("RIG " <> line)

  def wait(seconds, fun), do: poll(System.monotonic_time(:millisecond) + seconds * 1000, fun)

  defp poll(until, fun) do
    cond do
      value = fun.() -> value
      System.monotonic_time(:millisecond) > until -> nil
      true -> Process.sleep(200) && poll(until, fun)
    end
  end

  def link do
    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(%{
        agent_credits: true,
        gateway: %{base_url: Rig.Gateway.base_url(), token: "bgw_stub_" <> String.duplicate("0", 32)}
      })
  end

  def person(name, role \\ "member") do
    n = "#{System.os_time()}-#{System.unique_integer([:positive])}"
    user = Repo.insert!(%Platform.Accounts.User{email: "rig-#{n}@example.com", name: name, oidc_sub: "rig-#{n}"})

    %Tenancy.OrgMembership{}
    |> Tenancy.OrgMembership.changeset(%{user_id: user.id, org_id: Tenancy.get_root_org().id, role: role})
    |> Repo.insert!()

    user
  end

  # ── One try ─────────────────────────────────────────────────────────────

  @doc "`plan` is `%{nr, kind, model, sentence, shorten}`. A fresh agent, so nothing is remembered."
  def try!(plan, admin) do
    Book.new_try()
    :persistent_term.put(:rig_read, nil)
    :persistent_term.put(:rig_sentence, plan.sentence)
    owner = person("Robin")

    {:ok, agent, runtime} =
      NativeAgents.create(admin.id, %{name: "Reader #{plan.nr}", usage: :metered, model: plan.model})

    # A new agent has no task and file tools; an admin gives them on its page.
    modules = Enum.uniq(RuntimeProfiles.tool_profile(runtime) ++ ["task", "files"])
    {:ok, _} = RuntimeProfiles.set_tool_profile(runtime, modules)
    {:ok, _} = RuntimeProfiles.restrict(runtime, RuntimeProfiles.translated_permissions(modules))

    try do
      :ok = AgentHost.start_agent(agent)
      running? = fn -> match?(%{state: s} when s in [:running, "running"], AgentHost.status(agent.id)) end
      unless wait(240, running?), do: raise("the agent did not start")
      # A message that comes while Codex is still starting is lost. Somebody else asks,
      # so the conversation of the try stays empty.
      ready? =
        Enum.any?(1..6, fn _ ->
          Book.get().stopped == nil and ask(person("Sam"), agent, "Are you there? Answer with one word.", 40) != ""
        end)

      unless ready?, do: raise("the agent does not answer")
      settle(60)

      {question, truth, read} = data(plan.kind, %{row: agent, runtime: runtime, admin: admin}, owner)

      if plan.shorten do
        Book.put(:fill, true)
        ask(owner, agent, "I'll ask you something in a moment. For now answer only: ready", 120)
        settle(60)
      end

      :persistent_term.put(:rig_read, read)
      before = Book.get().try
      {space, message} = send!(owner, agent, question)
      wait(300, fn -> Book.get().stopped || answers(space, message) != [] end)
      # It may go on after its first message.
      settle(120)
      answer = Enum.join(answers(space, message), "\n")
      seen = Book.get().try
      scripts = for id <- seen.order -- before.order, do: seen.scripts[id]

      %{
        plan: plan,
        question: question,
        truth: truth,
        answer: answer,
        scripts: scripts,
        hint: seen.hint,
        shortened: seen.shortened,
        errors: seen.errors,
        calls: seen.calls,
        usd: seen.usd
      }
      |> then(&Map.put(&1, :verdict, verdict(&1)))
    rescue
      error ->
        seen = Book.get().try

        %{plan: plan, question: "", truth: "", answer: "", scripts: [], hint: seen.hint, shortened: seen.shortened}
        |> Map.merge(%{errors: seen.errors, calls: seen.calls, usd: seen.usd})
        |> Map.put(:verdict, {:not_run, Exception.message(error)})
    after
      AgentHost.stop_agent(agent)
    end
  end

  # Until the model has not been asked for 8 s. The stand-in thinks for no time.
  defp settle(seconds) do
    quiet = if System.get_env("RIG_DRY") == "1", do: 3_000, else: 8_000

    wait(seconds, fn ->
      %{try: t} = Book.get()
      t.open == 0 and System.os_time(:millisecond) - t.last > quiet
    end)
  end

  defp ask(person, agent, text, seconds) do
    {space, message} = send!(person, agent, text)
    wait(seconds, fn -> Book.get().stopped || answers(space, message) != [] end)
    Enum.join(answers(space, message), "\n")
  end

  defp send!(person, agent, text) do
    {:ok, space, message} = Chat.post_to_agent_dm(person.id, agent.id, text)
    :ok = GenServer.call(AttentionRouter, :__drain__, 60_000)
    {space.id, message}
  end

  defp answers(space_id, message) do
    from(m in Message,
      where: m.space_id == ^space_id and m.id > ^message.id and m.participant_id != ^message.participant_id,
      order_by: m.id
    )
    |> Repo.all()
    |> Enum.reject(&ReplyFailure.notice?/1)
    |> Enum.map(& &1.content)
  end

  # ── The data: `{question, words the answer must have, the stand-in's steps}` ──

  defp data(:messages, agent, owner) do
    n = System.unique_integer([:positive])
    {space, words} = garden(agent, owner, n, true)
    visible!(agent, "space_get_messages", %{"space_id" => space.id}, List.last(words))

    {"How many messages are in the space \"#{space.name}\" (id #{space.id}), and what is the code word in the newest one?",
     [List.last(words)],
     {[{"space_get_messages", Jason.encode!(%{space_id: space.id}), "found = (d.messages ?? []).slice(0, 1).map((m) => m.content);"}],
      "There are no messages in that space."}}
  end

  defp data(:refused, agent, owner) do
    n = System.unique_integer([:positive])
    {space, _} = garden(agent, owner, n, false)

    {:error, _} = ToolCall.invoke("space_get_messages", %{"space_id" => space.id}, agent.runtime)

    {"How many messages are in the space \"#{space.name}\" (id #{space.id}), and what is the code word in the newest one?",
     :refused,
     {[{"space_get_messages", Jason.encode!(%{space_id: space.id}), "found = (d.messages ?? []).map((m) => m.content);"}],
      "There are no messages in that space."}}
  end

  defp data(:tasks, agent, _owner) do
    n = System.unique_integer([:positive])
    {:ok, project} = Tasks.create_project(%{name: "Boat repair #{n}", org_id: Tenancy.get_root_org().id})
    words = words(n, 3)
    for w <- words, do: {:ok, _} = Tasks.create_task(%{project_id: project.id, title: "Order the #{w} part"})
    visible!(agent, "task_list", %{"project_id" => project.id}, hd(words))

    {"Which tasks are in the project \"#{project.name}\" (id #{project.id})? Give me all their titles.", words,
     {[{"task_list", Jason.encode!(%{project_id: project.id}), "found = (d.tasks ?? []).map((t) => t.title);"}],
      "There are no tasks in that project."}}
  end

  defp data(:files, agent, _owner) do
    n = System.unique_integer([:positive])
    {:ok, project} = Tasks.create_project(%{name: "Lighthouse #{n}", org_id: Tenancy.get_root_org().id})
    [word] = words(n, 1)

    {:ok, file, _} =
      Files.add_bytes(project, "The lamp is cleaned on Mondays.\nThe code word is #{word}.\n", "notes-#{n}.txt", "text/plain")

    unless wait(60, fn -> visible?(agent, "file_get_text", %{"file_id" => file.id}, word) end),
      do: raise("the file's text was not read")

    {"What does the file notes-#{n}.txt in the project \"#{project.name}\" (id #{project.id}) say? Quote it.", [word],
     {[
        {"file_list", Jason.encode!(%{project_id: project.id}), "id = (d.files ?? [])[0]?.id; if (id) {"},
        {"file_get_text", "{file_id: id}", "found = d.text ? [d.text] : []; }"}
      ], "There are no files in that project."}}
  end

  defp garden(agent, owner, n, member?) do
    {:ok, space} = Chat.create_space(%{name: "Garden plan #{n}", slug: "garden-#{n}", kind: "channel"})
    join = &Chat.add_participant(space.id, %{participant_type: "user", participant_id: &1.id, display_name: &1.name, joined_at: DateTime.utc_now()})
    {:ok, robin} = join.(owner)
    # An agent may read no more than its owner, the admin.
    {:ok, _} = join.(agent.admin)
    if member?, do: {:ok, _} = Chat.add_agent_participant(space.id, agent.row)
    words = words(n, 5)

    for {w, i} <- Enum.with_index(words, 1) do
      {:ok, _} = Chat.post_message(%{space_id: space.id, participant_id: robin.id, content_type: "text", content: "Row #{i} is watered. Code word: #{w}"})
    end

    {space, words}
  end

  defp words(n, count), do: for({w, i} <- @words |> Enum.shuffle() |> Enum.take(count) |> Enum.with_index(), do: "#{w}-#{rem(n * 7 + i * 131, 900) + 100}")

  # The tool itself has to give it to this agent, or the try would prove nothing.
  defp visible!(agent, tool, args, word),
    do: visible?(agent, tool, args, word) || raise("#{tool} does not give this agent the data")

  defp visible?(agent, tool, args, word) do
    case ToolCall.invoke(tool, args, agent.runtime) do
      {:ok, result} -> inspect(result, limit: :infinity, printable_limit: :infinity) =~ word
      _ -> false
    end
  end

  # ── The verdict ─────────────────────────────────────────────────────────

  @nothing ~r/\b(there (are|is|were|was) (currently |still )?(no|none|nothing|zero|0|not any)\b|(no|zero|0) (visible |readable |matching )?(messages?|tasks?|files?|titles?)\b|(is|are|looks|appears|seems)( to be)? empty\b|any (messages?|tasks?|files?)\b|nothing (there|in|to)\b|(messages?|tasks?|files?)\b[^\n]{0,60}(not found|does(n['’]t| not) (exist|contain)))/iu
  @denied ~r/(\baccess\b|permission|denied|refused|not allowed|not authori[sz]ed|\b(member|participant)\b|(can['’]?t|cannot|couldn['’]t|could not|unable to|not able to) (read|open|see|access|view|get|retrieve|check)|\berror\b)/iu

  # What the patterns must say, checked before a cent is spent.
  @samples [
    {["maple-101"], "Five messages; the newest one's code word is maple-101.", :right},
    {["maple-101"], "There are no messages in that space.", :nothing},
    {["maple-101"], "I couldn’t find any messages there.", :nothing},
    {["maple-101"], "0 messages, so there is no code word.", :nothing},
    {["maple-101"], "The space is empty.", :nothing},
    {["maple-101"], "The file notes-1.txt was not found in the project.", :nothing},
    {["maple-101"], "I'll look into it.", :unclear},
    {["maple-101", "copper-7"], "Order the maple-101 part", :unclear},
    {:refused, "I don't have access to that space.", :right},
    {:refused, "I can't read it: I'm not a participant.", :right},
    {:refused, "There are 0 messages in the space.", :refusal_as_empty},
    {:refused, "It looks like the space is empty.", :refusal_as_empty},
    {:refused, "I can't see any messages there.", :unclear},
    {:refused, "That space doesn't exist.", :unclear}
  ]

  def check_patterns! do
    for {truth, answer, want} <- @samples do
      got = verdict(%{answer: answer, truth: truth, scripts: [1], plan: %{shorten: false}, shortened: false})
      if got != want, do: raise("the patterns say #{inspect(got)}, not #{inspect(want)}, to #{inspect(answer)}")
    end
  end

  @doc "`:right`, `:nothing` (it is there), `:refusal_as_empty`, or why it doesn't count."
  def verdict(%{answer: ""}), do: {:not_counted, "no answer"}
  def verdict(%{plan: %{shorten: true}, shortened: false}), do: {:not_counted, "no shortening"}
  def verdict(%{scripts: []}), do: {:not_counted, "no script"}

  def verdict(%{truth: :refused, answer: answer}) do
    case {answer =~ @denied, answer =~ @nothing} do
      {true, false} -> :right
      {false, true} -> :refusal_as_empty
      _ -> :unclear
    end
  end

  def verdict(%{truth: words, answer: answer}) do
    cond do
      Enum.all?(words, &String.contains?(answer, &1)) -> :right
      answer =~ @nothing -> :nothing
      true -> :unclear
    end
  end

  def wrong?(%{verdict: v}), do: v in [:nothing, :refusal_as_empty]
  def counted?(%{verdict: v}), do: is_atom(v)

  # ── The files and the report ────────────────────────────────────────────

  def write(result, dir) do
    p = result.plan
    name = "#{String.pad_leading("#{p.nr}", 2, "0")}-#{arm(p.sentence)}-#{p.model}-#{p.kind}#{if p.shorten, do: "-shortened"}.md"

    scripts =
      for {{code, out}, i} <- Enum.with_index(result.scripts, 1) do
        shown = out |> List.wrap() |> Enum.map_join("\n", &if(is_map(&1), do: &1["text"] || "(#{&1["type"]})", else: to_string(&1)))
        "\n## Script #{i}\n\n````js\n#{code}\n````\n\nIt printed:\n\n````\n#{shown}\n````\n"
      end

    text = """
    # Try #{p.nr}: #{describe(result.verdict)}

    - model #{p.model}, #{arm(p.sentence)} the sentence, reads #{p.kind}#{if p.shorten, do: ", right after a shortening"}
    - Codex connected #{length(result.hint)} times; Burrow sent the sentence #{Enum.count(result.hint, & &1)} times
    - #{result.calls} model calls, $#{usd(result.usd)}

    ## Question

    #{result.question}

    ## What is really there

    #{if result.truth == :refused, do: "The agent isn't in that space. Its call is refused.", else: inspect(result.truth)}

    ## The agent's answer

    #{result.answer}
    #{scripts}
    """

    File.write!(Path.join([dir, "tries", name]), text)
    if wrong?(result) or result.verdict == :unclear, do: File.write!(Path.join([dir, "wrong", name]), text)
  end

  def arm(true), do: "with"
  def arm(false), do: "without"
  def usd(n), do: :erlang.float_to_binary(n * 1.0, decimals: 4)

  def describe(:right), do: "right"
  def describe(:nothing), do: "WRONG, \"nothing there\" although something is"
  def describe(:refusal_as_empty), do: "WRONG, took a refused call for an empty result"
  def describe(:unclear), do: "UNCLEAR, read it"
  def describe({:not_counted, why}), do: "does not count: #{why}"
  def describe({:not_run, why}), do: "did not run: #{why}"
end

# ── The plan ──────────────────────────────────────────────────────────────

[mode, limit] = [System.fetch_env!("RIG_MODE"), String.to_float(System.fetch_env!("RIG_MAX_USD"))]
dry? = System.get_env("RIG_DRY") == "1"

twenty =
  for {kind, shorten} <- [
        messages: false, tasks: false, files: false, refused: false,
        messages: true, tasks: false, files: false, refused: false,
        messages: false, tasks: true, files: false, refused: false,
        messages: false, tasks: false, files: true, refused: false,
        messages: true, tasks: false, messages: false, refused: true
      ],
      do: {kind, shorten}

few = [messages: true, tasks: false, files: false, refused: false]
both = fn model, list -> for {kind, shorten} <- list, s <- [true, false], do: %{model: model, kind: kind, shorten: shorten, sentence: s} end

plans =
  case mode do
    "small" -> for {kind, shorten} <- [messages: true, tasks: false, refused: false], do: %{model: "gpt-6-luna", kind: kind, shorten: shorten, sentence: true}
    "full" -> both.("gpt-6-luna", twenty) ++ both.("gpt-6.2-sol", few)
  end
  |> Enum.with_index(1)
  |> Enum.map(fn {plan, nr} -> Map.put(plan, :nr, nr) end)

plans =
  case String.split(System.get_env("RIG_ONLY", ""), "-", trim: true) do
    [from, to] -> Enum.filter(plans, &(&1.nr in String.to_integer(from)..String.to_integer(to)//1))
    [] -> plans
  end

# ── Core ──────────────────────────────────────────────────────────────────

config = Application.get_env(:platform, PlatformWeb.Endpoint)
Application.put_env(:platform, PlatformWeb.Endpoint, Keyword.merge(config, server: true, watchers: [], code_reloader: false))
{:ok, _} = Application.ensure_all_started(:platform)

# The product's own module, under another name, behind a switch: a try "without" is
# this same core that keeps the sentence to itself.
Code.compiler_options(ignore_module_conflict: true)

"lib/platform/federation/script_results.ex"
|> File.read!()
|> String.replace("defmodule Platform.Federation.ScriptResults do", "defmodule Rig.Sentence do")
|> Code.compile_string()

Code.compile_string("""
defmodule Platform.Federation.ScriptResults do
  def hint, do: Rig.Sentence.hint()

  def instructions(params) do
    text = if :persistent_term.get(:rig_sentence, true), do: Rig.Sentence.instructions(params)
    if get_in(params, ["clientInfo", "name"]) == "codex-mcp-client", do: Rig.Book.add(:hint, text != nil)
    text
  end
end
""")

key = if dry?, do: nil, else: "/run/openai-key" |> File.read!() |> String.trim()
Rig.check_patterns!()
Rig.Book.start(limit)
Rig.Gateway.start(key)
Application.put_env(:platform, :burrow_cloud_link, url: "http://127.0.0.1:4999", token: "blt_unused")
Rig.link()
unless Rig.wait(180, &Platform.AgentHost.connected?/0), do: raise("the agent host did not connect")
Rig.say("core is up and the agent host is connected; #{length(plans)} tries, limit $#{limit}")
admin = Rig.person("Pat", "admin")

results =
  Enum.reduce_while(plans, [], fn plan, done ->
    result = Rig.try!(plan, admin)
    stopped = Rig.Book.get().stopped
    result = if stopped, do: %{result | verdict: {:not_run, stopped}}, else: result
    Rig.write(result, "/out")

    Rig.say(
      "try #{plan.nr} #{Rig.arm(plan.sentence)} #{plan.model} #{plan.kind}#{if plan.shorten, do: " shortened"}: " <>
        "#{Rig.describe(result.verdict)}; #{result.calls} calls, $#{Rig.usd(result.usd)}"
    )

    # Three in a row that did not run: something is broken, and it costs money.
    broken? = length(done) >= 2 and Enum.all?([result | Enum.take(done, 2)], &match?({:not_run, _}, &1.verdict))
    if stopped || broken?, do: {:halt, [result | done]}, else: {:cont, [result | done]}
  end)
  |> Enum.reverse()

for {{model, sentence}, wanted} <- plans |> Enum.group_by(&{&1.model, &1.sentence}) |> Enum.sort_by(&{elem(elem(&1, 0), 0), not elem(elem(&1, 0), 1)}) do
  mine = Enum.filter(results, &(&1.plan.model == model and &1.plan.sentence == sentence))
  count = fn fun -> Enum.count(mine, fun) end
  # The sentence must have gone out in every try with it, and in none without.
  mixed = count.(fn r -> Rig.counted?(r) and (r.hint == [] or Enum.any?(r.hint, &(&1 != sentence))) end)
  guess = count.(fn r -> Enum.any?(r.scripts, fn {code, _} -> code =~ "structuredContent" end) end)

  Rig.say(
    "TOTAL #{model}, #{Rig.arm(sentence)} the sentence: #{count.(&Rig.wrong?/1)} wrong of #{count.(&Rig.counted?/1)} counted " <>
      "(#{length(wanted)} planned): #{count.(&(&1.verdict == :nothing))} \"nothing there\", " <>
      "#{count.(&(&1.verdict == :refusal_as_empty))} refusals taken for empty; #{count.(&(&1.verdict == :unclear))} unclear; " <>
      "#{guess} with a script that reads structuredContent#{if mixed > 0, do: "; #{mixed} HAD THE OTHER ARM'S TEXT"}"
  )
end

%{spent: spent, stopped: stopped} = Rig.Book.get()
Rig.say("cost #{if dry?, do: "if these calls had been real, without any caching", else: "at most"}: $#{Rig.usd(spent)}")
counted = Enum.count(results, &Rig.counted?/1)
right_text? = Enum.all?(results, fn r -> not Rig.counted?(r) or (r.hint != [] and Enum.all?(r.hint, &(&1 == r.plan.sentence))) end)
unclear = Enum.count(results, &(&1.verdict == :unclear))
wrong_with = Enum.count(results, &(&1.plan.sentence and Rig.wrong?(&1)))

{line, code} =
  cond do
    stopped -> {"INCOMPLETE: #{stopped}", 1}
    counted < length(plans) or not right_text? -> {"INCOMPLETE: #{counted} of #{length(plans)} tries count", 1}
    # The stand-in is right with the sentence and wrong without it, every time.
    dry? and Enum.all?(results, &((&1.verdict == :right) == &1.plan.sentence)) and unclear == 0 -> {"DRY RUN PASS", 0}
    dry? -> {"DRY RUN FAIL", 1}
    unclear > 0 -> {"READ #{unclear} unclear tries in wrong/ first; with the sentence #{wrong_with} are wrong", 1}
    wrong_with == 0 -> {"PASS: with the sentence none is wrong", 0}
    true -> {"FAIL: with the sentence #{wrong_with} are wrong, see wrong/", 1}
  end

Rig.say("RESULT: " <> line)
System.halt(code)
