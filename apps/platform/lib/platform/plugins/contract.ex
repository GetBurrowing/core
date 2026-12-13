defmodule Platform.Plugins.Contract do
  @moduledoc """
  Which `Platform.Extension` callbacks a runtime plugin may implement
  (ADR 0065). Computed from the behaviour itself, so a callback added to
  `Platform.Extension` is plugin-allowed unless it is listed here as
  build-time only. The plugin skill's drift test reads `plugin_callbacks/0`.
  """

  # Read at image build time (`assets/0`) or by the migrator
  # (`migrations_path/0`); a runtime plugin has neither.
  @build_time_only [assets: 0, migrations_path: 0]

  @doc "Callbacks only a build-time module may implement."
  @spec build_time_only() :: [{atom(), arity()}]
  def build_time_only, do: @build_time_only

  @doc "Every callback a runtime plugin may implement, sorted."
  @spec plugin_callbacks() :: [{atom(), arity()}]
  def plugin_callbacks do
    Enum.sort(Platform.Extension.behaviour_info(:callbacks) -- @build_time_only)
  end

  @doc """
  The callbacks a runtime plugin MUST implement: the behaviour's required
  callbacks that are plugin-allowed. Every reader in `Platform.Extensions`
  calls these unconditionally.
  """
  @spec required_callbacks() :: [{atom(), arity()}]
  def required_callbacks do
    Enum.sort(plugin_callbacks() -- Platform.Extension.behaviour_info(:optional_callbacks))
  end
end
