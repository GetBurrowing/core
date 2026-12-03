defmodule PlatformWeb.ConnectAiEndpointTest do
  @moduledoc """
  The OpenAI-compatible endpoint option of `/setup/connect-ai` (task 01a2337d
  stage 4), driven against the dev stand-in agent host
  (`Platform.AgentHost.FakeHost`) and a REAL local HTTP stub: a Bandit
  server on a loopback port that answers `POST /v1/chat/completions` as the
  test says (core has no Bypass dependency; this is the same thing with the
  server it already ships). Every connection test is one real request over a
  real socket; "refused" is a port nothing listens on, "timeout" a stub that
  answers after the configured timeout. No model server is used.

  Mutants these name:

    * Save without a passing test-connection -> "Save is refused until a
      test of exactly these values passed, and nothing is stored";
    * render the key in the form (a `value` on the key field, or the key in
      any text) -> "the key never reaches the page, a log line or a flash";
    * offer the option on a hosted install -> "a hosted, credit-plan install
      is not offered the endpoint";
    * map a harness back to the wrong option -> "an install already on an
      endpoint opens on it".
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions

  alias Platform.AgentHost.{FakeHost, Reconciler}
  alias Platform.Agents.{AgentRuntime, Burrow, NativeAgents, NativeLogin}
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.VaultFixtures

  defmodule Stub do
    @moduledoc false
    # An OpenAI-compatible chat-completions endpoint, scripted per test.
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: opts

    @impl true
    def call(%Plug.Conn{method: "POST", path_info: ["v1", "chat", "completions"]} = conn, opts) do
      {:ok, body, conn} = read_body(conn)

      send(
        opts[:test],
        {:stub_request, get_req_header(conn, "authorization"), Jason.decode!(body)}
      )

      case Agent.get(opts[:mode], & &1) do
        :ok ->
          json(conn, 200, %{
            "id" => "c1",
            "object" => "chat.completion",
            "choices" => [
              %{"index" => 0, "message" => %{"role" => "assistant", "content" => "ok!"}}
            ]
          })

        :unauthorized ->
          json(conn, 401, %{"error" => %{"message" => "bad key ECHOED-BODY-TEXT"}})

        :no_model ->
          json(conn, 404, %{"error" => %{"message" => "model ECHOED-BODY-TEXT not found"}})

        :slow ->
          Process.sleep(1_500)
          json(conn, 200, %{"choices" => []})
      end
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp json(conn, status, body) do
      conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
    end
  end

  @canary "CANARYENDPOINTKEY" <> String.duplicate("q", 24) <> "TAIL01a2337d"
  @model "stub-model-1"

  setup %{conn: conn} do
    fake = start_supervised!({FakeHost, report_after_ms: 0})
    assert_eventually(fn -> Reconciler.host_pid() == fake end, 3_000)
    admin = VaultFixtures.admin!()

    {:ok, mode} = Agent.start_link(fn -> :ok end)

    server =
      start_supervised!(
        {Bandit,
         plug: {Stub, test: self(), mode: mode},
         scheme: :http,
         ip: :loopback,
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    previous = Application.get_env(:platform, Platform.Agents.EndpointCheck)
    Application.put_env(:platform, Platform.Agents.EndpointCheck, timeout_ms: 500)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, Platform.Agents.EndpointCheck, previous),
        else: Application.delete_env(:platform, Platform.Agents.EndpointCheck)

      GatewayStub.reset()
    end)

    %{
      conn: Plug.Test.init_test_session(conn, %{"current_user_id" => admin.id}),
      admin: admin,
      mode: mode,
      base_url: "http://127.0.0.1:#{port}/v1",
      port: port
    }
  end

  defp open_endpoint(conn) do
    {:ok, view, _html} = live(conn, ~p"/setup/connect-ai")
    view |> element("#connect-ai-endpoint-link") |> render_click()
    view
  end

  defp submit(view, action, fields) do
    html =
      view
      |> form("#connect-ai-endpoint-form", endpoint: fields)
      |> render_submit(%{"action" => action})

    if action == "test", do: render_async(view, 3_000), else: html
  end

  defp fields(ctx, overrides \\ %{}),
    do: Map.merge(%{base_url: ctx.base_url, model: @model, api_key: @canary}, overrides)

  test "self-hosted: a quiet link opens the form; the key field has no value", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/setup/connect-ai")

    assert has_element?(
             view,
             "button#connect-ai-endpoint-link",
             "Use your own model server instead?"
           )

    refute has_element?(view, "#connect-ai-endpoint-link.btn")
    refute has_element?(view, "#provider-panel-openai_compatible")
    # Not one of the radio choices.
    refute has_element?(view, "#connect-ai-option-openai_compatible")

    view |> element("#connect-ai-endpoint-link") |> render_click()

    assert has_element?(view, "#provider-panel-openai_compatible #connect-ai-endpoint-form")
    assert has_element?(view, "#connect-ai-endpoint-base-url[name='endpoint[base_url]']")
    assert has_element?(view, "#connect-ai-endpoint-model[name='endpoint[model]']")
    assert has_element?(view, "#connect-ai-endpoint-key[type=password][name='endpoint[api_key]']")
    refute has_element?(view, "#connect-ai-endpoint-key[value]")

    assert has_element?(
             view,
             "#connect-ai-endpoint-test[name=action][value=test]",
             "Test connection"
           )

    assert has_element?(view, "#connect-ai-endpoint-save[name=action][value=save][disabled]")
    refute has_element?(view, "#connect-ai-endpoint-link")
  end

  test "validation: http(s) only, no userinfo, a model id; nothing is requested",
       %{
         conn: conn
       } = ctx do
    view = open_endpoint(conn)

    html = submit(view, "test", fields(ctx, %{base_url: "ftp://models.example.com/v1"}))
    assert html =~ "Use an http:// or https:// URL"

    html = submit(view, "test", fields(ctx, %{base_url: "http://me:secret@127.0.0.1/v1"}))
    assert html =~ "Put the key in the API key field, not in the URL."
    refute html =~ "me:secret"

    html = submit(view, "test", fields(ctx, %{model: "  "}))
    assert html =~ "Enter the model id."

    html = submit(view, "test", fields(ctx, %{api_key: "two words"}))
    assert html =~ "That key has spaces or line breaks in it."

    refute_received {:stub_request, _, _}
  end

  test "a passing test shows latency and the reply length, from one real request",
       %{conn: conn} = ctx do
    view = open_endpoint(conn)

    # Surrounding spaces are trimmed.
    html = submit(view, "test", fields(ctx, %{base_url: "  " <> ctx.base_url <> "/  "}))

    assert_received {:stub_request, ["Bearer " <> @canary], body}
    assert body["model"] == @model
    assert body["max_tokens"] == 8
    refute_received {:stub_request, _, _}

    assert has_element?(view, "#connect-ai-endpoint-passed")
    assert html =~ ~r/The model answered in \d+ ms \(3 characters\)/
    refute has_element?(view, "#connect-ai-endpoint-save[disabled]")
    refute html =~ @canary
  end

  test "an endpoint that needs no key is tested with no Authorization header",
       %{conn: conn} = ctx do
    view = open_endpoint(conn)
    submit(view, "test", fields(ctx, %{api_key: ""}))
    assert_received {:stub_request, [], _body}
    assert has_element?(view, "#connect-ai-endpoint-passed")
  end

  describe "a failing test shows a redacted reason" do
    test "refused", %{conn: conn} = ctx do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, closed_port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)

      view = open_endpoint(conn)
      html = submit(view, "test", fields(ctx, %{base_url: "http://127.0.0.1:#{closed_port}/v1"}))

      assert has_element?(view, "#connect-ai-endpoint-failed[data-reason=refused]")
      assert html =~ "The endpoint refused the connection."
      assert has_element?(view, "#connect-ai-endpoint-save[disabled]")
    end

    test "timeout", %{conn: conn, mode: mode} = ctx do
      Agent.update(mode, fn _ -> :slow end)
      view = open_endpoint(conn)
      html = submit(view, "test", fields(ctx))

      assert has_element?(view, "#connect-ai-endpoint-failed[data-reason=timeout]")
      assert html =~ "didn&#39;t answer within 15 seconds"
    end

    test "401", %{conn: conn, mode: mode} = ctx do
      Agent.update(mode, fn _ -> :unauthorized end)
      view = open_endpoint(conn)
      html = submit(view, "test", fields(ctx))

      assert has_element?(view, "#connect-ai-endpoint-failed[data-reason=unauthorized]")
      assert html =~ "The endpoint refused the key."
      # Nothing the endpoint sent is echoed.
      refute html =~ "ECHOED-BODY-TEXT"
      refute html =~ @canary
    end

    test "404 model", %{conn: conn, mode: mode} = ctx do
      Agent.update(mode, fn _ -> :no_model end)
      view = open_endpoint(conn)
      html = submit(view, "test", fields(ctx))

      assert has_element?(view, "#connect-ai-endpoint-failed[data-reason=not_found]")
      assert html =~ "The endpoint has no such model"
      refute html =~ "ECHOED-BODY-TEXT"
    end
  end

  test "Save is refused until a test of exactly these values passed, and nothing is stored",
       %{conn: conn, mode: mode} = ctx do
    view = open_endpoint(conn)
    harness_before = Burrow.harness(Burrow.get())

    # No test at all.
    html = submit(view, "save", fields(ctx))
    assert html =~ "Run Test connection first. Nothing is saved until the test passes."

    # A failed test.
    Agent.update(mode, fn _ -> :unauthorized end)
    submit(view, "test", fields(ctx))
    html = submit(view, "save", fields(ctx))
    assert html =~ "Run Test connection first."

    # A passing test of OTHER values.
    Agent.update(mode, fn _ -> :ok end)
    submit(view, "test", fields(ctx))
    html = submit(view, "save", fields(ctx, %{model: "another-model"}))
    assert html =~ "The settings changed since the last test. Test the connection again."
    html = submit(view, "save", fields(ctx, %{api_key: @canary <> "x"}))
    assert html =~ "The settings changed since the last test."

    # Nothing moved: no Burrow on the endpoint, no endpoint, no key.
    agent = Burrow.get()
    assert Burrow.harness(agent) == harness_before
    refute Burrow.harness(agent) == "openai_compatible"
    refute NativeLogin.endpoint_key_set?(agent)
    assert AgentRuntime.endpoint(NativeAgents.get_managed_runtime(agent)) == nil
  end

  test "test, then save: Burrow runs on the endpoint; the key never reaches the page, a log line or a flash",
       %{conn: conn} = ctx do
    previous_level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous_level) end)

    log =
      capture_log([level: :debug], fn ->
        view = open_endpoint(conn)
        htmls = [submit(view, "test", fields(ctx))]
        htmls = [submit(view, "save", fields(ctx)) | htmls]

        agent = Burrow.get()
        assert Burrow.harness(agent) == "openai_compatible"

        assert AgentRuntime.endpoint(NativeAgents.get_managed_runtime(agent)) == %{
                 "base_url" => ctx.base_url,
                 "model" => @model
               }

        # Positive control: the key WAS used and stored.
        assert NativeLogin.endpoint_key_set?(agent)
        assert NativeLogin.start_env(agent) == %{NativeLogin.endpoint_key_env() => @canary}

        # The fake host runs an openai_compatible agent whose start carried the endpoint.
        assert_eventually(fn -> has_element?(view, "#connect-ai-getting-started") end, 3_000)

        assert has_element?(
                 view,
                 "#connect-ai-endpoint-connected",
                 "Connected to #{@model} at 127.0.0.1:#{ctx.port}"
               )

        html = render(view)

        for h <- [html | htmls] do
          refute h =~ @canary
          refute h =~ "TAIL01a2337d"
        end

        refute has_element?(view, "#connect-ai-endpoint-key[value]")
        assert Phoenix.Flash.get(:sys.get_state(view.pid).socket.assigns.flash, :info) == nil
        assert Phoenix.Flash.get(:sys.get_state(view.pid).socket.assigns.flash, :error) == nil
        refute inspect(:sys.get_state(view.pid).socket.assigns) =~ @canary
      end)

    # The log was captured at debug (positive control: something was logged).
    assert log != ""
    refute log =~ @canary
    refute log =~ "TAIL01a2337d"
  end

  test "an install already on an endpoint opens on it, with the endpoint but never the key",
       %{conn: conn, admin: admin} = ctx do
    {:ok, agent} =
      Burrow.connect_endpoint(admin.id, %{"base_url" => ctx.base_url, "model" => @model}, @canary)

    assert_eventually(fn -> Burrow.running?(agent) end, 3_000)

    {:ok, view, html} = live(conn, ~p"/setup/connect-ai")
    assert has_element?(view, "#connect-ai-endpoint-connected", "Connected to #{@model}")
    refute html =~ @canary

    # Opened with the endpoint condition, the form shows what is saved.
    :ok = FakeHost.set_condition(agent.id, :endpoint_unreachable)
    assert_eventually(fn -> has_element?(view, "#provider-panel-openai_compatible") end, 3_000)
    assert has_element?(view, "#connect-ai-endpoint-base-url[value='#{ctx.base_url}']")
    assert has_element?(view, "#connect-ai-endpoint-model[value='#{@model}']")
    refute has_element?(view, "#connect-ai-endpoint-key[value]")

    assert has_element?(
             view,
             "#connect-ai-endpoint-unreachable",
             "can't reach its model endpoint"
           )

    refute render(view) =~ @canary
  end

  test "a sandbox that cannot be created says why and what would change it",
       %{conn: conn, admin: admin} = ctx do
    {:ok, agent} =
      Burrow.connect_endpoint(admin.id, %{"base_url" => ctx.base_url, "model" => @model}, nil)

    assert_eventually(fn -> Burrow.running?(agent) end, 3_000)
    :ok = FakeHost.set_condition(agent.id, :sandbox_unavailable)

    {:ok, view, _html} = live(conn, ~p"/setup/connect-ai")
    assert_eventually(fn -> has_element?(view, "#connect-ai-failed") end, 3_000)
    html = render(view)

    assert html =~ "can&#39;t create the per-agent sandbox Burrow runs in"
    assert html =~ "Can&#39;t mount proc on /newroot/proc"
    assert html =~ "This kind of agent runs on full-machine installs."
    refute html =~ "stopped unexpectedly"
    refute has_element?(view, "#connect-ai-connected")
  end

  describe "a hosted, credit-plan install" do
    setup do
      GatewayStub.set(GatewayStub.linked())
      :ok
    end

    test "is not offered the endpoint", %{conn: conn} = ctx do
      refute PlatformWeb.ConnectAiLive.endpoint_offered?()

      {:ok, view, _html} = live(conn, ~p"/setup/connect-ai")
      refute has_element?(view, "#connect-ai-endpoint-link")
      # The other options are unchanged.
      assert has_element?(view, "#connect-ai-option-codex")
      assert has_element?(view, "#connect-ai-api-key-link")

      # Forged events are refused server-side and request nothing.
      render_hook(view, "show_endpoint", %{})
      refute has_element?(view, "#provider-panel-openai_compatible")

      render_hook(view, "endpoint_submit", %{
        "action" => "test",
        "endpoint" => %{"base_url" => ctx.base_url, "model" => @model, "api_key" => @canary}
      })

      refute_receive {:stub_request, _, _}, 200
      refute Burrow.harness(Burrow.get()) == "openai_compatible"
    end

    test "with credits off or suspended is still hosted" do
      GatewayStub.set(GatewayStub.linked(%{agent_credits: false}))
      refute PlatformWeb.ConnectAiLive.endpoint_offered?()
      GatewayStub.set(GatewayStub.linked(%{ai_usage_suspended: true}))
      refute PlatformWeb.ConnectAiLive.endpoint_offered?()
      GatewayStub.reset()
      assert PlatformWeb.ConnectAiLive.endpoint_offered?()
    end
  end
end
