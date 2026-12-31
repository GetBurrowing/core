defmodule Platform.Mobile.FcmDevice do
  @moduledoc """
  A Firebase Cloud Messaging registration token registered by a native
  Android app install (task 01a10d8e). The Android twin of
  `Platform.Mobile.ApnsDevice`; see the `create_fcm_devices` migration for why
  it is a separate table.

  `token` is the raw FCM registration token, which FCM needs to address a
  push, so it is stored as-is but declared `redact: true`: it never appears in
  `inspect/1` of the struct or of a changeset. Never log it, tag telemetry
  with it, or return it in a response body.

  `package_name` is the Android applicationId. Two are accepted: the current
  store app and the one before it (task 01a2b0ee), so phones with either app
  keep getting pushes. Neither is the iOS bundle id. Sending does not read
  it: FCM addresses the token alone, so both apps must belong to the Firebase
  project of the server's sending key.
  `config :platform, :fcm, allowed_packages: [...]` adds more, so a debug
  build can register on dev.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  # The current applicationId first, then the one it replaced. Remove the old
  # one when no device has registered with it for 60 days. An app registers
  # again when it is opened, so on a server this counts the phones that still
  # use it, and the answer has to be 0:
  #
  #     SELECT count(*) FROM fcm_devices
  #     WHERE package_name = 'com.koboai.burrow'
  #       AND last_registered_at > now() - interval '60 days';
  #
  # Every server has its own table, and the push relay is not told the id.
  @package_names ["ing.getburrow.app", "com.koboai.burrow"]

  # FCM registration tokens are opaque; observed shapes are an instance id,
  # a colon, then a base64url body, ~150-200 characters.
  @token_format ~r/\A[A-Za-z0-9_:\-]{20,4096}\z/

  schema "fcm_devices" do
    belongs_to(:user, Platform.Accounts.User)
    belongs_to(:app_session, Platform.Mobile.AppSession)
    field(:app_install_id, :string)
    field(:token, :string, redact: true)
    field(:package_name, :string)
    # The install's X25519 public key for sealed previews (task 01a1261e),
    # base64url without padding. Optional: nil means no sealed preview.
    field(:push_public_key, :string)
    # The notification category ids the build registers (task 01a14ba1):
    # nil = legacy SUITE_* only; "burrow" = BURROW_* as well.
    field(:push_category_scheme, :string)
    field(:last_registered_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Every applicationId allowed to register: the store apps plus config."
  def allowed_packages do
    extra = Application.get_env(:platform, :fcm, [])[:allowed_packages] || []
    Enum.uniq(@package_names ++ List.wrap(extra))
  end

  def changeset(device, attrs) do
    device
    |> cast(attrs, [
      :user_id,
      :app_session_id,
      :app_install_id,
      :token,
      :package_name,
      :last_registered_at,
      :push_public_key,
      :push_category_scheme
    ])
    |> validate_required([
      :user_id,
      :app_session_id,
      :app_install_id,
      :token,
      :package_name,
      :last_registered_at
    ])
    |> validate_format(:token, @token_format)
    |> validate_inclusion(:package_name, allowed_packages())
    |> validate_length(:app_install_id, max: 200)
    |> Platform.Mobile.PushPublicKey.validate()
    |> validate_inclusion(:push_category_scheme, Platform.Mobile.push_category_schemes())
    |> unique_constraint(:token)
    |> unique_constraint([:user_id, :app_install_id])
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:app_session_id)
  end
end
