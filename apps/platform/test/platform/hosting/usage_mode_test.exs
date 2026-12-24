defmodule Platform.Hosting.UsageModeTest do
  @moduledoc """
  What `/control/usage` counts (task 01a29583 stage 2): `:usage_mode`, else
  the hosting state. The real `config/runtime.exs` is evaluated, as in
  `Platform.Config.BurrowEnvFallbackTest`.

  Mutant this names: ignore the configuration -> T1 goes red.
  """

  # Mutates process-global OS env vars and application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Platform.AgentUsageFixtures, only: [link!: 1, unlink!: 0]

  alias Platform.Hosting.UsageMode

  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)
  @env "BURROW_USAGE_MODE"

  setup do
    saved = System.get_env(@env)
    System.delete_env(@env)

    on_exit(fn ->
      if saved, do: System.put_env(@env, saved), else: System.delete_env(@env)
      Application.delete_env(:platform, :usage_mode)
    end)
  end

  # What runtime.exs sets for `value` (nil = unset), applied, and its stderr.
  defp configure(value) do
    if value, do: System.put_env(@env, value), else: System.delete_env(@env)

    stderr =
      capture_io(:stderr, fn ->
        send(self(), {:config, Config.Reader.read!(@runtime_exs, env: :test)})
      end)

    assert_received {:config, config}

    case Keyword.fetch(config[:platform], :usage_mode) do
      {:ok, mode} -> Application.put_env(:platform, :usage_mode, mode)
      :error -> Application.delete_env(:platform, :usage_mode)
    end

    stderr
  end

  test "configuration beats the hosting state; unset follows it; a wrong value is ignored and named" do
    # {hosting state, its own mode}
    states = [
      {fn -> unlink!() end, :api_key},
      {fn -> link!(%{agent_credits: false, token: nil}) end, :api_key},
      {fn -> link!(%{}) end, :credits},
      {fn -> link!(%{ai_usage_suspended: true}) end, :credits},
      {fn -> link!(%{token: nil}) end, :credits}
    ]

    for {set_state, own} <- states do
      set_state.()

      refute configure(nil) =~ @env
      assert UsageMode.mode() == own

      refute configure("") =~ @env
      assert UsageMode.mode() == own

      refute configure("credits") =~ @env
      assert UsageMode.mode() == :credits

      refute configure("api_key") =~ @env
      assert UsageMode.mode() == :api_key

      assert configure("dollars") =~ @env
      assert UsageMode.mode() == own
    end
  end
end
