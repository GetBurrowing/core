defmodule Platform.SupportAccess.ContractTest do
  @moduledoc """
  The vendor-side contract (task 01a232d8 stage 3, ADR 0064):
  `test/fixtures/support_access/support_grant_contract.json` is the file the
  vendor's support system tests its grant client against. Every value in it
  is asserted here against core's implementation, and a request built
  exactly as the vendor client builds it is accepted, so neither side can
  drift without a red test on this one.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.SupportAccessFixtures

  alias Platform.SupportAccess.Config
  alias Platform.SupportAccess.Grant

  @fixture Path.expand("../../fixtures/support_access/support_grant_contract.json", __DIR__)

  setup ctx do
    ctx = setup_support_access(ctx)
    set_enabled!(true)
    Map.put(ctx, :contract, @fixture |> File.read!() |> Jason.decode!())
  end

  test "prefix, header, limits and every refusal status match", %{contract: c} do
    assert c["prefix"] == Grant.prefix()
    assert c["signature_header"] == Grant.signature_header()
    assert c["max_validity_s"] == Config.max_validity_s()
    assert c["max_duration_s"] == Config.max_duration_s()

    for %{"reason" => reason, "status" => status} <- c["refusals"] do
      assert Grant.status_for(String.to_existing_atom(reason)) == status, reason
    end

    for {action, spec} <- c["actions"] do
      assert spec["prefix"] == Grant.action_prefix(String.to_existing_atom(action))
    end
  end

  test "a grant built as the vendor client builds it opens an agent session over HTTP",
       %{contract: c} = ctx do
    now = System.os_time(:second)

    # BurrowCloud.Support.Grant.agent_body/4's shape, field for field.
    body = %{
      "install_id" => install_id(),
      "kind" => "agent",
      "operator" => %{"name" => "Support agent", "email" => "support-agent@cloud.test"},
      "duration_s" => 7200,
      "nonce" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
      "issued_at" => now,
      "expires_at" => now + 120,
      "invitation" => %{
        "id" => Ecto.UUID.generate(),
        "owner_email" => "owner@install.test",
        "invited_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }

    # `kid` is added by the signer (`sign/2` here, the vendor's signer there).
    assert Enum.sort(Map.keys(Map.put(body, "kid", "k")) -- c["agent_fields"]) ==
             Enum.sort(c["required_fields"])

    assert Enum.sort(Map.keys(body["invitation"])) == Enum.sort(c["invitation_fields"])

    {raw, headers} = sign(body, ctx)
    conn = post_raw(c["path"], raw, headers)
    assert conn.status == c["success_status"]
    response = Jason.decode!(conn.resp_body)
    assert Enum.sort(Map.keys(response)) == Enum.sort(c["agent_response_fields"])

    # The same request without its invitation: the refusal reason verbatim.
    no_inv = body |> Map.delete("invitation") |> Map.put("nonce", "n-" <> body["nonce"])
    {raw, headers} = sign(no_inv, ctx)
    conn = post_raw(c["path"], raw, headers)
    assert conn.status == 403
    assert Jason.decode!(conn.resp_body) == %{"error" => "invitation_required"}

    # End, then record, over HTTP with the vendor's body shapes.
    for {action, extra} <- [{"record", %{}}, {"end", %{"reason" => "time_limit"}}] do
      spec = c["actions"][action]
      body = action_body(response["session_id"], extra)

      assert Enum.sort(Map.keys(Map.put(body, "kid", "k"))) ==
               Enum.sort(spec["required_fields"])

      {raw, headers} = sign_action(String.to_existing_atom(action), body, ctx)
      conn = post_raw(spec["path"], raw, headers)
      assert conn.status == spec["success_status"], conn.resp_body

      assert Enum.sort(Map.keys(Jason.decode!(conn.resp_body))) ==
               Enum.sort(spec["response_fields"])
    end
  end

  defp post_raw(path, raw, headers) do
    Enum.reduce(headers, build_conn(), fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> post(path, raw)
  end
end
