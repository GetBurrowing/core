defmodule Platform.Agents.Providers.AnthropicTest do
  use Platform.DataCase, async: false

  alias Platform.Agents.Providers.Anthropic
  alias Platform.Vault

  setup do
    Req.Test.stub(:anthropic_provider_test, fn conn ->
      send(self(), {:anthropic_request, conn})

      Req.Test.json(conn, %{
        "id" => "msg_test_123",
        "model" => "claude-sonnet-4-6",
        "stop_reason" => "end_turn",
        "usage" => %{"input_tokens" => 11, "output_tokens" => 7},
        "content" => [
          %{"type" => "text", "text" => "hello from claude"}
        ]
      })
    end)

    Application.put_env(
      :platform,
      :anthropic_req_client,
      Req.new(plug: {Req.Test, :anthropic_provider_test})
    )

    on_exit(fn ->
      Application.delete_env(:platform, :anthropic_req_client)
    end)

    :ok
  end

  describe "chat/3" do
    test "uses the verified Anthropic OAuth headers for raw oauth tokens" do
      assert {:ok, response} =
               Anthropic.chat(
                 %{"access_token" => "sk-ant-oat01-test-token"},
                 [%{"role" => "user", "content" => "hi"}],
                 system: "system prompt"
               )

      assert response.content == "hello from claude"
      assert response.stop_reason == "end_turn"
      assert response.usage == %{"input_tokens" => 11, "output_tokens" => 7}

      assert_receive {:anthropic_request, conn}
      headers = Map.new(conn.req_headers)

      assert conn.request_path == "/v1/messages"
      assert headers["authorization"] == "Bearer sk-ant-oat01-test-token"
      assert headers["anthropic-version"] == "2023-06-01"

      assert headers["anthropic-beta"] ==
               "claude-code-20250219,oauth-2025-04-20,fine-grained-tool-streaming-2025-05-14"

      assert headers["user-agent"] == "claude-cli/2.1.62"
      assert headers["x-app"] == "cli"
      assert headers["anthropic-dangerous-direct-browser-access"] == "true"
      assert headers["content-type"] == "application/json"
    end

    test "loads oauth credentials from Platform.Vault by slug" do
      slug = "anthropic-oauth-#{System.unique_integer([:positive, :monotonic])}"

      {:ok, _} =
        Vault.put(
          slug,
          :oauth2,
          Jason.encode!(%{
            "access_token" => "sk-ant-oat01-vault-token",
            "refresh_token" => "refresh-token",
            "provider" => "anthropic"
          }),
          provider: "anthropic",
          scope: {:platform, nil}
        )

      assert {:ok, response} =
               Anthropic.chat(
                 %{credential_slug: slug, accessor: {:platform, nil}},
                 [%{role: "user", content: "hello"}],
                 system: "vault-backed"
               )

      assert response.content == "hello from claude"

      assert_receive {:anthropic_request, conn}
      headers = Map.new(conn.req_headers)
      assert headers["authorization"] == "Bearer sk-ant-oat01-vault-token"
    end

    test "uses x-api-key auth for raw API keys" do
      assert {:ok, response} =
               Anthropic.chat(
                 %{"api_key" => "sk-ant-api-test"},
                 [%{"role" => "user", "content" => "hi"}],
                 system: "system prompt"
               )

      assert response.content == "hello from claude"

      assert_receive {:anthropic_request, conn}
      headers = Map.new(conn.req_headers)

      assert headers["x-api-key"] == "sk-ant-api-test"
      assert headers["anthropic-version"] == "2023-06-01"
      assert headers["anthropic-beta"] == "fine-grained-tool-streaming-2025-05-14"
      refute Map.has_key?(headers, "authorization")
    end
  end

  # The request body Anthropic actually receives, decoded. Haiku 5.5 and the
  # other newer models 400 on any sampling parameter (and on thinking types
  # they do not allow), so these assert on the wire body, not on opts.
  describe "request body: sampling allowlist and think: false" do
    setup do
      Req.Test.stub(:anthropic_body_test, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(self(), {:anthropic_body, Jason.decode!(raw)})

        Req.Test.json(conn, %{
          "model" => "m",
          "stop_reason" => "end_turn",
          "content" => [%{"type" => "text", "text" => "ok"}]
        })
      end)

      Application.put_env(
        :platform,
        :anthropic_req_client,
        Req.new(plug: {Req.Test, :anthropic_body_test})
      )

      :ok
    end

    defp body_for(opts) do
      assert {:ok, _} =
               Anthropic.chat(
                 %{"api_key" => "sk-ant-api-test"},
                 [%{"role" => "user", "content" => "hi"}],
                 opts
               )

      assert_receive {:anthropic_body, body}
      body
    end

    test "claude-haiku-5-5: no sampling params; think: false sends thinking disabled" do
      body =
        body_for(
          model: "claude-haiku-5-5",
          temperature: 0.3,
          top_p: 0.9,
          top_k: 5,
          max_tokens: 256,
          think: false
        )

      assert body["model"] == "claude-haiku-5-5"
      refute Map.has_key?(body, "temperature")
      refute Map.has_key?(body, "top_p")
      refute Map.has_key?(body, "top_k")
      assert body["thinking"] == %{"type" => "disabled"}
      refute Map.has_key?(body, "output_config")
      assert body["max_tokens"] == 256
    end

    test "claude-sonnet-4-5-20250929 (the api-key default): unchanged, temperature sent, no thinking" do
      body = body_for(model: "claude-sonnet-4-5-20250929", temperature: 0.2, think: false)

      assert body["temperature"] == 0.2
      refute Map.has_key?(body, "thinking")
      refute Map.has_key?(body, "output_config")

      # And with no model at all the adapter default behaves the same.
      body = body_for(temperature: 0.2)
      assert body["model"] == "claude-sonnet-4-5-20250929"
      assert body["temperature"] == 0.2
      refute Map.has_key?(body, "thinking")
    end

    test "claude-haiku-4-5: temperature still sent" do
      body = body_for(model: "claude-haiku-4-5", temperature: 0.3)
      assert body["temperature"] == 0.3
    end

    test "claude-opus-4-8: no temperature" do
      body = body_for(model: "claude-opus-4-8", temperature: 0.0)
      refute Map.has_key?(body, "temperature")
    end

    test "claude-opus-5-5: no temperature; think: false is low effort, never thinking disabled" do
      body = body_for(model: "claude-opus-5-5", temperature: 0.0, think: false)

      refute Map.has_key?(body, "temperature")
      refute Map.has_key?(body, "thinking")
      assert body["output_config"] == %{"effort" => "low"}
    end

    test "without think: false nothing about thinking is sent" do
      body = body_for(model: "claude-haiku-5-5")
      refute Map.has_key?(body, "thinking")
      refute Map.has_key?(body, "output_config")
    end

    test "sampling_allowed?/1 is an allowlist: older families yes, newer and unknown no" do
      for model <- ~w(claude-3-5-haiku-20241022 claude-3-opus-20240229 claude-opus-4-6
                      claude-sonnet-4-6 claude-haiku-4-5 claude-haiku-4-5-20251001
                      claude-sonnet-4-5 claude-sonnet-4-5-20250929) do
        assert Anthropic.sampling_allowed?(model), model
      end

      for model <- ~w(claude-opus-4-7 claude-opus-4-8 claude-sonnet-5 claude-opus-5
                      claude-opus-5-5 claude-sonnet-5-5 claude-haiku-5-5 claude-fable-5-2
                      claude-mythos-1 claude-something-new claude-sonnet-4-6-extra) do
        refute Anthropic.sampling_allowed?(model), model
      end

      refute Anthropic.sampling_allowed?(nil)
    end
  end

  describe "small_cap_opts/1" do
    test "adds think: false and raises max_tokens to the floor, keeping a larger cap" do
      assert Anthropic.small_cap_floor() == 1024

      opts = Anthropic.small_cap_opts(max_tokens: 256, temperature: 0.0, model: "m")
      assert Keyword.get(opts, :think) == false
      assert Keyword.get(opts, :max_tokens) == 1024
      assert Keyword.get(opts, :temperature) == 0.0
      assert Keyword.get(opts, :model) == "m"

      assert Keyword.get(Anthropic.small_cap_opts(max_tokens: 4096), :max_tokens) == 4096
      assert Keyword.get(Anthropic.small_cap_opts([]), :max_tokens) == 1024
    end
  end

  describe "response parsing" do
    defp stub_response(body) do
      Req.Test.stub(:anthropic_parse_test, fn conn -> Req.Test.json(conn, body) end)

      Application.put_env(
        :platform,
        :anthropic_req_client,
        Req.new(plug: {Req.Test, :anthropic_parse_test})
      )
    end

    defp chat! do
      Anthropic.chat(%{"api_key" => "sk-ant-api-test"}, [%{"role" => "user", "content" => "hi"}],
        model: "claude-haiku-5-5"
      )
    end

    test "content [thinking, text] yields the text" do
      stub_response(%{
        "stop_reason" => "end_turn",
        "content" => [
          %{"type" => "thinking", "thinking" => "THINKING-SENTINEL", "signature" => "x"},
          %{"type" => "text", "text" => "the answer"}
        ]
      })

      assert {:ok, %{content: "the answer"}} = chat!()
    end

    test "stop_reason max_tokens after thinking and no text: empty content, stop_reason kept" do
      stub_response(%{
        "stop_reason" => "max_tokens",
        "content" => [%{"type" => "thinking", "thinking" => "...", "signature" => "x"}]
      })

      assert {:ok, %{content: "", stop_reason: "max_tokens"}} = chat!()
    end
  end

  describe "error_type/1" do
    test "only a fixed list of Anthropic error types, everything else is other" do
      body = fn type -> %{"type" => "error", "error" => %{"type" => type, "message" => "m"}} end

      assert Anthropic.error_type({:api_error, 400, body.("invalid_request_error")}) ==
               "invalid_request_error"

      assert Anthropic.error_type({:auth_error, 401, body.("authentication_error")}) ==
               "authentication_error"

      assert Anthropic.error_type({:rate_limited, "5", body.("rate_limit_error")}) ==
               "rate_limit_error"

      assert Anthropic.error_type({:api_error, 529, body.("overloaded_error")}) ==
               "overloaded_error"

      assert Anthropic.error_type({:api_error, 400, body.("sk-ant-api03-leak")}) == "other"
      assert Anthropic.error_type({:api_error, 400, "plain text body"}) == "other"
      assert Anthropic.error_type(:timeout) == "other"
    end
  end

  describe "models/1 and validate_credentials/1" do
    test "returns the oauth model catalog for oauth credentials" do
      assert {:ok, models} = Anthropic.models(%{"access_token" => "sk-ant-oat01-test-token"})
      assert Enum.map(models, & &1.id) == ["claude-sonnet-4-6", "claude-opus-4-6"]
      assert :ok = Anthropic.validate_credentials(%{"access_token" => "sk-ant-oat01-test-token"})
    end

    test "returns an error when credentials are missing" do
      assert {:error, :missing_credentials} = Anthropic.models(%{})
      assert {:error, :missing_credentials} = Anthropic.validate_credentials(nil)
    end

    test "streaming reports not implemented for now" do
      assert {:error, :streaming_not_implemented} =
               Anthropic.stream(%{"access_token" => "sk-ant-oat01-test-token"}, [], [])
    end
  end
end
