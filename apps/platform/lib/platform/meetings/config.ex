defmodule Platform.Meetings.Config do
  @moduledoc """
  Runtime configuration for the meetings subsystem.

  Loaded from `priv/meetings.yml` (see `priv/meetings.yml.example`). If the
  file is missing or unreadable, a minimal default is used that disables
  summary generation — meetings still run, segments still persist, but no
  LLM call is made.

  This module is intentionally read-on-demand (not cached in a GenServer)
  so that tweaking the YAML during development takes effect immediately
  without a restart.

  ## Injected config (test env)

  `priv/meetings.yml` is gitignored, so whether it exists — and which
  provider it names — varies per machine. Reading it from a test run makes
  the outcome a function of the host: a developer with a local Ollama
  configured gets a real HTTP call (and an `:econnrefused`) where CI, which
  has no such file, gets `provider: :none`. Tests must not depend on
  unmanaged disk state.

  Setting `config :platform, :meetings_summary, %{...}` short-circuits the
  YAML read entirely — the injected map is normalized and returned as-is
  and no filesystem access happens. `config/test.exs` sets this to the
  provider-less default so the suite is hermetic regardless of what is on
  the box. Production leaves the key unset and reads the YAML as before.

  `enabled?/0` uses the identical mechanism against `:meetings_enabled`,
  short-circuiting a read of the `MEETINGS_ENABLED` OS environment
  variable and of the LiveKit settings. Same reason: a test that depended
  on the host's environment would pass or fail according to who ran it.

  ## One meetings switch (task 01a28642)

  `enabled?/0` and `Platform.Meetings.enabled?/0` (LiveKit url, key and
  secret all present) used to disagree on every install rendered with a
  call server, because nothing renders `MEETINGS_ENABLED`: the call button
  showed while invites, booking links and DM calls stayed off. Core's
  updater only moves images, so the fix has to be a core-side default.
  With `MEETINGS_ENABLED` unset or blank the switch now follows the call
  server; an explicitly set value still decides on its own (see
  `resolve/2`).
  """

  @default_summary %{
    provider: :none,
    model: nil,
    base_url: nil,
    api_key_env: nil,
    max_tokens: 2048,
    temperature: 0.3
  }

  @doc """
  Returns the resolved `:summary` config as a map with atom keys.

  When `:meetings_summary` is set in application config the YAML file is
  never read (see the "Injected config" section in the moduledoc).
  """
  #
  # A choice saved on /admin/models is laid over it
  # (`Platform.AI.ModelResolver.apply_override/2`, task 01a2b8da stage 2;
  # marked `override: true`), so the summarizer, synthesis, the sweeper and
  # the tenants summary all see it. `summary_from_env/0` is the server
  # default alone.
  def summary,
    do: Platform.AI.ModelResolver.apply_override("meetings_summary", summary_from_env())

  @doc "The `:summary` config from YAML / injected config only, ignoring any saved choice."
  def summary_from_env do
    case Application.fetch_env(:platform, :meetings_summary) do
      {:ok, injected} when is_map(injected) ->
        Map.merge(@default_summary, atomize_summary(injected))

      _ ->
        load()
        |> Map.get("summary", %{})
        |> normalize_summary()
    end
  end

  @doc """
  True if a summary provider other than `:none` is configured. With a
  saved choice, true exactly when `ModelResolver.usable?/1` is (no decrypt).
  """
  def summary_enabled? do
    case summary() do
      %{override: true} -> Platform.AI.ModelResolver.usable?("meetings_summary")
      cfg -> cfg.provider != :none
    end
  end

  @doc """
  Master switch for the meetings subsystem's outbound behaviour.

  Resolution, in order:

    1. `config :platform, :meetings_enabled, true | false` short-circuits
       everything (see "Injected config" above). `config/test.exs` sets it
       to `false`.
    2. Otherwise the `MEETINGS_ENABLED` environment variable and
       `Platform.Meetings.enabled?/0` (LiveKit url, key and secret all
       present) go through `resolve/2`.

  Why the call server is the default (task 01a28642): installs rendered
  with a call server never get `MEETINGS_ENABLED`, so the old
  "absent means off" rule left their meetings half on — the call button
  (gated on LiveKit) showed while invites, booking links and DM calls
  (gated here) did not. An unset or blank variable now follows LiveKit.

  The flag stays **fail-closed** where that word applies: any explicitly
  set value other than exactly `"true"` (`"false"`, `"0"`, `"off"`,
  `"TRUE"`…) means off, so an operator's off always wins; and with the
  variable unset, a half-configured LiveKit (any of url/key/secret
  missing) means off, so nothing sends on a half-configured path.

  Modelled on `Platform.Application.maybe_add_node_client/1`.
  Deliberately NOT added to `Platform.Config.@required_in_prod`: an absent
  optional flag is a valid state, not a boot error.

  The name is plural because it names the *module*, not an individual
  meeting — unlike the per-resource `MEETING_GUEST_SIGNING_KEY` /
  `MEETING_GUEST_HOST` / `MEETING_AGENT_TOKEN` settings.

  This flag gates **sending**. It does not gate seeding, and turning it off
  never un-seeds anything — see `Platform.Meetings.SenderSeed`.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    case Application.fetch_env(:platform, :meetings_enabled) do
      {:ok, injected} -> injected == true
      :error -> resolve(System.get_env("MEETINGS_ENABLED"), Platform.Meetings.enabled?())
    end
  end

  @doc """
  Pure resolution of the meetings switch from the raw `MEETINGS_ENABLED`
  value and whether LiveKit is completely configured (task 01a28642).

    * `"true"` → `true`.
    * `nil`, or a blank/whitespace-only string → `livekit_complete?`.
    * any other value (`"false"`, `"0"`, `"off"`, `"TRUE"`…) → `false`.
  """
  @spec resolve(String.t() | nil, boolean()) :: boolean()
  def resolve("true", _livekit_complete?), do: true
  def resolve(nil, livekit_complete?), do: livekit_complete? == true

  def resolve(value, livekit_complete?) when is_binary(value) do
    if String.trim(value) == "", do: livekit_complete? == true, else: false
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp load do
    case path() do
      nil ->
        %{}

      file ->
        case YamlElixir.read_from_file(file) do
          {:ok, data} when is_map(data) -> data
          _ -> %{}
        end
    end
  end

  defp path do
    file = Application.app_dir(:platform, "priv/meetings.yml")
    if File.exists?(file), do: file, else: nil
  end

  defp normalize_summary(map) when is_map(map) do
    @default_summary
    |> Map.merge(%{
      provider: parse_provider(map["provider"]),
      model: map["model"],
      base_url: map["base_url"],
      api_key_env: map["api_key_env"],
      max_tokens: map["max_tokens"] || @default_summary.max_tokens,
      temperature: map["temperature"] || @default_summary.temperature
    })
  end

  defp normalize_summary(_), do: @default_summary

  # Injected config may use either atom or string keys (config/*.exs
  # naturally produces atoms; a test setting it dynamically may not).
  # Unknown keys are dropped so an injected map can't smuggle in fields
  # the YAML path would never produce.
  defp atomize_summary(map) do
    known = Map.keys(@default_summary)

    Enum.reduce(map, %{}, fn {k, v}, acc ->
      key = if is_binary(k), do: safe_key(k, known), else: k

      if key in known do
        Map.put(acc, key, if(key == :provider, do: parse_provider(v), else: v))
      else
        acc
      end
    end)
  end

  defp safe_key(k, known) do
    Enum.find(known, fn atom -> Atom.to_string(atom) == k end)
  end

  defp parse_provider(nil), do: :none
  defp parse_provider(p) when is_atom(p), do: p
  defp parse_provider(p) when is_binary(p), do: String.to_atom(p)
end
