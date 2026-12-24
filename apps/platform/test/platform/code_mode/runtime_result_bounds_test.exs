defmodule Platform.CodeMode.RuntimeResultBoundsTest do
  @moduledoc """
  Task 01a299ec stage 1: a guest whose result pointer or length leaves its
  own memory ends in the ordinary `memory` error. `Wasmex.Memory.read_binary/4`
  answers `{:error, _}` for such a read, which must never reach the JSON
  decoder.

  The vendored artifact always returns a valid pointer, so each case swaps in
  a small module with the same exports and a result of its choosing.

  async: false by necessity: it replaces the node's compiled artifact.
  """

  use ExUnit.Case, async: false

  alias Platform.CodeMode.Runtime

  @key {Runtime, :compiled}
  # One wasm page: the guest's whole memory.
  @page 65_536
  @memory_error {:error, "memory", "the sandbox ran out of memory"}

  setup do
    {:ok, {engine, _module} = previous} = Runtime.compiled()
    on_exit(fn -> :persistent_term.put(@key, previous) end)
    %{engine: engine}
  end

  test "a readable result is decoded (the control for this fake guest)", %{engine: engine} do
    assert {:ok, %{result: 7}} = run(engine, 1_024, ~s({"ok":true,"result":7}))
  end

  test "a result whose bytes end outside the guest's memory is a memory error",
       %{engine: engine} do
    # The length is readable, but only 4 of the 100 bytes it promises exist.
    assert run(engine, @page - 8, 100) == @memory_error
  end

  test "a result whose length word is outside the guest's memory is a memory error",
       %{engine: engine} do
    assert run(engine, @page, nil) == @memory_error
  end

  # `result` is the JSON at `ptr`, or only the length the guest claims for it.
  defp run(engine, ptr, result) do
    data =
      case result do
        nil -> ""
        len when is_integer(len) -> data(ptr, <<len::little-32>>)
        json -> data(ptr, <<byte_size(json)::little-32, json::binary>>)
      end

    {:ok, store} = Wasmex.Store.new(nil, engine)

    {:ok, module} =
      Wasmex.Module.compile(store, """
      (module
        (memory (export "memory") 1)
        #{data}
        (func (export "_initialize"))
        (func (export "cm_alloc") (param i32) (result i32) (i32.const 4096))
        (func (export "cm_run") (param i32 i32 i32 i32 i32 i32) (result i32)
          (i32.const #{ptr})))
      """)

    :persistent_term.put(@key, {engine, module})
    Runtime.run("1", nil)
  end

  defp data(ptr, bytes) do
    escaped = for <<b <- bytes>>, into: "", do: "\\" <> Base.encode16(<<b>>, case: :lower)
    ~s[(data (i32.const #{ptr}) "#{escaped}")]
  end
end
