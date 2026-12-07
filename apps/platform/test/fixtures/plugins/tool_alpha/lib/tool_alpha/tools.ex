defmodule Plugins.ToolAlpha.Tools do
  @moduledoc false

  alias Platform.Plugins.Store

  def save(args, ctx) do
    key = ctx.owner_key || "none"

    case Store.put("tool_alpha", "saved", key, Map.put(args, "by", "alpha")) do
      {:ok, record} -> {:ok, %{"saved" => record.id}}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  def slow(_args, _ctx) do
    Process.sleep(5_000)
    {:ok, %{}}
  end

  def boom(_args, _ctx), do: raise("exploded on purpose")

  def refuse(_args, _ctx), do: {:error, "cannot do that"}

  def big(_args, _ctx), do: {:ok, %{"blob" => String.duplicate("x", 70_000)}}

  def whoami(_args, ctx) do
    {:ok,
     %{
       "plugin" => ctx.plugin,
       "tool" => ctx.tool,
       "owner_key" => ctx.owner_key,
       "space_id" => ctx.space && ctx.space.id,
       "caller_kind" => to_string(ctx.caller.kind),
       "call_id" => ctx.call_id
     }}
  end
end
