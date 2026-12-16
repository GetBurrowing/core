defmodule Platform.Plugins.SchemaErrors do
  @moduledoc """
  The one formatting of JSON Schema validation errors for runtime plugins
  (ADR 0065). `Platform.Plugins.Store` reports a record that fails its
  collection's schema with these strings, and `Platform.Plugins.ToolCalls`
  reports a declared tool's invalid arguments with them, so an agent and a
  plugin author read the same `"<path>: <message>"` shape.
  """

  @doc """
  One `ExJsonSchema.Validator` error as text: `"<path>: <message>"`, or the
  bare message for an error at the root (`"#"`).
  """
  @spec format({String.t(), String.t()} | term()) :: String.t()
  def format({message, "#"}), do: message
  def format({message, path}), do: "#{path}: #{message}"
  def format(other), do: inspect(other)

  @doc """
  Validates `value` against the resolved or raw JSON `schema`; returns `:ok`
  or `{:error, messages}` with every error formatted by `format/1`.

  A missing required property is reported AT that property's path, one
  message per property (`"#/summary: Required property summary was not
  present."`), not at the object holding it, so a caller reading the path
  learns which field to add.
  """
  @spec validate(ExJsonSchema.Schema.Root.t() | map(), term()) :: :ok | {:error, [String.t()]}
  def validate(schema, value) do
    case ExJsonSchema.Validator.validate(schema, value, error_formatter: false) do
      :ok -> :ok
      {:error, errors} -> {:error, Enum.flat_map(errors, &messages/1)}
    end
  end

  defp messages(%ExJsonSchema.Validator.Error{
         error: %ExJsonSchema.Validator.Error.Required{missing: missing} = error,
         path: path
       }) do
    for property <- missing do
      format({to_string(%{error | missing: [property]}), child_path(path, property)})
    end
  end

  defp messages(%ExJsonSchema.Validator.Error{error: error, path: path}),
    do: [format({to_string(error), path})]

  defp messages(other), do: [format(other)]

  defp child_path("#", property), do: "#/" <> property
  defp child_path(path, property), do: path <> "/" <> property
end
