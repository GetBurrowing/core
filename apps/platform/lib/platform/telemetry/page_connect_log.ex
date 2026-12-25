defmodule Platform.Telemetry.PageConnectLog do
  @moduledoc """
  Writes one info line for every successful connect of the LiveView socket,
  on both transports, so connections can be counted by transport and by kind
  of client from the app log alone. Task 01a2ad34 stage 1.

  ## The line

      page_connect transport=<websocket|longpoll> client=<app|phone|computer> n=<1..999> mark=<12 lowercase hex>

  Fields in that fixed order, single spaces, nothing else. `transport` and
  `client` are always present. `n` and `mark` are each left out, key and
  value together, when the page did not send a valid one. The shortest line
  is `page_connect transport=websocket client=computer`.

    * `mark` is connect param `pc_mark`, kept only when it is exactly twelve
      lowercase hex characters. It is never trimmed, lowered or cut to fit.
    * `n` is connect param `pc_n`, kept only when it is one to six digits (or
      an integer) with a value of 1 or more. A value above 999 is written
      as 999.
    * `client` is decided by `client/2`.

  ## The one place

  A handler on `[:phoenix, :socket_connected]`, which `Phoenix.Socket`
  emits for every socket on both transports. It writes only when the socket
  is `Phoenix.LiveView.Socket` and the connect succeeded.

  ## What is never in the line

  The user agent decides between `phone` and `computer` and connect param
  `pc_shell` decides `app`, but neither is ever interpolated: every value
  written is either one of a fixed set of literals, a count this module
  parsed into an integer, or a mark that matched its pattern in full. No
  user id, no session value, no address, no path and no other param can
  reach the line. The handler does not read the session or the peer data of
  the connect at all.

  Phoenix's own `CONNECTED TO` line prints every connect param as it always
  has. That line is Phoenix's and is not changed here.

  ## Never crash

  `:telemetry` detaches a handler that raises, VM-wide. Every path is
  rescued and returns `:ok`. A failing handler could not fail the connect
  either way, because `:telemetry` catches it; what would be lost is the
  line, for every later connect. `Platform.Telemetry.HandlerGuardian`
  re-attaches this handler if that ever happens.
  """

  require Logger

  @handler_id "platform-page-connect-log"
  @event [:phoenix, :socket_connected]

  # The largest count written. A page that has opened its connection more
  # often than this reads `n=999`.
  @max_n 999

  # User agent fragments that mean "a phone". Case sensitive on purpose.
  @phone_marks ["Mobi", "Android", "iPhone", "iPod"]

  @doc "Attach the handler. Idempotent."
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach(@handler_id, @event, &__MODULE__.handle_event/4, %{}) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc "Detach the handler."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler_id)

  @doc "The id this handler attaches under."
  @spec handler_id() :: String.t()
  def handler_id, do: @handler_id

  @doc false
  def handle_event(_event, _measurements, metadata, _config) do
    case line(metadata) do
      nil -> :ok
      line -> Logger.info(line)
    end

    :ok
  rescue
    error ->
      # Only the exception's module name: nothing a client sent may reach the
      # log through this path either.
      Logger.warning("[PageConnectLog] line not written: #{inspect(error.__struct__)}")
      :ok
  catch
    kind, _reason ->
      Logger.warning("[PageConnectLog] line not written: #{inspect(kind)}")
      :ok
  end

  @doc """
  The kind of client, from connect param `pc_shell` and the user agent.
  Returns `"app"`, `"phone"` or `"computer"`. First match wins:

    1. `"app"` when `shell` is exactly the binary `"app"`. Any other value
       (another spelling, a list, a map) is ignored as if absent.
    2. `"computer"` when the user agent is not a binary, or is empty.
    3. `"phone"` when the user agent contains `Mobi`, `Android`, `iPhone` or
       `iPod`.
    4. `"computer"` otherwise.

  `app` is a self-report by the page (it says it runs inside the native
  app's shell) and can be claimed falsely. It is for counting only; nothing
  may ever branch on it.

  Unknown counts as `computer`: scripts, bots and test clients carry no
  phone mark, and putting unknowns into `phone` would inflate the class the
  log exists to measure. Two known limits follow from the rule. An iPad
  that asks for desktop pages sends a desktop user agent, so it also lands
  in `computer`. And a page of the app still running a script from before
  it sent `pc_shell` reads `phone`.

  Neither argument is ever part of the result.
  """
  @spec client(term(), term()) :: String.t()
  def client("app", _user_agent), do: "app"

  def client(_shell, user_agent) when is_binary(user_agent) and user_agent != "" do
    if String.contains?(user_agent, @phone_marks), do: "phone", else: "computer"
  end

  def client(_shell, _user_agent), do: "computer"

  defp line(%{user_socket: Phoenix.LiveView.Socket, result: :ok, transport: transport} = metadata)
       when transport in [:websocket, :longpoll] do
    params = params(metadata)

    IO.iodata_to_binary([
      "page_connect transport=",
      transport(transport),
      " client=",
      client(Map.get(params, "pc_shell"), user_agent(metadata)),
      count(Map.get(params, "pc_n")),
      mark(Map.get(params, "pc_mark"))
    ])
  end

  defp line(_metadata), do: nil

  defp transport(:websocket), do: "websocket"
  defp transport(:longpoll), do: "longpoll"

  defp params(%{params: params}) when is_map(params), do: params
  defp params(_metadata), do: %{}

  # The only key of `connect_info` this module reads.
  defp user_agent(%{connect_info: %{user_agent: user_agent}}), do: user_agent
  defp user_agent(_metadata), do: nil

  defp count(n) when is_integer(n) and n >= 1, do: [" n=", Integer.to_string(min(n, @max_n))]

  defp count(n) when is_binary(n) do
    if Regex.match?(~r/\A[0-9]{1,6}\z/, n), do: count(String.to_integer(n)), else: []
  end

  defp count(_n), do: []

  defp mark(mark) when is_binary(mark) do
    if Regex.match?(~r/\A[0-9a-f]{12}\z/, mark), do: [" mark=", mark], else: []
  end

  defp mark(_mark), do: []
end
