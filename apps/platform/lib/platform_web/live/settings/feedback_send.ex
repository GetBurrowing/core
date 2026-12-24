defmodule PlatformWeb.SettingsLive.FeedbackSend do
  @moduledoc """
  The end of the Send feedback form (task 01a2a93b): the error line, the line
  saying where the text goes, and the send button. `PlatformWeb.SettingsLive`
  draws it inside its form, so the page's surface budget holds
  (scripts/surface-budgets.txt).

  Feedback becomes a public GitHub issue, so the notice stands directly above
  the button in base-content, not grey, and the button names it with
  `aria-describedby`.
  """
  use Phoenix.Component

  @public_notice "This is posted publicly on GitHub. Please leave out private details."

  attr :error, :string, default: nil
  attr :disabled, :boolean, required: true

  @doc "The error, the public notice and the send button."
  def footer(assigns) do
    assigns = assign(assigns, :public_notice, @public_notice)

    ~H"""
    <p
      :if={@error}
      data-role="feedback-error"
      role="alert"
      class="flex items-start gap-2 text-[13px] text-base-content"
    >
      <span class="hero-exclamation-circle size-4 mt-0.5 shrink-0" aria-hidden="true"></span>
      <span>{@error}</span>
    </p>
    <p id="feedback-public-notice" class="text-[15px] text-base-content">{@public_notice}</p>
    <button
      type="submit"
      data-role="feedback-submit"
      aria-describedby="feedback-public-notice"
      disabled={@disabled}
      phx-disable-with="Sending…"
      class="btn btn-primary min-h-11 w-full rounded-[var(--radius-field)] focus-visible-ring"
    >
      Send
    </button>
    """
  end
end
