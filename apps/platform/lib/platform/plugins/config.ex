defmodule Platform.Plugins.Config do
  @moduledoc """
  Where runtime plugins are read from (ADR 0065).

  `config :platform, :plugins_dir`, set in `config/runtime.exs` from the
  `PLATFORM_PLUGINS_DIR` environment variable. Unset or empty means runtime
  plugins are OFF: no directory is read and no status is recorded. Read per
  call, so a test can set it with `Application.put_env/3`.
  """

  @env_var "PLATFORM_PLUGINS_DIR"

  @doc "The name of the environment variable that switches runtime plugins on."
  @spec env_var() :: String.t()
  def env_var, do: @env_var

  @doc "The plugins directory, or `nil` when runtime plugins are off."
  @spec plugins_dir() :: String.t() | nil
  def plugins_dir do
    case Application.get_env(:platform, :plugins_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end

  @doc "Whether runtime plugins are on for this install."
  @spec enabled?() :: boolean()
  def enabled?, do: plugins_dir() != nil
end
