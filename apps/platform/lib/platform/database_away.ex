defmodule Platform.DatabaseAway do
  @moduledoc """
  Whether something failed because the database was away for a moment: restarting, or
  the connection to it lost. For a process that can try again later instead of ending.

      catch
        kind, reason ->
          if DatabaseAway.away?(kind, reason),
            do: try_later(),
            else: :erlang.raise(kind, reason, __STACKTRACE__)

  Everything else, a broken constraint or a missing table, is a real fault.
  """

  # admin_shutdown, crash_shutdown, cannot_connect_now
  @codes ["57P01", "57P02", "57P03"]

  @spec away?(:error | :exit | :throw, term()) :: boolean()
  # The connection went while the caller waited for one: an exit, not an exception.
  def away?(:exit, {_reason, {DBConnection.Holder, :checkout, _args}}), do: true
  def away?(:error, %DBConnection.ConnectionError{}), do: true
  def away?(:error, %Postgrex.Error{postgres: %{pg_code: code}}), do: code in @codes
  def away?(_kind, _reason), do: false
end
