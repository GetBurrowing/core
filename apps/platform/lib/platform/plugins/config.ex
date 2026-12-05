defmodule Platform.Plugins.Config do
  @moduledoc """
  Where runtime plugins are read from (ADR 0065).

  Two settings, both read per call so a test can set them with
  `Application.put_env/3`:

    * `config :platform, :plugins_dir` is the raw value of the
      `PLATFORM_PLUGINS_DIR` environment variable, copied as-is by
      `config/runtime.exs` (outside the test env);
    * `config :platform, :plugins_default_dir` is the directory used when
      the variable is unset. `config/runtime.exs` sets it for prod releases
      only, to `/data/platform/plugins`. Dev and test never set it.

  How `plugins_dir/0` decides:

    * `off` (case-insensitive, surrounding whitespace ignored) means runtime
      plugins are OFF: no directory is read and no status is recorded. This
      is the only way to switch them off on a prod release;
    * any other non-empty value is the plugins directory;
    * unset or empty means the default directory: ON in a prod release, OFF
      in dev and test (no default). Empty counts as unset, not as off,
      because systemd `Environment=X=` and compose `X: ""` are how those
      tools express "unset" (see the head of `config/runtime.exs`).
  """

  @env_var "PLATFORM_PLUGINS_DIR"
  @off_value "off"

  @doc "The name of the environment variable that sets the plugins directory."
  @spec env_var() :: String.t()
  def env_var, do: @env_var

  @doc "The value of `env_var/0` that switches runtime plugins off."
  @spec off_value() :: String.t()
  def off_value, do: @off_value

  @doc "The plugins directory, or `nil` when runtime plugins are off."
  @spec plugins_dir() :: String.t() | nil
  def plugins_dir do
    case setting() do
      :off -> nil
      :unset -> default_dir()
      {:dir, dir} -> dir
    end
  end

  @doc "Whether runtime plugins are on for this install."
  @spec enabled?() :: boolean()
  def enabled?, do: plugins_dir() != nil

  @doc """
  Why runtime plugins are off, naming the setting and never a path:
  `"PLATFORM_PLUGINS_DIR is set to off"` when switched off explicitly,
  `"PLATFORM_PLUGINS_DIR is not set"` when unset with no default (dev, test).
  """
  @spec off_reason() :: String.t()
  def off_reason do
    case setting() do
      :off -> "#{@env_var} is set to #{@off_value}"
      _ -> "#{@env_var} is not set"
    end
  end

  defp setting do
    case Application.get_env(:platform, :plugins_dir) do
      value when is_binary(value) ->
        case value |> String.trim() |> String.downcase() do
          "" -> :unset
          @off_value -> :off
          _ -> {:dir, value}
        end

      _ ->
        :unset
    end
  end

  defp default_dir do
    case Application.get_env(:platform, :plugins_default_dir) do
      dir when is_binary(dir) and dir != "" -> dir
      _ -> nil
    end
  end
end
