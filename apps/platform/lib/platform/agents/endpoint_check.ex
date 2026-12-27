defmodule Platform.Agents.EndpointCheck do
  @moduledoc """
  The OpenAI-compatible endpoint form behind "Connect your AI" (task
  01a2337d stage 4): what it accepts (`validate/1`) and the connection test
  that must pass before anything is saved (`run/3`).

  `run/3` makes ONE real request from core, `POST <base_url>/chat/completions`
  with `max_tokens: 8`, no retry, no redirect, and a 15 s connect and receive
  timeout (`config :platform, #{inspect(__MODULE__)}, timeout_ms:` shortens
  it in tests). The key rides only in that request's `Authorization` header.

  A failure is a closed atom (`t:reason/0`), and `reason_text/1` is fixed copy
  for each: nothing the endpoint sent back (body, headers, error text) and
  nothing the person typed is ever echoed, so the text is redacted by
  construction. Neither function logs.

  It does not go through `Platform.Net.GuardedFetch`: that guard is for URLs
  chosen outside the install and refuses private and loopback addresses,
  while this URL is chosen by the install's own root admin and is most often
  a model server on the same machine or network. The request is admin-only
  (the route and `ConnectAiLive`'s mount), sends nothing but the test prompt
  and the key the admin typed, and returns only a closed reason.
  """

  @type endpoint :: %{String.t() => String.t()}
  @type reason ::
          :refused
          | :timeout
          | :unresolved
          | :unreachable
          | :unauthorized
          | :not_found
          | :not_openai
          | {:status, pos_integer()}

  @timeout_ms 15_000
  @max_tokens 8
  # The agent host's own model id rule (services/agent-host/src/agents.ts
  # MODEL_ID): a model the host would refuse is refused here first.
  @model_id ~r/\A[A-Za-z0-9][A-Za-z0-9._:\/@-]{0,127}\z/

  @doc """
  The form's fields (`"base_url"`, `"model"`, `"api_key"`), trimmed and
  checked: `{:ok, endpoint, key}` with `key` nil when none was given, or
  `{:error, errors}` keyed by field. The base URL is http or https with a
  host and no userinfo (a key never rides in a URL); the model is one id the
  agent host accepts; the key is optional.
  """
  @spec validate(map()) :: {:ok, endpoint(), String.t() | nil} | {:error, %{atom() => String.t()}}
  def validate(params) when is_map(params) do
    base_url = params |> Map.get("base_url") |> trimmed()
    model = params |> Map.get("model") |> trimmed()
    key = params |> Map.get("api_key") |> trimmed()

    errors =
      %{}
      |> put_error(:base_url, base_url_error(base_url))
      |> put_error(:model, model_error(model))
      |> put_error(:api_key, key_error(key))

    if errors == %{},
      do: {:ok, %{"base_url" => base_url, "model" => model}, if(key == "", do: nil, else: key)},
      else: {:error, errors}
  end

  def validate(_params), do: validate(%{})

  @doc """
  True when `model` is one model id the agent host accepts (the same rule
  `validate/1` applies). Shared with `Platform.AI.InstallModels`.
  """
  @spec valid_model_id?(term()) :: boolean()
  def valid_model_id?(model) when is_binary(model), do: Regex.match?(@model_id, model)
  def valid_model_id?(_model), do: false

  @doc "The base-URL rule `validate/1` applies: nil when acceptable, else the message."
  @spec base_url_message(String.t()) :: String.t() | nil
  def base_url_message(url) when is_binary(url), do: base_url_error(String.trim(url))

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: ""

  defp put_error(errors, _field, nil), do: errors
  defp put_error(errors, field, message), do: Map.put(errors, field, message)

  defp base_url_error(""), do: "Enter the endpoint's base URL."

  defp base_url_error(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, userinfo: userinfo, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if is_nil(userinfo),
          do: nil,
          else: "Put the key in the API key field, not in the URL."

      _ ->
        "Use an http:// or https:// URL, for example https://models.example.com/v1."
    end
  end

  defp model_error(""), do: "Enter the model id."

  defp model_error(model) do
    if Regex.match?(@model_id, model),
      do: nil,
      else: "A model id is one word: letters, digits and . _ : / @ -"
  end

  defp key_error(""), do: nil

  defp key_error(key) do
    case Platform.Agents.NativeLogin.endpoint_key_shape(key) do
      :ok -> nil
      {:error, _} -> "That key has spaces or line breaks in it. Paste the key alone."
    end
  end

  @doc """
  Test `endpoint` with `key` (nil for none): `{:ok, %{latency_ms, reply_chars}}`
  when it answered with a chat completion, else `{:error, reason}`.
  `opts[:timeout_ms]` overrides the timeout.
  """
  @spec run(endpoint(), String.t() | nil, keyword()) ::
          {:ok, %{latency_ms: non_neg_integer(), reply_chars: non_neg_integer()}}
          | {:error, reason()}
  def run(%{"base_url" => base_url, "model" => model}, key, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, configured_timeout())
    started = System.monotonic_time(:millisecond)

    request =
      Req.new(
        url: String.trim_trailing(base_url, "/") <> "/chat/completions",
        json: %{
          model: model,
          max_tokens: @max_tokens,
          messages: [%{role: "user", content: "Reply with the word ok."}]
        },
        headers: auth_headers(key),
        retry: false,
        redirect: false,
        receive_timeout: timeout,
        connect_options: [timeout: timeout]
      )

    result =
      try do
        Req.post(request)
      rescue
        _ -> {:error, :raised}
      end

    latency = System.monotonic_time(:millisecond) - started
    classify(result, latency)
  end

  defp auth_headers(nil), do: []
  defp auth_headers(key), do: [{"authorization", "Bearer " <> key}]

  defp configured_timeout do
    case Keyword.get(Application.get_env(:platform, __MODULE__, []), :timeout_ms) do
      ms when is_integer(ms) and ms > 0 -> ms
      _ -> @timeout_ms
    end
  end

  defp classify({:ok, %Req.Response{status: 200, body: body}}, latency) do
    case reply_chars(body) do
      nil -> {:error, :not_openai}
      chars -> {:ok, %{latency_ms: latency, reply_chars: chars}}
    end
  end

  defp classify({:ok, %Req.Response{status: status}}, _latency) when status in [401, 403],
    do: {:error, :unauthorized}

  defp classify({:ok, %Req.Response{status: 404}}, _latency), do: {:error, :not_found}
  defp classify({:ok, %Req.Response{status: status}}, _latency), do: {:error, {:status, status}}

  defp classify({:error, %{reason: reason}}, _latency), do: {:error, transport(reason)}
  defp classify(_other, _latency), do: {:error, :unreachable}

  defp transport(:econnrefused), do: :refused
  defp transport(:timeout), do: :timeout
  defp transport(:nxdomain), do: :unresolved
  defp transport(_other), do: :unreachable

  # A chat completion has a `choices` list; the reply is the first choice's
  # message content (empty when a reasoning model spent its 8 tokens
  # thinking, which is still an answer).
  defp reply_chars(%{"choices" => [first | _]}) do
    case first do
      %{"message" => %{"content" => content}} when is_binary(content) -> String.length(content)
      %{"message" => %{}} -> 0
      _ -> nil
    end
  end

  defp reply_chars(_body), do: nil

  @doc "The words for a failed test. Fixed copy: nothing the endpoint or the person sent."
  @spec reason_text(reason()) :: String.t()
  def reason_text(:refused),
    do:
      "The endpoint refused the connection. Check the address and port, and that the model " <>
        "server is running."

  def reason_text(:timeout),
    do: "The endpoint didn't answer within #{div(@timeout_ms, 1000)} seconds."

  def reason_text(:unresolved), do: "That host name doesn't resolve from this server."

  def reason_text(:unreachable), do: "Burrow couldn't reach the endpoint from this server."

  def reason_text(:unauthorized),
    do: "The endpoint refused the key. Check the API key, or leave it empty if it needs none."

  def reason_text(:not_found),
    do:
      "The endpoint has no such model, or the base URL path is wrong. The base URL usually " <>
        "ends in /v1."

  def reason_text(:not_openai),
    do: "The endpoint answered, but not with an OpenAI-compatible chat completion."

  def reason_text({:status, status}), do: "The endpoint answered with HTTP #{status}."
end
