defmodule PlatformWeb.Voice.DesktopNotice do
  @moduledoc """
  The Voice tab's Mac-only notice line (task 01a22e19 stage 2, design canvas
  01a22e1c-2d74-7000-a24a-23522c8ce767 node `md`).

  Inside the Burrow Mac app the Voice tab runs on the Mac or not at all: the
  app's bridge reports a reason and VoiceLive renders one line under the
  partner name, never a server fallback. This module owns the words, so the
  tests assert the strings and the component stays markup only.

  Every reason is the **down** tier (the meeting-fallbacks pattern of
  01a223a2) except `:assets_missing`, the first-use speech download, which is
  preparation, not a fault. Each down line ends with "You can still type to
  <Agent name>." because the Voice tab has a typing route ("Type instead",
  `voice_type_open`).

  The mic control is `:hidden` only where nothing in reach fixes it (an old
  macOS, a managed Mac, an old app build, a Mac that cannot do on-device
  speech); otherwise it is `:disabled` (rendered `aria-disabled`).

  Not built (Design deviations of the stage): the two speech-recognition
  rows, because stage 1 measured on a macOS 27 Mac that SpeechTranscriber needs no
  speech-recognition grant on macOS (D3); "Update Burrow" (D2). The reasons
  the canvas is silent on (`unavailable`, `locale_unsupported`, and anything
  unknown) read "Voice isn't available on this Mac." (D1).
  """

  @reasons ~w(mic_permission_denied prepare_failed assets_missing mic_restricted no_input_device
              os_too_old bridge_missing unavailable locale_unsupported speech_permission_denied
              speech_permission_restricted unknown)a

  @reason_strings Map.new(@reasons, &{Atom.to_string(&1), &1})

  @hidden ~w(mic_restricted os_too_old bridge_missing unavailable locale_unsupported
             speech_permission_denied speech_permission_restricted unknown)a

  @doc "Every reason this module knows, as atoms."
  def reasons, do: @reasons

  @doc """
  The reason atom for a string the bridge sent; anything unknown is
  `:unknown` (never `String.to_atom/1` on client input).
  """
  def reason(value) when is_binary(value), do: Map.get(@reason_strings, value, :unknown)
  def reason(value) when value in @reasons, do: value
  def reason(_value), do: :unknown

  @doc "`:progress` for the first-use download, `:down` for every other reason."
  def tier(:assets_missing), do: :progress
  def tier(_reason), do: :down

  @doc "The mic control: `:hidden` or `:disabled` (aria-disabled)."
  def mic(reason) when reason in @hidden, do: :hidden
  def mic(_reason), do: :disabled

  @doc """
  The text button: `{:open_settings, "Open System Settings"}`, `{:retry,
  "Retry"}` or nil.
  """
  def action(:mic_permission_denied), do: {:open_settings, "Open System Settings"}
  def action(:prepare_failed), do: {:retry, "Retry"}
  def action(_reason), do: nil

  @doc """
  The line, word for word. `agent_name` is the Voice partner's name (nil
  with no partner, and then the typing suffix is left off). For
  `:assets_missing`, `percent` (0..100 or nil) is appended as " N%".
  """
  def line(reason, agent_name, percent \\ nil)

  def line(:assets_missing, _agent_name, percent) when is_integer(percent),
    do: "Getting speech ready on this Mac… #{percent}%"

  def line(:assets_missing, _agent_name, _percent), do: "Getting speech ready on this Mac…"

  def line(reason, agent_name, _percent), do: first(reason) <> suffix(agent_name)

  @doc "The polite announcement of the download: its start only, no percent."
  def progress_announcement, do: "Getting speech ready on this Mac…"

  defp first(:mic_permission_denied), do: "Burrow can't use the microphone."
  defp first(:prepare_failed), do: "Couldn't get speech ready."
  defp first(:mic_restricted), do: "Microphone access is managed on this Mac."
  defp first(:no_input_device), do: "No microphone found."
  defp first(:os_too_old), do: "Voice needs macOS 26 or later on this Mac."
  defp first(:bridge_missing), do: "Voice isn't available in this version of the app."
  defp first(_reason), do: "Voice isn't available on this Mac."

  defp suffix(name) when is_binary(name) and name != "", do: " You can still type to #{name}."
  defp suffix(_name), do: ""
end
