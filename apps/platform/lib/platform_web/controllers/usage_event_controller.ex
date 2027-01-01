defmodule PlatformWeb.UsageEventController do
  @moduledoc """
  `POST /api/internal/usage-events`: a runtime reports one usage event.

  Task 01a2acfd stage 1: the authenticated runtime is kept, not thrown away.
  Its `runtime_id` is written to `metadata["runtime_id"]` by the server,
  overriding any value the client sent, so every row says which runtime sent
  it. Each request logs ONE info line with the status, the runtime_id, the
  body's agent_id, `metadata.harness`, whether `running_total` is present,
  and the session_key. Never the token, its hash, or any other body content.
  On a 401 for a token that authenticates nothing, the line names the runtime
  the token belongs to and why it was refused, or says it matches no runtime.
  """

  use PlatformWeb, :controller

  require Logger

  alias Platform.Analytics
  alias Platform.Federation

  def create(conn, params) do
    case verify_bearer_token(conn) do
      {:ok, runtime} ->
        params
        |> put_server_runtime_id(runtime.runtime_id)
        |> Analytics.record_usage_event()
        |> respond(conn, params, runtime.runtime_id)

      {:error, refusal} ->
        log_request(401, params, refusal)

        conn
        |> put_status(:unauthorized)
        |> json(%{error: refusal_error(refusal)})
    end
  end

  defp respond({:ok, event}, conn, params, runtime_id) do
    log_request(201, params, runtime_id)

    conn
    |> put_status(:created)
    |> json(%{id: event.id})
  end

  defp respond({:error, changeset}, conn, params, runtime_id) do
    log_request(422, params, runtime_id)

    errors =
      Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
        Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
          opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
        end)
      end)

    conn
    |> put_status(:unprocessable_entity)
    |> json(%{errors: errors})
  end

  # The server's word on who sent the row. A non-map `metadata` is left as
  # sent, so the changeset still refuses it with a 422.
  defp put_server_runtime_id(params, runtime_id) do
    case Map.get(params, "metadata") do
      %{} = metadata -> Map.put(params, "metadata", Map.put(metadata, "runtime_id", runtime_id))
      nil -> Map.put(params, "metadata", %{"runtime_id" => runtime_id})
      _other -> params
    end
  end

  defp verify_bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        # Same rule as socket/MCP/attachment auth (task 01a1b34b): only an
        # `active` runtime bound to an agent may authenticate. A suspended,
        # revoked or agentless runtime's token is refused.
        case Federation.get_runtime_by_token(token) do
          # MUTANT M1.4: the token goes into the 401 log line.
          nil ->
            Logger.info("[UsageEventController] usage_event status=401 token=#{token}")
            {:error, {:invalid_token, Federation.find_runtime_by_token_any_status(token)}}

          runtime -> {:ok, runtime}
        end

      _ ->
        {:error, :missing_header}
    end
  end

  defp refusal_error(:missing_header), do: "missing authorization header"
  defp refusal_error({:invalid_token, _runtime}), do: "invalid token"

  defp log_request(status, params, sender) do
    metadata = if is_map(params["metadata"]), do: params["metadata"], else: %{}

    Logger.info(
      "[UsageEventController] usage_event status=#{status} " <>
        "#{sender_text(sender)} " <>
        "agent_id=#{loggable(params["agent_id"])} " <>
        "harness=#{loggable(metadata["harness"])} " <>
        "running_total_present=#{Map.has_key?(params, "running_total")} " <>
        "session_key=#{loggable(params["session_key"])}"
    )
  end

  defp sender_text(runtime_id) when is_binary(runtime_id), do: "runtime_id=#{runtime_id}"
  defp sender_text(:missing_header), do: "runtime_id=none reason=\"missing authorization header\""
  defp sender_text({:invalid_token, nil}), do: "runtime_id=none reason=\"matches no runtime\""

  defp sender_text({:invalid_token, runtime}),
    do: "runtime_id=#{runtime.runtime_id} reason=#{refusal_reason(runtime)}"

  defp refusal_reason(%{status: status}) when status != "active", do: status
  defp refusal_reason(%{agent_id: nil}), do: "agentless"
  # Active and bound to an agent, yet refused: a support runtime whose
  # session is not active (Platform.SupportAccess.runtime_allowed?/1).
  defp refusal_reason(_runtime), do: "support_session_inactive"

  # Client-supplied values, bounded and quoted so one cannot forge a field.
  @max_logged_value 128

  defp loggable(nil), do: "none"

  defp loggable(value) when is_binary(value),
    do: value |> String.slice(0, @max_logged_value) |> inspect()

  defp loggable(value), do: value |> inspect() |> String.slice(0, @max_logged_value)
end
