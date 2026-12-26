defmodule PlatformWeb.SettingsLive.DeleteAccountSheet do
  @moduledoc """
  Settings → Delete account (task 01a1934d stage 2): the sheet that says what
  goes, what stays and that it can't be undone, with the form. The page's
  "Delete account" section describes the behaviour; `PlatformWeb.SettingsLive`
  owns the assigns and the events.
  """
  use PlatformWeb, :html

  alias Platform.Accounts
  alias PlatformWeb.Components.Sheet

  attr(:open, :boolean, required: true)
  attr(:app_name, :string, required: true)
  attr(:typed, :string, required: true, doc: "what the person typed into the confirm field")
  attr(:sole_admin?, :boolean, required: true)
  attr(:failed?, :boolean, required: true)
  attr(:title_class, :string, required: true)
  attr(:row_class, :string, required: true)

  def sheet(assigns) do
    ~H"""
    <Sheet.sheet
      id="settings-delete-account-sheet"
      open={@open}
      placement={:bottom}
      on_close="close_settings_sheet"
      swipe_dismiss
      handle_close
    >
      <:title>Delete your {@app_name} account?</:title>
      <p
        class={@title_class}
        aria-hidden="true"
        data-role="settings-delete-account-title"
      >
        Delete your {@app_name} account?
      </p>
      <div class="flex flex-col gap-3 px-[18px] pb-2 text-[15px] text-base-content">
        <ul class="flex list-disc flex-col gap-1 pl-5" data-role="settings-delete-account-removed">
          <li>Your name, email address and photo are removed from your account.</li>
          <li>You're signed out everywhere, and push notifications to your devices stop.</li>
          <li>
            Messages you sent stay, shown as from "{Accounts.deleted_name()}". This includes direct messages.
          </li>
          <li>
            Copies of your name, email or photo can stay in other places, such as reactions, meeting invites and emails.
          </li>
        </ul>
        <p class="font-semibold" data-role="settings-delete-account-irreversible">
          This can't be undone.
        </p>
        <p
          :if={@sole_admin?}
          data-role="settings-delete-account-sole-admin"
          role="alert"
          class="flex items-start gap-2 text-[13px] text-base-content"
        >
          <span class="hero-exclamation-circle size-4 mt-0.5 shrink-0" aria-hidden="true"></span>
          <span>
            You're the only admin of this {@app_name}. Make someone else an admin before you delete your account.
          </span>
        </p>
        <p
          :if={@failed?}
          data-role="settings-delete-account-failed"
          role="alert"
          class="flex items-start gap-2 text-[13px] text-base-content"
        >
          <span class="hero-exclamation-circle size-4 mt-0.5 shrink-0" aria-hidden="true"></span>
          <span>Couldn't delete your account. Nothing was changed. Try again later.</span>
        </p>
        <.form
          for={%{}}
          id="settings-delete-account-form"
          action={~p"/account/delete"}
          method="post"
          phx-change="delete_account_typed"
          class="flex flex-col gap-2"
        >
          <label for="settings-delete-account-confirm" class="text-[13px] font-semibold">
            Type DELETE to confirm
          </label>
          <input
            id="settings-delete-account-confirm"
            type="text"
            name="confirm"
            value={@typed}
            autocomplete="off"
            autocapitalize="characters"
            spellcheck="false"
            disabled={@sole_admin?}
            data-role="settings-delete-account-input"
            class="input w-full rounded-[var(--radius-field)] bg-base-100 text-[15px] text-base-content focus-visible-ring"
          />
          <button
            type="submit"
            data-role="settings-delete-account-confirm"
            disabled={@sole_admin? or not confirmed?(@typed)}
            class="btn btn-error min-h-[52px] w-full rounded-[var(--radius-field)] text-[15px] font-semibold"
          >
            Delete account
          </button>
        </.form>
      </div>
      <button
        type="button"
        phx-click="close_settings_sheet"
        data-role="settings-delete-account-cancel"
        class={[@row_class, "min-h-[52px]"]}
      >
        Cancel
      </button>
    </Sheet.sheet>
    """
  end

  defp confirmed?(typed), do: typed == PlatformWeb.AccountDeletionController.confirm_word()
end
