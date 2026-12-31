defmodule PlatformWeb.PhxValueValueGuardTest do
  @moduledoc """
  No element may send its choice as `phx-value-value` alone (task 01a2b37e).

  On a click the LiveView client builds the params from the `phx-value-*`
  attributes and then sets the key `value` to the element's own `.value`. For a
  button without a `value` attribute that is `""`, so the handler gets an empty
  string from every real browser, while LiveViewTest, which does not run that
  code, sends what the template says. The setting for another install's mentions
  could not be saved because of it, with every test green.

  Name the key after what it holds (`phx-value-setting`), or give the element
  the same `value` as well.
  """

  use ExUnit.Case, async: true

  @apps Path.expand("../../..", __DIR__)

  test "no template in any app sends phx-value-value without a value attribute" do
    files = Path.wildcard(Path.join(@apps, "*/lib/**/*.{ex,heex}"))
    assert length(files) > 1_000

    trapped =
      for file <- files, line <- trapped(File.read!(file)) do
        "#{Path.relative_to(file, @apps)}:#{line}"
      end

    assert trapped == []
  end

  test "the check sees the trap, and the two ways out" do
    assert trapped("""
           <button
             type="button"
             data-value={value}
             phx-value-value={value}
           >
             <input value="other" />
           </button>
           """) == [4]

    assert trapped("<button phx-click=\"go\" phx-value-value={@v}>Go</button>") == [1]
    assert trapped("<button phx-value-value={@v} value={@v}>Go</button>") == []

    assert trapped("""
           <button
             phx-value-value={value}
             value={value}
           >
           """) == []

    assert trapped("<button phx-value-setting={@v}>Go</button>") == []
    assert trapped("# never `phx-value-value`: the client overwrites it") == []
  end

  # The numbers of the lines that hold the attribute in a tag with no `value`
  # attribute. The formatter puts a tag on one line, or its opening, each
  # attribute and the closing `>` on lines of their own.
  defp trapped(source) do
    lines = source |> String.split("\n") |> Enum.with_index(1)

    for {line, number} <- lines,
        line =~ ~r/(^|\s)phx-value-value=/,
        not Enum.any?(tag(lines, line, number), &(&1 =~ ~r/(^|\s)value=/)),
        do: number
  end

  defp tag(lines, line, number) do
    if line =~ ~r/<[\w.]/ do
      [line]
    else
      {before, rest} = lines |> Enum.map(&elem(&1, 0)) |> Enum.split(number)

      attributes_above =
        before |> Enum.reverse() |> Enum.take_while(&(not (&1 =~ ~r/<[\w.]/)))

      attributes_above ++ Enum.take_while(rest, &(not (&1 =~ ~r/^\s*\/?>/)))
    end
  end
end
