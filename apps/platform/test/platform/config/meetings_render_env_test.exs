defmodule Platform.Config.MeetingsRenderEnvTest do
  @moduledoc """
  Task 01a223a2 stage 2: `config/runtime.exs` reads the installer's
  non-secret MEETINGS_* render names into `config :platform,
  :meetings_rendered`, the map `Platform.Meetings.Readiness.rendered/0`
  reads. Unset MEETINGS_TRANSCRIPTION leaves the key unset (an install
  rendered before stage 2).

  Evaluates the real runtime.exs under a controlled environment, like
  `Platform.Config.MeetingsIntentEnvTest`, so a regression in the file
  itself is what fails here.
  """

  # Mutates process-global OS env vars.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  @names ~w(MEETINGS_TRANSCRIPTION MEETINGS_TRANSCRIPTION_OFF_REASON
            MEETINGS_TRANSCRIPTION_REDUCED_REASON MEETINGS_STT_PRIMARY MEETINGS_STT_BACKUP
            MEETINGS_STT_PRIMARY_BASE_URL MEETINGS_STT_BACKUP_BASE_URL MEETINGS_STT_PRIMARY_KEY
            MEETINGS_TURN BURROW_CLOUD_URL BURROW_CLOUD_LINK_TOKEN
            MEETINGS_STT_CUSTOMER_BASE_URL MEETINGS_STT_CUSTOMER_API_KEY)

  setup do
    saved = Map.new(@names, &{&1, System.get_env(&1)})
    Enum.each(@names, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    :ok
  end

  defp read_platform(env) do
    Enum.each(env, fn {name, value} -> System.put_env(name, value) end)

    capture_io(:stderr, fn ->
      config = Config.Reader.read!(@runtime_exs, env: :test)
      send(self(), {:platform, Keyword.get(config, :platform, [])})
    end)

    assert_received {:platform, platform}
    platform
  end

  test "nothing set: the key is absent" do
    refute Keyword.has_key?(read_platform(%{}), :meetings_rendered)
  end

  test "a hosted primary with the local backup" do
    platform =
      read_platform(%{
        "MEETINGS_TRANSCRIPTION" => "on",
        "MEETINGS_STT_PRIMARY" => "hosted",
        "MEETINGS_STT_BACKUP" => "local",
        "MEETINGS_STT_PRIMARY_BASE_URL" => "https://stt.example.test/v1",
        "MEETINGS_STT_PRIMARY_KEY" => "present",
        "MEETINGS_TURN" => "off"
      })

    assert Keyword.fetch!(platform, :meetings_rendered) == %{
             transcription: "on",
             off_reason: nil,
             reduced_reason: nil,
             stt_primary: "hosted",
             stt_backup: "local",
             stt_primary_base_url: "https://stt.example.test/v1",
             stt_backup_base_url: nil,
             stt_primary_key: "present",
             turn: "off"
           }
  end

  test "device mode carries its reduced reason, and Readiness reads it as reduced" do
    platform =
      read_platform(%{
        "MEETINGS_TRANSCRIPTION" => " device ",
        "MEETINGS_TRANSCRIPTION_REDUCED_REASON" => "local_speech_tier_too_small",
        "MEETINGS_STT_PRIMARY" => "none",
        "MEETINGS_STT_BACKUP" => "none"
      })

    rendered = Keyword.fetch!(platform, :meetings_rendered)
    assert rendered.transcription == "device"
    assert rendered.reduced_reason == "local_speech_tier_too_small"

    previous = Application.fetch_env(:platform, :meetings_rendered)
    Application.put_env(:platform, :meetings_rendered, rendered)

    try do
      assert %{state: :reduced, reason: :local_speech_tier_too_small} =
               Platform.Meetings.Readiness.pieces().transcription_primary
    after
      case previous do
        {:ok, value} -> Application.put_env(:platform, :meetings_rendered, value)
        :error -> Application.delete_env(:platform, :meetings_rendered)
      end
    end
  end

  # Task 01a22918 stage 1: the Burrow Cloud link and the relay's own key.
  test "nothing hosted set: no link and no own key" do
    platform = read_platform(%{})
    refute Keyword.has_key?(platform, :burrow_cloud_link)
    refute Keyword.has_key?(platform, :meetings_stt_customer)
  end

  test "the link needs both names" do
    refute Keyword.has_key?(
             read_platform(%{"BURROW_CLOUD_URL" => "https://cloud.env.test"}),
             :burrow_cloud_link
           )
  end

  test "the link and the own key are read" do
    platform =
      read_platform(%{
        "BURROW_CLOUD_URL" => "https://cloud.env.test",
        "BURROW_CLOUD_LINK_TOKEN" => "link-env-test",
        "MEETINGS_STT_CUSTOMER_BASE_URL" => "https://own.env.test/v1",
        "MEETINGS_STT_CUSTOMER_API_KEY" => "own-env-test"
      })

    assert Keyword.fetch!(platform, :burrow_cloud_link) ==
             [url: "https://cloud.env.test", token: "link-env-test"]

    assert Keyword.fetch!(platform, :meetings_stt_customer) ==
             %{base_url: "https://own.env.test/v1", api_key: "own-env-test"}
  end
end
