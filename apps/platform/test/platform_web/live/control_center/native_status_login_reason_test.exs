defmodule PlatformWeb.ControlCenter.NativeStatusLoginReasonTest do
  @moduledoc """
  `NativeStatus.login_reason/1`: the host's login step, in words. Pure.

  Mutant it names: return nil for every step → the Dough case (legacypie,
  2026-12-22: Team account accepted, Claude Code straight back `auth_error`)
  reads as a bare "Needs login" again.
  """
  use ExUnit.Case, async: true

  alias PlatformWeb.ControlCenter.NativeStatus

  defp observed(state, detail),
    do: %{state: state, detail: detail, observed_at: DateTime.utc_now()}

  test "auth_error names a refused account and the plan or seat to check" do
    reason = NativeStatus.login_reason(observed(:needs_login, "auth_error"))
    assert reason =~ "Claude refused the account"
    assert reason =~ "includes Claude Code"
  end

  test "channels_blocked names the org policy and its owner, not a login" do
    reason = NativeStatus.login_reason(observed(:needs_login, "channels_blocked"))
    assert reason =~ "blocks Claude Code channels"
    assert reason =~ "Organization settings"
    refute reason =~ "sign in again"
  end

  test "not_logged_in says the sign-in did not stick" do
    assert NativeStatus.login_reason(observed(:needs_login, "not_logged_in")) =~ "did not stick"
  end

  test "a login screen step says the agent is waiting at it" do
    for step <- ["login", "login_method", "login_" <> "url", "api_key_confirm"] do
      assert NativeStatus.login_reason(observed(:needs_login, step)) =~ "sign-in screen"
    end
  end

  test "nothing for Codex's device login, an unknown step, no detail, or another state" do
    assert NativeStatus.login_reason(observed(:needs_login, "device_code")) == nil
    assert NativeStatus.login_reason(observed(:needs_login, "something_new")) == nil
    assert NativeStatus.login_reason(observed(:needs_login, nil)) == nil
    assert NativeStatus.login_reason(observed(:running, "auth_error")) == nil
    assert NativeStatus.login_reason(nil) == nil
  end
end
