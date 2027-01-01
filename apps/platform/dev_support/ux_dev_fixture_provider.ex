defmodule PlatformWeb.UxDevFixtureProvider do
  @moduledoc """
  A deterministic stand-in for the UX friction watch's model
  (`:ux_friction_watch_provider`), for the dev fixture
  (`PlatformWeb.UxDevFixture`, task 01a1af00 stage 4). Compiled in dev and
  test only; it is not in `lib/` and never ships in a release.

  It groups ONLY the signals it was sent: every signal mentioning direct
  messages becomes one `decision` group, every signal about timestamps one
  `fyi` group. A message the server never sent therefore can never reach a
  finding, which is what makes the fixture usable as a privacy check. The
  last user turn it saw is kept in `:persistent_term` (`last_seen/0`) so the
  fixture can show what was gathered.

  It also records the `:model` and `:base_url` of the last call
  (`last_opts/0`) and counts calls (`calls/0`), so the fixture can show the
  call went through the classifier agent's endpoint (task 01a29fec), or
  that no call was made at all. `reset/0` clears all three.
  """

  @behaviour Platform.Agents.Providers.Provider

  @last_seen_key {__MODULE__, :last_seen}
  @last_opts_key {__MODULE__, :last_opts}
  @calls_key {__MODULE__, :calls}

  @doc "The decoded signals of the last call (`[%{\"id\", \"text\"}]`), or nil."
  @spec last_seen() :: [map()] | nil
  def last_seen, do: :persistent_term.get(@last_seen_key, nil)

  @doc "`[model: m, base_url: b]` from the last call's provider opts, or nil."
  @spec last_opts() :: keyword() | nil
  def last_opts, do: :persistent_term.get(@last_opts_key, nil)

  @doc "How many calls were made since the last `reset/0`."
  @spec calls() :: non_neg_integer()
  def calls, do: :persistent_term.get(@calls_key, 0)

  @doc "Forget the last call and zero the call count."
  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@last_seen_key)
    :persistent_term.erase(@last_opts_key)
    :persistent_term.erase(@calls_key)
    :ok
  end

  @impl true
  def chat(_credentials, messages, opts) do
    :persistent_term.put(@calls_key, calls() + 1)
    :persistent_term.put(@last_opts_key, model: opts[:model], base_url: opts[:base_url])

    user = Enum.find_value(messages, fn m -> if m.role == "user", do: m.content end) || "[]"
    signals = Jason.decode!(user)
    :persistent_term.put(@last_seen_key, signals)

    dm = ids(signals, ~r/direct message|\bDMs?\b/i)
    stamps = ids(signals, ~r/timestamp/i)

    groups =
      [
        dm != [] &&
          %{
            "group_key" => "dm-findability",
            "kind" => "decision",
            "question" => "Give DMs their own spot in the sidebar?",
            "similarity" => 0.93,
            "signal_ids" => dm,
            "options" => [
              %{
                "label" => "A Direct messages section pinned at the top of the sidebar",
                "recommended" => true,
                "detail" => "Same spot at both sizes; unread DMs show a count."
              },
              %{
                "label" => "A DMs tab in the bottom bar on phones",
                "recommended" => false,
                "detail" => "Desktop keeps today's sidebar."
              }
            ]
          },
        stamps != [] &&
          %{
            "group_key" => "timestamp-size",
            "kind" => "fyi",
            "question" => "Are message timestamps too small to read?",
            "similarity" => 0.9,
            "signal_ids" => stamps
          }
      ]
      |> Enum.filter(& &1)

    {:ok, %{content: Jason.encode!(%{"groups" => groups})}}
  end

  @impl true
  def stream(_credentials, _messages, _opts), do: {:error, :not_supported}

  @impl true
  def models(_credentials), do: {:ok, []}

  @impl true
  def validate_credentials(_credentials), do: :ok

  defp ids(signals, re), do: for(s <- signals, Regex.match?(re, s["text"] || ""), do: s["id"])
end
