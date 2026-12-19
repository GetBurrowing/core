defmodule Platform.Meetings.ConfigEnabledTest do
  # Task 01a28642 stage 1: one meetings switch. `MEETINGS_ENABLED` unset or
  # blank follows the call server (`Platform.Meetings.enabled?/0`); any set
  # value other than "true" is off. async: false — this mutates System env
  # and the :platform app env, both global to the VM.
  use ExUnit.Case, async: false

  alias Platform.Meetings.Config

  @complete_livekit [
    url: "wss://livekit.example.test",
    api_key: "test-key",
    api_secret: "test-secret"
  ]

  describe "resolve/2" do
    for {env, livekit, expected} <- [
          {"true", true, true},
          {"true", false, true},
          {nil, true, true},
          {nil, false, false},
          {"", true, true},
          {"   ", true, true},
          {"", false, false},
          {"false", true, false},
          {"0", true, false},
          {"off", true, false},
          {"TRUE", true, false}
        ] do
      test "#{inspect(env)} with livekit_complete?=#{livekit} -> #{expected}" do
        assert Config.resolve(unquote(env), unquote(livekit)) == unquote(expected)
      end
    end
  end

  describe "enabled?/0 with no injected :meetings_enabled" do
    setup do
      saved_flag = Application.fetch_env(:platform, :meetings_enabled)
      saved_livekit = Application.fetch_env(:platform, :livekit)
      saved_env = System.get_env("MEETINGS_ENABLED")

      on_exit(fn ->
        restore_app_env(:meetings_enabled, saved_flag)
        restore_app_env(:livekit, saved_livekit)

        if saved_env,
          do: System.put_env("MEETINGS_ENABLED", saved_env),
          else: System.delete_env("MEETINGS_ENABLED")
      end)

      Application.delete_env(:platform, :meetings_enabled)
      System.delete_env("MEETINGS_ENABLED")
      :ok
    end

    test "unset variable + complete LiveKit -> on, and the boot flag agrees" do
      Application.put_env(:platform, :livekit, @complete_livekit)

      assert Platform.Meetings.enabled?()
      assert Config.enabled?() == true
      assert Platform.Application.boot_flag(:platform, :meetings_enabled, false) == true
    end

    test "unset variable + LiveKit missing its api_secret -> off (fail-closed)" do
      Application.put_env(:platform, :livekit, Keyword.delete(@complete_livekit, :api_secret))

      refute Platform.Meetings.enabled?()
      assert Config.enabled?() == false
      assert Platform.Application.boot_flag(:platform, :meetings_enabled, false) == false
    end

    test "explicit MEETINGS_ENABLED=false + complete LiveKit -> off (operator off wins)" do
      Application.put_env(:platform, :livekit, @complete_livekit)
      System.put_env("MEETINGS_ENABLED", "false")

      assert Platform.Meetings.enabled?()
      assert Config.enabled?() == false
      assert Platform.Application.boot_flag(:platform, :meetings_enabled, false) == false
    end
  end

  defp restore_app_env(key, {:ok, value}), do: Application.put_env(:platform, key, value)
  defp restore_app_env(key, :error), do: Application.delete_env(:platform, key)
end
