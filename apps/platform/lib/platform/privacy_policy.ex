defmodule Platform.PrivacyPolicy do
  @moduledoc """
  The address the "Privacy policy" row in Settings opens (task 01a2ab82).

  A self-run server sets its own with `PRIVACY_POLICY_URL`
  (`config :platform, :privacy_policy_url`). Unset, blank, or anything that is
  not an `http` or `https` address with a host uses `default_url/0`, so the row
  always has a page to open and never a `javascript:` or relative link.
  """

  @default_url "https://getburrow.ing/privacy/"

  @doc "The address used when no valid one is configured."
  @spec default_url() :: String.t()
  def default_url, do: @default_url

  @doc "The configured address, or the default. Read on every call."
  @spec url() :: String.t()
  def url do
    with configured when is_binary(configured) <-
           Application.get_env(:platform, :privacy_policy_url),
         trimmed = String.trim(configured),
         {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] <-
           URI.new(trimmed),
         true <- is_binary(host) and host != "" do
      trimmed
    else
      _ -> @default_url
    end
  end
end
