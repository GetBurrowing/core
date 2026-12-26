defmodule Platform.LogShapeTest do
  use ExUnit.Case, async: true

  alias Platform.LogShape

  @sentence "Granny's pie recipe is under the blue stone"

  test "says type, size and key names" do
    assert LogShape.of(@sentence) == "string(43 bytes)"
    assert LogShape.of(%{"b" => [1, 2], a: @sentence}) == "map(a=string(43 bytes) b=list(2))"
    assert LogShape.of(%{doc: %{"x" => @sentence}}) == "map(doc=map(1 keys))"
    assert LogShape.of(nil) == "nil"
    assert LogShape.of([]) == "list(0)"
    assert LogShape.of(4711) == "integer"
    assert LogShape.of(%{pin: 4711}) == "map(pin=integer)"
  end

  test "keeps codes: atoms, and numbers inside a tuple" do
    assert LogShape.of(:timeout) == ":timeout"

    assert LogShape.of({:http_error, 429, %{"error" => @sentence}}) ==
             "{:http_error, 429, map(error=string(43 bytes))}"
  end

  test "an exception is its kind, with its reason when that is an atom" do
    assert LogShape.of(%ArgumentError{message: @sentence}) == "ArgumentError"
    assert LogShape.of(%KeyError{key: @sentence, term: %{}}) == "KeyError"
    assert LogShape.of(%Req.TransportError{reason: :timeout}) == "Req.TransportError(:timeout)"

    {:error, error} = Jason.decode(@sentence)
    assert LogShape.of(error) == "Jason.DecodeError"
  end

  test "a refused changeset: fields and rules, a database error: its code" do
    changeset =
      {%{}, %{title: :string, size: :integer}}
      |> Ecto.Changeset.cast(%{title: @sentence, size: @sentence}, [:title, :size])
      |> Ecto.Changeset.validate_length(:title, max: 3)
      |> Ecto.Changeset.add_error(:base, @sentence)

    assert LogShape.of(changeset) == "changeset(base=invalid title=length size=cast)"
    assert LogShape.of({:error, changeset}) =~ "title=length"

    assert LogShape.of(%Postgrex.Error{postgres: %{code: :undefined_table, detail: @sentence}}) ==
             "Postgrex.Error(:undefined_table)"
  end

  test "names the fixed answers of a sign-in provider" do
    answer = %{"error" => "invalid_grant", "error_description" => @sentence}

    assert LogShape.of({:http_error, 400, answer}) ==
             "{:http_error, 400, map(error=invalid_grant error_description=string(43 bytes))}"

    assert LogShape.of(%{error: "login_required"}) == "map(error=login_required)"
  end

  test "names no other answer, and no such word anywhere else" do
    for error <- ["invalid_grant for Al", "INVALID_GRANT", "invalid_grants", @sentence] do
      assert LogShape.of(%{"error" => error}) == "map(error=string(#{byte_size(error)} bytes))"
    end

    assert LogShape.of(%{"note" => "invalid_grant"}) == "map(note=string(13 bytes))"
    assert LogShape.of("invalid_grant") == "string(13 bytes)"
  end

  test "a key that is no name is only counted" do
    assert LogShape.of(%{@sentence => 1, 7 => 2, "ok" => 3}) == "map(ok=integer +2 keys)"
    many = Map.new(1..25, &{"key#{&1}", &1})
    assert LogShape.of(many) =~ "+5 keys)"
  end

  test "never holds the text, however it is wrapped, and never raises" do
    deep = {@sentence, {[@sentence], {%{@sentence => @sentence}, {@sentence, {@sentence}}}}}

    for term <- [
          deep,
          [@sentence | @sentence],
          %{a: deep},
          MapSet.new([@sentence]),
          {:EXIT, self(), make_ref(), fn -> @sentence end},
          <<1::3>>,
          <<255, 254>>,
          1.5
        ] do
      shape = LogShape.of(term)
      assert is_binary(shape)
      refute shape =~ "pie"
    end
  end
end
