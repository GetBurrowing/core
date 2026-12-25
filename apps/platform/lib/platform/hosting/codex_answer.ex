defmodule Platform.Hosting.CodexAnswer do
  @moduledoc """
  Gives a Codex answer that was cut at the output limit an end that Codex accepts
  (task 01a2ad97-697c).

  Codex 0.162.0 takes `response.incomplete` with the reason `max_output_tokens` for
  a broken stream and sends the same request again, six times in all. Each one is
  charged, and a tool call that was finished before the cut RUNS each time. A
  `response.completed` it accepts. So core's LLM relay
  (`PlatformWeb.AgentLlmRelayController`) passes the stream of a turn through
  `feed/2`, which changes nothing but the end of such an answer:

    * a short note as the agent's own last words, then `response.completed` with the
      usage of the original. The note stays in the agent's conversation and never
      appears in chat, which only `burrow_reply` writes to;
    * a HALF tool call is left out, so that it never runs. A free-text call is a
      program, and half of one can be valid;
    * text whose item was still open is closed, so that it stays in the conversation.

  Without a whole tool call in the answer the turn is over (`:end_turn`). With one,
  Codex runs it, once, and goes on (`:cut`); `Platform.Hosting.CutAnswerLimit`
  bounds how often.

  EVERY OTHER REASON for an incomplete answer, known or not, goes through as it is.
  Codex 0.162.0 handles `content_filter` and `interrupted` itself.

  ## Which tool calls wait

  A call goes on at once when it is provably whole: its status is `completed`, or
  missing, and a function's arguments are whole JSON. Only one that is not waits for
  the next item or the answer's end, so ordinary answers lose no time. When the
  stream just ends, a call that may be whole is still handed on.

  ## Lost reasoning

  A model's reasoning belongs to the item after it, and a request can be refused
  when that one is missing ("Item 'rs_...' of type 'reasoning' was provided without
  its required following item"). By the time of the cut Codex has the reasoning
  already. So `drop_lost_reasoning/1` takes it out of each later request when nothing
  but our note follows it.

  IT COMES OUT THE SAME EVERY TIME. A conversation whose start differs from the last
  request's is charged at the full price, as the provider's cache is lost. So nothing
  is remembered: the request alone decides, by the exact words of the note, and a
  restart of core or a second node changes nothing. The reasoning of a cut answer has
  never been in a request: the note is there from the first one after it. A compaction
  keeps neither of them.
  """

  # Conversations hold these words for as long as they live. To change one, keep the
  # old wording in `note?/1`, or the reasoning before it comes back.
  @stopped "My last answer was cut off at the output limit, so I stopped here. " <>
             "I will not send the same long call again. " <>
             "Long content goes in several smaller parts, one call each."
  @went_on "The rest of this answer was cut off at the output limit. " <>
             "Long content goes in several smaller parts, one call each."

  # The items Codex runs.
  @calls ~w(function_call custom_tool_call local_shell_call tool_search_call)

  # Only events with one of these are decoded.
  @read [
    "response.output_item.",
    "response.output_text.delta",
    "response.completed",
    "response.incomplete",
    "response.failed"
  ]

  @event_ends ["\n\n", "\r\n\r\n"]
  @max_event 16 * 1024 * 1024

  defstruct buffer: "",
            searched: 0,
            held: nil,
            whole_call?: false,
            open: nil,
            items: 0,
            raw?: false

  @type t :: %__MODULE__{}

  @typedoc """
  How the answer ended: cut, and the turn is over; cut, and Codex goes on after its
  tool call; with a tool call; any other proper end. Nil while it goes on.
  """
  @type verdict :: :end_turn | :cut | :tool_use | :other | nil

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "The next bytes of the stream: what Codex is to get, and the verdict at its end."
  @spec feed(t(), binary()) :: {iodata(), t(), verdict()}
  def feed(%{raw?: true} = state, data), do: {data, state, nil}

  def feed(state, data), do: events(%{state | buffer: state.buffer <> data}, [], nil)

  @doc "The stream is over: what is left to hand on. A half tool call is not."
  @spec close(t()) :: iodata()
  def close(%{held: {event, :unknown}} = state), do: [event, state.buffer]
  def close(state), do: state.buffer

  @doc "An answer of core's own that ends the turn: the note, and nothing used."
  @spec ended_turn() :: binary()
  def ended_turn do
    response = %{
      "id" => "resp_stopped_" <> Ecto.UUID.generate(),
      "object" => "response",
      "status" => "completed",
      "output" => [],
      "end_turn" => true,
      "usage" => %{
        "input_tokens" => 0,
        "input_tokens_details" => %{"cached_tokens" => 0},
        "output_tokens" => 0,
        "output_tokens_details" => %{"reasoning_tokens" => 0},
        "total_tokens" => 0
      }
    }

    created = %{response | "status" => "in_progress", "usage" => nil}

    IO.iodata_to_binary([
      event("response.created", %{"response" => created}),
      note(@stopped, 0),
      event("response.completed", %{"response" => response})
    ])
  end

  @doc "What goes to the gateway for the request `body`: byte for byte the same in every VM."
  @spec request(map(), String.t() | nil) :: binary()
  def request(body, model) do
    body
    |> Map.merge(%{"model" => model, "store" => false})
    |> Map.replace("input", drop_lost_reasoning(body["input"]))
    |> Jason.encode!()
  end

  @doc "A request's `input` without the reasoning that only our note follows."
  @spec drop_lost_reasoning(term()) :: term()
  def drop_lost_reasoning(input) when is_list(input) do
    input
    |> Enum.reverse()
    |> Enum.reduce({[], false}, fn item, {kept, after_note?} ->
      cond do
        after_note? and match?(%{"type" => "reasoning"}, item) -> {kept, true}
        note?(item) -> {[item | kept], true}
        true -> {[item | kept], false}
      end
    end)
    |> elem(0)
  end

  def drop_lost_reasoning(input), do: input

  defp note?(%{"type" => "message", "role" => "assistant", "content" => [%{"text" => text}]}),
    do: text in [@stopped, @went_on]

  defp note?(_item), do: false

  # ── The stream ────────────────────────────────────────────────────────

  # `searched`: where no event ends, so that a long one is not read again and again.
  defp events(%{buffer: buffer, searched: from} = state, out, verdict) do
    case :binary.match(buffer, @event_ends, scope: {from, byte_size(buffer) - from}) do
      {at, length} ->
        size = at + length
        <<event::binary-size(^size), rest::binary>> = buffer
        {more, state, ended} = one(event, %{state | buffer: rest, searched: 0})
        events(state, [out, more], ended || verdict)

      :nomatch when byte_size(buffer) > @max_event ->
        {[out, close(state)], %{state | buffer: "", held: nil, raw?: true}, verdict}

      :nomatch ->
        {out, %{state | searched: max(0, byte_size(buffer) - 3)}, verdict}
    end
  end

  defp one(raw, state) do
    with {_, _} <- :binary.match(raw, @read),
         {:ok, %{"type" => type} = event} <- decode(raw) do
      read(type, event, raw, state)
    else
      _ -> {raw, state, nil}
    end
  end

  defp decode(raw) do
    raw
    |> String.split(["\r\n", "\n"])
    |> Enum.flat_map(fn
      "data:" <> data -> [data]
      _ -> []
    end)
    |> Enum.join("\n")
    |> Jason.decode()
  end

  defp read(
         "response.incomplete",
         %{
           "response" => %{"incomplete_details" => %{"reason" => "max_output_tokens"}} = response
         },
         _raw,
         state
       ),
       do: cut(response, state)

  defp read("response.output_item.done", %{"item" => %{"type" => type} = item}, raw, state)
       when type in @calls do
    {before, state} = release(state)

    case verdict(item) do
      :whole -> {[before, raw], %{state | whole_call?: true}, nil}
      doubt -> {before, %{state | held: {raw, doubt}}, nil}
    end
  end

  defp read("response.output_item.done", event, raw, state) do
    {before, state} = release(state)
    open = if match?(%{"item" => %{"type" => "message"}}, event), do: nil, else: state.open
    {[before, raw], %{state | open: open}, nil}
  end

  defp read("response.output_item.added", event, raw, state) do
    {before, state} = release(state)

    open =
      if match?(%{"item" => %{"type" => "message"}}, event),
        do: {event["item"], event["output_index"], []},
        else: state.open

    {[before, raw], %{state | open: open, items: state.items + 1}, nil}
  end

  defp read(
         "response.output_text.delta",
         %{"delta" => delta},
         raw,
         %{open: {item, at, text}} = state
       )
       when is_binary(delta),
       do: {raw, %{state | open: {item, at, [text, delta]}}, nil}

  defp read("response.completed", _event, raw, state) do
    {before, state} = release(state)
    {[before, raw], state, if(state.whole_call?, do: :tool_use, else: :other)}
  end

  # Not our reason, or failed: as it is.
  defp read(type, _event, raw, state) when type in ["response.incomplete", "response.failed"] do
    {before, state} = release(state)
    {[before, raw], state, nil}
  end

  defp read(_type, _event, raw, state), do: {raw, state, nil}

  # A call that waited turns out not to be the last thing.
  defp release(%{held: nil} = state), do: {[], state}

  defp release(%{held: {event, _doubt}} = state),
    do: {event, %{state | held: nil, whole_call?: true}}

  defp verdict(%{"status" => status}) when status not in ["completed", nil], do: :half

  defp verdict(%{"type" => "function_call", "arguments" => arguments}) when is_binary(arguments),
    do: if(arguments == "" or match?({:ok, _}, Jason.decode(arguments)), do: :whole, else: :half)

  defp verdict(%{"status" => "completed"}), do: :whole
  defp verdict(_item), do: :unknown

  defp cut(response, state) do
    {note, verdict} = if state.whole_call?, do: {@went_on, :cut}, else: {@stopped, :end_turn}

    completed =
      response
      |> Map.merge(%{"status" => "completed", "incomplete_details" => nil})
      |> then(&if(verdict == :end_turn, do: Map.put(&1, "end_turn", true), else: &1))

    out = [
      close_text(state.open),
      note(note, state.items),
      event("response.completed", %{"response" => completed})
    ]

    {out, %{state | held: nil, open: nil}, verdict}
  end

  defp close_text(nil), do: []

  defp close_text({item, index, text}) do
    case IO.iodata_to_binary(text) do
      "" ->
        []

      text ->
        event("response.output_item.done", %{"output_index" => index, "item" => said(item, text)})
    end
  end

  defp said(item, text) do
    Map.merge(item, %{
      "status" => "completed",
      "content" => [%{"type" => "output_text", "text" => text, "annotations" => []}]
    })
  end

  defp note(text, index) do
    id = "msg_" <> String.replace(Ecto.UUID.generate(), "-", "")
    item = %{"type" => "message", "id" => id, "role" => "assistant"}
    added = Map.merge(item, %{"status" => "in_progress", "content" => []})
    delta = %{"output_index" => index, "item_id" => id, "content_index" => 0, "delta" => text}

    [
      event("response.output_item.added", %{"output_index" => index, "item" => added}),
      event("response.output_text.delta", delta),
      event("response.output_item.done", %{"output_index" => index, "item" => said(item, text)})
    ]
  end

  defp event(type, data),
    do: ["event: ", type, "\ndata: ", Jason.encode!(Map.put(data, "type", type)), "\n\n"]
end
