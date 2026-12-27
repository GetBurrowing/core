defmodule Platform.Agents.Providers.OpenAI do
  @moduledoc """
  OpenAI provider adapter for the Agent Runtime.

  Supports either:

    * raw API keys (`Authorization: Bearer <api_key>`)
    * OAuth tokens stored in `Platform.Vault` (also Bearer auth)

  The adapter currently targets the Chat Completions API, matching the
  Agent Runtime ADR for the initial OpenAI integration.
  """

  @behaviour Platform.Agents.Providers.Provider

  @api_url "https://api.openai.com/v1/chat/completions"
  @models [
    %{id: "gpt-5.4", provider: "openai", auth_mode: "oauth"},
    %{id: "gpt-5.4", provider: "openai", auth_mode: "api_key"}
  ]

  @type resolved_credentials :: %{
          token: String.t(),
          auth_mode: :oauth | :api_key,
          credential_slug: String.t() | nil
        }

  @impl true
  def chat(credentials, messages, opts \\ []) do
    with {:ok, resolved} <- resolve_credentials(credentials),
         {:ok, response} <- do_chat(resolved, messages, opts) do
      {:ok, response}
    end
  end

  @impl true
  def stream(_credentials, _messages, _opts \\ []) do
    {:error, :streaming_not_implemented}
  end

  @impl true
  def models(credentials) do
    with {:ok, resolved} <- resolve_credentials(credentials) do
      {:ok, models_for_auth_mode(resolved.auth_mode)}
    end
  end

  @impl true
  def validate_credentials(credentials) do
    with {:ok, _resolved} <- resolve_credentials(credentials) do
      :ok
    end
  end

  defp do_chat(%{auth_mode: auth_mode} = resolved, messages, opts) do
    model = Keyword.get(opts, :model, default_model(auth_mode))
    started_at = System.monotonic_time()

    body =
      %{
        "model" => model,
        "messages" => normalize_messages(messages, Keyword.get(opts, :system)),
        "max_completion_tokens" => Keyword.get(opts, :max_tokens, 2048)
      }
      |> maybe_put("temperature", Keyword.get(opts, :temperature))
      |> maybe_put("metadata", normalize_map(Keyword.get(opts, :metadata)))

    case Req.post(
           req_client(),
           [url: @api_url, json: body, headers: request_headers(resolved)] ++
             per_call_timeout(opts)
         ) do
      {:ok, %{status: 200, body: resp_body, headers: headers}} when is_map(resp_body) ->
        duration_ms = elapsed_ms(started_at)
        usage = Map.get(resp_body, "usage", %{})
        choice = first_choice(resp_body)

        emit_telemetry(
          [:platform, :agent, :model_called],
          %{
            duration_ms: duration_ms,
            input_tokens: usage["prompt_tokens"] || 0,
            output_tokens: usage["completion_tokens"] || 0
          },
          %{
            provider: "openai",
            model: resp_body["model"] || model,
            auth_mode: Atom.to_string(resolved.auth_mode),
            credential_slug: resolved.credential_slug,
            finish_reason: choice["finish_reason"],
            request_id: header_value(headers, "x-request-id")
          }
        )

        {:ok,
         %{
           content: extract_message_content(choice),
           model: resp_body["model"] || model,
           usage: usage,
           finish_reason: choice["finish_reason"],
           raw: resp_body
         }}

      {:ok, %{status: status, headers: headers, body: resp_body}} ->
        duration_ms = elapsed_ms(started_at)
        reason = normalize_http_error(status, headers, resp_body)

        emit_telemetry(
          [:platform, :agent, :model_error],
          %{duration_ms: duration_ms},
          %{
            provider: "openai",
            model: model,
            auth_mode: Atom.to_string(resolved.auth_mode),
            credential_slug: resolved.credential_slug,
            status: status,
            # A type from a fixed list or "other", never the body (task
            # 01a2b8da stage 2): an error body can echo what was sent.
            error: error_type(reason),
            request_id: header_value(headers, "x-request-id")
          }
        )

        {:error, reason}

      {:error, reason} ->
        duration_ms = elapsed_ms(started_at)

        emit_telemetry(
          [:platform, :agent, :model_error],
          %{duration_ms: duration_ms},
          %{
            provider: "openai",
            model: model,
            auth_mode: Atom.to_string(resolved.auth_mode),
            credential_slug: resolved.credential_slug,
            error: Platform.Agents.Providers.Anthropic.transport_error(reason)
          }
        )

        {:error, {:request_failed, reason}}
    end
  end

  defp resolve_credentials(credentials) when is_binary(credentials) do
    {:ok,
     %{
       token: credentials,
       auth_mode: detect_auth_mode(credentials),
       credential_slug: nil
     }}
  end

  defp resolve_credentials(credentials) when is_map(credentials) do
    cond do
      token = fetch_value(credentials, :access_token) ->
        {:ok,
         %{
           token: token,
           auth_mode: :oauth,
           credential_slug: fetch_value(credentials, :credential_slug)
         }}

      token = fetch_value(credentials, :api_key) ->
        {:ok,
         %{
           token: token,
           auth_mode: :api_key,
           credential_slug: fetch_value(credentials, :credential_slug)
         }}

      token = fetch_value(credentials, :token) ->
        auth_mode =
          credentials
          |> fetch_value(:auth_mode)
          |> normalize_auth_mode(token)

        {:ok,
         %{
           token: token,
           auth_mode: auth_mode,
           credential_slug:
             fetch_value(credentials, :credential_slug) || fetch_value(credentials, :slug)
         }}

      slug = fetch_value(credentials, :credential_slug) || fetch_value(credentials, :slug) ->
        resolve_vault_credential(slug, fetch_value(credentials, :accessor))

      true ->
        {:error, :missing_credentials}
    end
  end

  defp resolve_credentials(nil), do: {:error, :missing_credentials}
  defp resolve_credentials(_other), do: {:error, :missing_credentials}

  defp resolve_vault_credential(slug, accessor) do
    opts =
      case accessor do
        nil -> []
        value -> [accessor: value]
      end

    case Platform.Vault.get(slug, opts) do
      {:ok, raw} ->
        parse_vault_payload(raw, slug)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_vault_payload(raw, slug) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, %{"access_token" => token}} when is_binary(token) ->
        {:ok, %{token: token, auth_mode: :oauth, credential_slug: slug}}

      {:ok, %{"api_key" => token}} when is_binary(token) ->
        {:ok, %{token: token, auth_mode: :api_key, credential_slug: slug}}

      _ ->
        {:ok, %{token: raw, auth_mode: detect_auth_mode(raw), credential_slug: slug}}
    end
  end

  defp request_headers(%{token: token}) do
    [
      {"authorization", "Bearer #{token}"},
      {"content-type", "application/json"}
    ]
  end

  @doc """
  The model this adapter uses when a call passes no `:model`, for
  `auth_mode`. `Platform.AI.InstallModels.Features.default_model/2` reads the
  `:api_key` one so a saved /admin/models choice with Model left blank names
  the same model on the Test call and on the feature's real call, never an
  explicit nil (task 01a2b8da stage 5).
  """
  @spec default_model(:oauth | :api_key) :: String.t()
  def default_model(:oauth), do: "gpt-5.4"
  def default_model(:api_key), do: "gpt-5.4"

  defp models_for_auth_mode(auth_mode) do
    auth_mode = Atom.to_string(auth_mode)
    Enum.filter(@models, &(&1.auth_mode == auth_mode))
  end

  defp detect_auth_mode(token) when is_binary(token) do
    if String.starts_with?(token, "sk-"), do: :api_key, else: :oauth
  end

  defp normalize_auth_mode(nil, token), do: detect_auth_mode(token)
  defp normalize_auth_mode(value, _token) when value in [:oauth, "oauth"], do: :oauth

  defp normalize_auth_mode(value, _token) when value in [:api_key, "api_key", "api-key"],
    do: :api_key

  defp normalize_auth_mode(_value, token), do: detect_auth_mode(token)

  defp normalize_messages(messages, system_prompt) do
    system_messages =
      case normalize_system_prompt(system_prompt) do
        nil -> []
        prompt -> [%{"role" => "system", "content" => prompt}]
      end

    system_messages ++ Enum.map(messages, &normalize_message/1)
  end

  defp normalize_message(%{} = message) do
    %{}
    |> Map.put("role", normalize_role(fetch_value(message, :role) || "user"))
    |> Map.put("content", normalize_content(fetch_value(message, :content)))
    |> maybe_put_map("name", fetch_value(message, :name))
  end

  defp normalize_role(role) when is_binary(role), do: role
  defp normalize_role(role), do: to_string(role)

  defp normalize_content(content) when is_binary(content), do: content
  defp normalize_content(content) when is_list(content), do: content
  defp normalize_content(content), do: to_string(content || "")

  defp normalize_system_prompt(nil), do: nil

  defp normalize_system_prompt(prompt) when is_binary(prompt) do
    prompt = String.trim(prompt)
    if prompt == "", do: nil, else: prompt
  end

  defp normalize_system_prompt(prompt), do: to_string(prompt)

  defp normalize_map(nil), do: nil
  defp normalize_map(%{} = map), do: map
  defp normalize_map(_value), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, value) when value == %{}, do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_map(map, _key, nil), do: map
  defp maybe_put_map(map, key, value), do: Map.put(map, key, value)

  defp first_choice(resp_body) do
    resp_body
    |> Map.get("choices", [])
    |> List.first()
    |> Kernel.||(%{})
  end

  defp extract_message_content(choice) do
    case get_in(choice, ["message", "content"]) do
      content when is_binary(content) ->
        content

      parts when is_list(parts) ->
        Enum.map_join(parts, "", fn
          %{"type" => "text", "text" => text} -> text
          %{"type" => "refusal", "refusal" => text} -> text
          %{"text" => text} -> text
          other -> to_string(other || "")
        end)

      nil ->
        ""

      other ->
        to_string(other)
    end
  end

  defp normalize_http_error(429, headers, body) do
    retry_after = header_value(headers, "retry-after")
    {:rate_limited, retry_after, body}
  end

  defp normalize_http_error(status, _headers, body) when status in [401, 403] do
    {:auth_error, status, body}
  end

  defp normalize_http_error(status, _headers, body) do
    {:api_error, status, body}
  end

  @loggable_error_types ~w(invalid_request_error authentication_error permission_error
                           not_found_error rate_limit_error server_error insufficient_quota
                           tokens requests)

  @doc """
  The OpenAI `error.type` of a failed call, from a fixed list, else
  `"other"`. Never the message text. Used for telemetry.
  """
  @spec error_type(term()) :: String.t()
  def error_type({:rate_limited, _retry, body}), do: body_error_type(body)

  def error_type({tag, _status, body}) when tag in [:api_error, :auth_error],
    do: body_error_type(body)

  def error_type(_reason), do: "other"

  defp body_error_type(%{"error" => %{"type" => type}}) when type in @loggable_error_types,
    do: type

  defp body_error_type(_body), do: "other"

  defp header_value(headers, name) do
    headers
    |> Enum.find_value(fn {key, value} ->
      if String.downcase(to_string(key)) == String.downcase(name), do: value, else: nil
    end)
  end

  defp fetch_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp elapsed_ms(started_at) do
    System.monotonic_time()
    |> Kernel.-(started_at)
    |> System.convert_time_unit(:native, :millisecond)
  end

  # How long a single model call is allowed to take. DOUBLE
  # `Platform.Meetings.Countdown.countdown_seconds/0`, and that inversion
  # is load-bearing rather than accidental: a meeting-intent
  # classification running on this provider may legitimately take 31 to
  # 60 seconds, which is longer than the candidate countdown it is
  # racing. `Platform.Meetings.Candidates.claim_due/2` is what makes that
  # safe — an unclassified card is not due — and
  # `countdown_test.exs` binds the two numbers so neither can move
  # without the other being looked at. Do not raise the countdown to
  # match this; it is a human review window (product decision, 2026-08-27).
  @receive_timeout_ms 60_000

  @doc """
  The receive timeout this provider gives one model call, in ms.

  Public so the countdown that races it can assert the relationship
  rather than restate the number. See `@receive_timeout_ms`.
  """
  @spec receive_timeout_ms() :: pos_integer()
  def receive_timeout_ms, do: @receive_timeout_ms

  @doc """
  The `Req` client used for chat completions.

  Public so tests can assert on the options the adapter actually ships with;
  `:openai_req_client` overrides it wholesale for injection.
  """
  @spec req_client() :: Req.Request.t()
  def req_client do
    Application.get_env(
      :platform,
      :openai_req_client,
      Req.new(headers: [{"accept", "application/json"}], receive_timeout: @receive_timeout_ms)
    )
  end

  defp emit_telemetry(event, measurements, metadata) do
    :telemetry.execute(event, measurements, metadata)
  end

  # A per-call `:receive_timeout` opt bounds one request without changing the
  # client's default (task 01a223a2: the meeting intent classifier's 8 s).
  defp per_call_timeout(opts) do
    case Keyword.get(opts, :receive_timeout) do
      ms when is_integer(ms) and ms > 0 -> [receive_timeout: ms]
      _ -> []
    end
  end
end
