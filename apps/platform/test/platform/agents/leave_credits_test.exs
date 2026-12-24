defmodule Platform.Agents.LeaveCreditsTest do
  @moduledoc """
  Every way an agent leaves agent credits ends the same (task 01a29eec): the
  setting is gone, no relay key is stored, the key it held is refused without a
  gateway call, and its next start holds only what that way needs. Each with
  credits on and with credits off, because leaving must not depend on them.

  The pages that offer these ways are in
  `PlatformWeb.ControlCenter.LeaveCreditsLiveTest`.

  Mutants these name:

    * M16 `NativeAgents.set_endpoint/2` keeps credits -> "T15 own endpoint, on
      an agent that has the engine already";
    * M17 `NativeAgents.set_harness/2` keeps credits -> T16.
  """
  use Platform.DataCase, async: false

  import Platform.LeaveCreditsFixtures

  alias Platform.AgentHost
  alias Platform.AgentHost.{FakeHost, LoginCode}
  alias Platform.Agents.{Burrow, Character, NativeAgents, NativeLogin}

  @endpoint_key "fake-endpoint-key"
  @endpoint %{"base_url" => "https://models.example.com/v1", "model" => "fake"}

  # {test name, way, the models it applies to}
  @ways [
    {"own login", :own_login, ["fake-claude", "fake-gpt"]},
    {"connect an agent you run", :own_agent, ["fake-claude", "fake-gpt"]},
    {"own API key", :own_key, ["fake-claude"]},
    {"Claude plan sign-in", :claude_plan, ["fake-claude"]},
    {"T15 own endpoint", :own_endpoint, ["fake-claude", "fake-gpt"]},
    {"T15 own endpoint, on an agent that has the engine already", :endpoint_only,
     ["fake-claude"]},
    {"T16 another engine", :other_engine, ["fake-claude", "fake-gpt"]},
    {"a provider with the same engine", :same_provider, ["fake-claude", "fake-gpt"]},
    {"a provider with another engine", :other_provider, ["fake-claude", "fake-gpt"]}
  ]

  setup do
    leave_credits_setup()
  end

  for {name, way, models} <- @ways, model <- models, credits <- [:on, :off] do
    test "#{name} (#{model}, credits #{credits})", %{admin: admin} do
      {agent, old_key} = agent!(unquote(way), admin, unquote(model))
      if unquote(credits) == :off, do: credits_off!()

      leave!(unquote(way), admin, agent)

      assert_off_credits(agent)
      assert_refused_everywhere(old_key)
      expected = expected_env(unquote(way))
      assert NativeLogin.start_env(Repo.reload!(agent)) == expected
      # What its process was last started with, where the way starts it.
      for {_event, env} <- Enum.take(pushed_starts(agent), -1), do: assert(env == expected)

      credits_on!()
      assert_refused_everywhere(old_key)
      assert NativeLogin.start_env(Repo.reload!(agent)) == expected
    end
  end

  test "the engine an agent has already is no switch: it keeps credits", %{admin: admin} do
    {agent, key} = running_credits_agent!(admin)
    assert {:ok, _runtime} = NativeAgents.set_harness(agent, "claude_code")
    assert_on_credits(agent, key)
  end

  # ── The ways ────────────────────────────────────────────────────────

  # Connecting is for an agent that has not connected yet.
  defp agent!(way, admin, model) when way in [:own_login, :own_agent] do
    agent = credits_character!(admin, model)
    {agent, start_and_stop!(agent)}
  end

  defp agent!(_way, admin, model), do: running_credits_agent!(admin, model, "Burrow")

  defp leave!(:own_login, admin, agent),
    do: {:ok, _} = Character.connect(agent, %{id: admin.id}, :native)

  defp leave!(:own_agent, admin, agent),
    do: {:ok, _} = Character.connect(agent, %{id: admin.id}, :federate)

  defp leave!(:own_key, admin, agent),
    do: :ok = NativeLogin.put_api_key(admin.id, agent, own_key())

  defp leave!(:claude_plan, admin, agent) do
    {:ok, _url} = AgentHost.claude_login_start(admin, agent)
    {:ok, code} = LoginCode.new(FakeHost.claude_login_code())
    {:ok, _} = AgentHost.claude_login_submit(admin, agent, code)
  end

  defp leave!(:own_endpoint, admin, _agent),
    do: {:ok, _} = Burrow.connect_endpoint(admin.id, @endpoint, @endpoint_key)

  defp leave!(:endpoint_only, admin, agent) do
    runtime = NativeAgents.get_managed_runtime(agent)
    runtime |> Ecto.Changeset.change(harness: "openai_compatible") |> Repo.update!()
    {:ok, _runtime} = NativeAgents.set_endpoint(agent, @endpoint)
    :ok = NativeLogin.put_endpoint_key(admin.id, agent, @endpoint_key)
  end

  defp leave!(:other_engine, _admin, agent),
    do: {:ok, _runtime} = NativeAgents.set_harness(agent, other(agent))

  defp leave!(:same_provider, admin, agent),
    do: {:ok, _} = Burrow.ensure(admin.id, Burrow.harness(agent))

  defp leave!(:other_provider, admin, agent),
    do: {:ok, _} = Burrow.ensure(admin.id, other(agent))

  defp other(agent), do: if(Burrow.harness(agent) == "codex", do: "claude_code", else: "codex")

  defp expected_env(:own_key), do: %{"ANTHROPIC_API_KEY" => own_key()}

  defp expected_env(way) when way in [:own_endpoint, :endpoint_only],
    do: %{NativeLogin.endpoint_key_env() => @endpoint_key}

  defp expected_env(_way), do: %{}
end
