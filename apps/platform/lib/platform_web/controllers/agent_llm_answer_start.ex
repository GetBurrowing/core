defmodule PlatformWeb.AgentLlmAnswerStart do
  @moduledoc """
  Whether the usage gateway has begun to answer a model call (task 01a29e21).
  Pure: fed the answer's status, content type and pieces, it says `:begun`, or
  gives back what to feed the next piece to.

  An answer has begun with the first thing that is model output or usage. A call
  can be taken, get its headers and keep-alives, and never be answered, so these
  are NOT a beginning:

    * blank lines, comment lines (`: OPENROUTER PROCESSING`), and `event:`, `id:`
      and `retry:` lines;
    * `data:` whose `type` is `ping`, `keepalive`, `response.created`,
      `response.queued` or `response.in_progress`: the call was accepted, no more.

  EVERYTHING else is one, because cutting a healthy answer is worse than waiting
  for a dead one: a `data:` line we don't know or can't decode, any other line,
  `message_start` (it carries usage), a status outside 2xx, and any
  byte of an answer that is no event stream.

  ## Long lines

  `response.created` repeats the request's instructions and tools, which can be
  more than 64 KB in one line. No more than that is ever kept. Of a longer `data:`
  line the first 64 KB decide, and the rest is read past:

    * the top-level `type` is in them: it counts, as for a short line;
    * it is not: the name in the event's `event:` line counts instead. Without
      one that is on the list above, the answer has begun;
    * they are no JSON object: the answer has begun.

  The `type` wins over a name that says something else. Any other line of more than
  64 KB is a beginning.

  Lines end in `\\n` or `\\r\\n` and may be split anywhere between pieces; a
  `\\r` anywhere else is a line we don't understand, so a beginning.

  The gateway has the same rule. `test/fixtures/gateway/answer_start_examples.json`
  is the same file in both repositories and tested in both.
  """

  @max_line_bytes 65_536
  @accepted ~w(ping keepalive response.created response.queued response.in_progress)

  @typedoc """
  The `event:` name of the event that is being read, and its unfinished line, or that
  the rest of a long line is read past (and whether it ended in a `\\r` so far).
  """
  @opaque t :: {name :: String.t() | nil, binary() | {:past, boolean()}}

  @doc "Nothing was read yet."
  @spec new() :: t()
  def new, do: {nil, ""}

  @doc "The next piece of the answer."
  @spec feed(t(), pos_integer(), String.t() | nil, binary()) :: {:waiting, t()} | :begun
  def feed(state, status, content_type, data) do
    if status in 200..299 and event_stream?(content_type),
      do: scan(state, data),
      else: :begun
  end

  defp event_stream?(nil), do: false

  defp event_stream?(content_type),
    do: content_type |> String.downcase() |> String.starts_with?("text/event-stream")

  defp scan({name, unfinished}, data) do
    {more, rest} =
      case :binary.split(data, "\n") do
        [more] -> {more, nil}
        [more, rest] -> {more, rest}
      end

    case line(unfinished, more, rest != nil, name) do
      :begun -> :begun
      {:ended, name} -> scan({name, ""}, rest)
      unfinished -> {:waiting, {name, unfinished}}
    end
  end

  # `more` of the line, which ends there or not.
  defp line({:past, cr?}, more, ended?, name) do
    text = without_cr(more)

    cond do
      (cr? and more != "") or cr?(text) -> :begun
      ended? -> {:ended, name}
      true -> {:past, cr? or text != more}
    end
  end

  defp line(line, more, ended?, name) do
    room = @max_line_bytes - byte_size(line)

    cond do
      more == "" or byte_size(more) <= room or
          (byte_size(more) == room + 1 and :binary.last(more) == ?\r) ->
        short(line <> more, ended?, name)

      # It is full already, and what filled it was a `\r`.
      room < 0 ->
        :begun

      true ->
        <<first::binary-size(^room), past::binary>> = more
        line = line <> first
        if long_waiting?(line, name), do: line({:past, false}, past, ended?, name), else: :begun
    end
  end

  defp short(line, ended?, name) do
    text = without_cr(line)

    cond do
      cr?(text) -> :begun
      not ended? -> line
      true -> ended(text, name)
    end
  end

  defp ended("", _name), do: {:ended, nil}
  defp ended("event:" <> name, _name), do: {:ended, String.replace_prefix(name, " ", "")}
  defp ended(":" <> _comment, name), do: {:ended, name}
  defp ended("id:" <> _id, name), do: {:ended, name}
  defp ended("retry:" <> _ms, name), do: {:ended, name}

  defp ended("data:" <> data, name) do
    case Jason.decode(data) do
      {:ok, %{"type" => type}} when type in @accepted -> {:ended, name}
      _ -> :begun
    end
  end

  defp ended(_other, _name), do: :begun

  defp long_waiting?("data:" <> data = line, name) do
    not cr?(line) and
      case type(data) do
        {:ok, type} -> type in @accepted
        :further_on -> name in @accepted
        :none -> false
      end
  end

  defp long_waiting?(_line, _name), do: false

  defp cr?(text), do: :binary.match(text, "\r") != :nomatch

  defp without_cr(text) do
    size = byte_size(text) - 1

    case text do
      <<text::binary-size(^size), ?\r>> when size >= 0 -> text
      _ -> text
    end
  end

  # -- the top-level `type` of the JSON object that `data` is the start of ------

  # `:further_on`: not in what there is. `:none`: there is none, or no object.
  defp type(data) do
    case blank(data) do
      "{" <> rest -> member(blank(rest))
      _ -> :none
    end
  end

  defp member("\"" <> rest) do
    with {:ok, key, rest} <- string(rest),
         {:ok, rest} <- after_colon(blank(rest)) do
      if key == "type", do: type_value(rest), else: next_member(rest)
    end
  end

  defp member(""), do: :further_on
  defp member(_), do: :none

  defp after_colon(":" <> rest), do: {:ok, blank(rest)}
  defp after_colon(""), do: :further_on
  defp after_colon(_), do: :none

  defp type_value("\"" <> rest), do: with({:ok, type, _rest} <- string(rest), do: {:ok, type})
  defp type_value(""), do: :further_on
  defp type_value(_), do: :none

  defp next_member(value) do
    with {:ok, rest} <- skip(value, 0) do
      case blank(rest) do
        "," <> rest -> member(blank(rest))
        "" -> :further_on
        _ -> :none
      end
    end
  end

  # Past one value, at any depth; up to what follows it.
  defp skip("", _depth), do: :further_on

  defp skip("\"" <> rest, depth) do
    with {:ok, rest} <- past_string(rest), do: skipped(rest, depth)
  end

  defp skip(<<open, rest::binary>>, depth) when open in [?{, ?[], do: skip(rest, depth + 1)

  defp skip(<<close, _::binary>> = rest, 0) when close in [?}, ?], ?,], do: {:ok, rest}
  defp skip(<<close, rest::binary>>, depth) when close in [?}, ?]], do: skipped(rest, depth - 1)
  defp skip(<<_, rest::binary>>, depth), do: skip(rest, depth)

  defp skipped(rest, 0), do: {:ok, rest}
  defp skipped(rest, depth), do: skip(rest, depth)

  # A string whose opening quote was read: its text, and what follows it.
  defp string(rest) do
    with {:ok, after_it} <- past_string(rest) do
      size = byte_size(rest) - byte_size(after_it)

      case Jason.decode("\"" <> binary_part(rest, 0, size)) do
        {:ok, text} -> {:ok, text, after_it}
        _ -> :none
      end
    end
  end

  defp past_string("\"" <> rest), do: {:ok, rest}
  defp past_string(<<?\\, _, rest::binary>>), do: past_string(rest)
  defp past_string(<<byte, rest::binary>>) when byte != ?\\, do: past_string(rest)
  defp past_string(_), do: :further_on

  defp blank(<<byte, rest::binary>>) when byte in [?\s, ?\t], do: blank(rest)
  defp blank(rest), do: rest
end
