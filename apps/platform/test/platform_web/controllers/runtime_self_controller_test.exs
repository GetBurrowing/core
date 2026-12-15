defmodule PlatformWeb.RuntimeSelfControllerTest do
  @moduledoc """
  `GET /api/runtime/self` (task 01a27a49): a runtime token reads exactly its
  own runtime's `runtime_id`, `agent_id` and `owner_user_id`, and nothing else.
  """
  use PlatformWeb.ConnCase, async: false

  alias Platform.Agents.AgentRuntime
  alias Platform.PrototypeFixtures
  alias Platform.Repo

  @path "/api/runtime/self"

  defp create_runtime(attrs \\ %{}) do
    raw_token = AgentRuntime.generate_token()

    attrs =
      attrs
      |> Map.put_new_lazy(:owner_user_id, fn -> PrototypeFixtures.user!().id end)
      |> Map.put_new_lazy(:agent_id, fn -> PrototypeFixtures.agent!().id end)

    runtime =
      %AgentRuntime{}
      |> AgentRuntime.changeset(
        Map.merge(
          %{
            runtime_id: "self-rt-#{System.unique_integer([:positive])}",
            auth_token_hash: AgentRuntime.hash_token(raw_token),
            status: "active",
            display_name: "Self Runtime",
            metadata: %{"note" => "never returned"}
          },
          attrs
        )
      )
      |> Repo.insert!()

    {runtime, raw_token}
  end

  defp get_self(conn, token, path \\ @path) do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> get(path)
  end

  describe "an active runtime bound to an agent" do
    test "gets 200 with exactly runtime_id, agent_id and owner_user_id", %{conn: conn} do
      {runtime, token} = create_runtime()

      body = conn |> get_self(token) |> json_response(200)

      assert body == %{
               "runtime_id" => runtime.runtime_id,
               "agent_id" => runtime.agent_id,
               "owner_user_id" => runtime.owner_user_id
             }

      assert body |> Map.keys() |> Enum.sort() == ["agent_id", "owner_user_id", "runtime_id"]
      refute Map.has_key?(body, "status")
      refute Map.has_key?(body, "auth_token_hash")
      refute Map.has_key?(body, "metadata")
      refute Map.has_key?(body, "display_name")
    end

    test "a second runtime's token gets the second owner, and ?runtime_id= is ignored",
         %{conn: conn} do
      {first, first_token} = create_runtime()
      {second, second_token} = create_runtime()

      refute first.owner_user_id == second.owner_user_id

      body = conn |> get_self(second_token) |> json_response(200)
      assert body["owner_user_id"] == second.owner_user_id
      assert body["runtime_id"] == second.runtime_id

      body =
        build_conn()
        |> get_self(second_token, @path <> "?runtime_id=" <> first.runtime_id)
        |> json_response(200)

      assert body["owner_user_id"] == second.owner_user_id
      assert body["runtime_id"] == second.runtime_id
      assert body["agent_id"] == second.agent_id

      body = build_conn() |> get_self(first_token) |> json_response(200)
      assert body["owner_user_id"] == first.owner_user_id
    end
  end

  describe "an orphaned owner" do
    # `agent_runtimes.owner_user_id` is NOT NULL today, so no row reaches the
    # plug without one. The controller still renders a missing owner as
    # null rather than crashing; this drives the action directly with the
    # assign the plug would set.
    test "renders owner_user_id as null", %{conn: conn} do
      runtime = %AgentRuntime{
        runtime_id: "self-rt-orphan",
        agent_id: Ecto.UUID.generate(),
        owner_user_id: nil,
        status: "active"
      }

      body =
        conn
        |> Phoenix.Controller.put_format("json")
        |> Plug.Conn.assign(:runtime, runtime)
        |> PlatformWeb.RuntimeSelfController.show(%{})
        |> json_response(200)

      assert body == %{
               "runtime_id" => "self-rt-orphan",
               "agent_id" => runtime.agent_id,
               "owner_user_id" => nil
             }
    end
  end

  describe "refused with 401" do
    test "no authorization header", %{conn: conn} do
      assert conn |> get(@path) |> response(401)
    end

    test "a wrong token", %{conn: conn} do
      {_runtime, _token} = create_runtime()
      assert conn |> get_self(AgentRuntime.generate_token()) |> response(401)
    end

    test "a pending runtime", %{conn: conn} do
      {_runtime, token} = create_runtime(%{status: "pending"})
      assert conn |> get_self(token) |> response(401)
    end

    test "an active runtime with no agent", %{conn: conn} do
      {_runtime, token} = create_runtime(%{agent_id: nil})
      assert conn |> get_self(token) |> response(401)
    end
  end
end
