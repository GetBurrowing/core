defmodule Platform.SignIn.RedeemedRedirect do
  @moduledoc """
  The redirect a redeemed emailed code produced, kept for 120 seconds so a
  repeat submit from the same browser (one that dropped the first response)
  gets the same answer instead of a refusal.

  `location` carries a live one-time provider code and `session` carries the
  OIDC state, nonce and PKCE verifier. Both are bearer secrets, so `inspect/2`
  (which Logger, crash reports and telemetry handlers all go through) shows
  neither.
  """
  @derive {Inspect, only: [:challenge_id]}
  @enforce_keys [:challenge_id, :binding_digest, :expires_at, :location, :session]
  defstruct [:challenge_id, :binding_digest, :expires_at, :location, :session]
end
