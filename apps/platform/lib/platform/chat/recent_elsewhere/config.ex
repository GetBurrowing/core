defmodule Platform.Chat.RecentElsewhere.Config do
  @moduledoc """
  The knobs of the "Recently, elsewhere" dispatch block (task 01a233b6).

  Every reader goes through `resolve/1`, so the block's experiment surface
  (byte cap and relevance strategy are the natural variants) can later be a
  `dispatch.recent_elsewhere` surface resolved per agent, as
  `Platform.Experiments.Surfaces.ProductDocsPreamble` is per task, by
  changing this one function. No surface is registered today: every agent
  resolves to the application env, then to the defaults below.

      config :platform, Platform.Chat.RecentElsewhere,
        max_bytes: 2_800,
        relevance: "recency_lexical",
        window_hours: 24,
        max_spaces: 3,
        per_space: 4

  `max_bytes` is the hard cap on the rendered block (2,800 bytes, about 700
  tokens). `relevance` is `"recency"` or `"recency_lexical"`. `window_hours`
  bounds both the block's candidates and the index's rebuild and sweep.
  `max_spaces` and `per_space` bound the block's shape. A value of the wrong
  type falls back to its default rather than raising: a bad config must
  never fail a dispatch.
  """

  @relevances ["recency", "recency_lexical"]

  @defaults %{
    max_bytes: 2_800,
    relevance: "recency_lexical",
    window_hours: 24,
    max_spaces: 3,
    per_space: 4
  }

  @type t :: %{
          max_bytes: pos_integer(),
          relevance: String.t(),
          window_hours: pos_integer(),
          max_spaces: pos_integer(),
          per_space: pos_integer()
        }

  @doc "The defaults `resolve/1` falls back to."
  @spec defaults() :: t()
  def defaults, do: @defaults

  @doc "The relevance strategies `resolve/1` accepts."
  @spec relevances() :: [String.t()]
  def relevances, do: @relevances

  @doc """
  The block's settings for `agent` (an agent struct, or nil for the
  install-wide values the index uses).
  """
  @spec resolve(term()) :: t()
  def resolve(_agent) do
    env = Application.get_env(:platform, Platform.Chat.RecentElsewhere, [])

    Map.new(@defaults, fn {key, default} -> {key, valid(key, env[key], default)} end)
  end

  defp valid(:relevance, value, _default) when value in @relevances, do: value
  defp valid(:relevance, _value, default), do: default
  defp valid(_key, value, _default) when is_integer(value) and value > 0, do: value
  defp valid(_key, _value, default), do: default
end
