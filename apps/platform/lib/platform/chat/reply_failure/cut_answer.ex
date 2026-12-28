defmodule Platform.Chat.ReplyFailure.CutAnswer do
  @moduledoc """
  Was one Anthropic answer cut off, with nothing left for the engine to do
  (task 01a29e0c)?

  Pure: core's LLM relay feeds it every decoded event of an answer (`read/2`),
  or the whole JSON body of one that is not streamed, and asks `cut?/1` once
  the answer is over. `Platform.Chat.ReplyFailure.FailedCalls` decides what
  that means for the turn. `outcome/1` says how the answer ended for
  `Platform.Hosting.CutAnswerLimit`, which counts every cut answer.

  For `cut?/1` an answer counts as cut when BOTH hold:

    * it stopped for lack of room: `stop_reason` is `max_tokens` or
      `model_context_window_exceeded`;
    * it holds no `tool_use` block, whole or cut. After one, Claude Code
      (2.1.354) goes on: it runs a whole call, however long that takes, and
      asks again for a cut one. So silence would prove nothing.

  Token numbers are never read: the limit differs per model and changes.
  """

  @cut_reasons ["max_tokens", "model_context_window_exceeded"]

  @enforce_keys [:cut, :tool_use]
  defstruct [:cut, :tool_use]

  @opaque t :: %__MODULE__{cut: boolean(), tool_use: boolean()}

  @spec new() :: t()
  def new, do: %__MODULE__{cut: false, tool_use: false}

  @doc "Take in one decoded event, or one decoded JSON answer. Others are ignored."
  @spec read(t(), term()) :: t()
  def read(answer, %{"type" => "content_block_start", "content_block" => %{"type" => "tool_use"}}),
      do: %{answer | tool_use: true}

  def read(answer, %{"type" => "message_delta", "delta" => %{"stop_reason" => reason}}),
    do: %{answer | cut: reason in @cut_reasons}

  def read(answer, %{"type" => "message", "stop_reason" => reason} = message) do
    blocks = List.wrap(message["content"])
    %{answer | cut: reason in @cut_reasons, tool_use: Enum.any?(blocks, &tool_use?/1)}
  end

  def read(answer, _event), do: answer

  @spec cut?(t()) :: boolean()
  def cut?(%__MODULE__{cut: cut, tool_use: tool_use}), do: cut and not tool_use

  @doc """
  How the answer ended: `:cut` for lack of room, with a tool call or without;
  else `:tool_use` when it holds a tool call; else `:other`.
  """
  @spec outcome(t()) :: :cut | :tool_use | :other
  def outcome(%__MODULE__{cut: true}), do: :cut
  def outcome(%__MODULE__{tool_use: true}), do: :tool_use
  def outcome(%__MODULE__{}), do: :other

  defp tool_use?(%{"type" => "tool_use"}), do: true
  defp tool_use?(_block), do: false
end
