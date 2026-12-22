# Burrow Cloud's side of scripts/gemini-credits-e2e.sh (core task 01a29ad3):
# the dev server in stub mode, the dev seeds, a row per model, and a small
# control port for core.exs. Runs in a burrow-cloud checkout, MIX_ENV=dev only.
if Mix.env() != :dev, do: raise("dev only")

import Ecto.Query
alias BurrowCloud.{Credits, Repo}
alias BurrowCloud.Gateway.{DevSeeds, Models}
alias BurrowCloud.Gateway.Provider.Google

endpoint = Application.get_env(:burrow_cloud, BurrowCloudWeb.Endpoint)

Application.put_env(
  :burrow_cloud,
  BurrowCloudWeb.Endpoint,
  Keyword.merge(endpoint, server: true, watchers: [], code_reloader: false)
)

{:ok, _} = Application.ensure_all_started(:burrow_cloud)
installs = Application.get_env(:burrow_cloud, BurrowCloud.Installs, [])
DevSeeds.guard!(Mix.env(), installs)
Application.put_env(:burrow_cloud, BurrowCloud.Installs, Keyword.put(installs, :start_runs, false))

seed = Path.join(System.tmp_dir!(), "seed.json")
%{install_a: install} = DevSeeds.run!(seed)
token = seed |> File.read!() |> Jason.decode!() |> get_in(["install_a", "token"])
File.write!("/rig/secret.gateway-token", token)
File.write!("/rig/secret.provider-key", BurrowCloudWeb.Dev.FakeGemini.dev_key())

# Made-up prices.
for {model, position} <- Enum.with_index(String.split(System.fetch_env!("E2E_MODELS")), 10) do
  for {unit, cost} <- [{"input_token", "2"}, {"cache_read_token", "0.1"}, {"output_token", "10"}] do
    {:ok, _} =
      Credits.put_price(%{
        provider: "google",
        model: model,
        unit: unit,
        unit_cost_micros: cost,
        markup_bps: 0,
        micros_per_credit: 100_000
      })
  end

  {:ok, _} =
    Models.put(%{
      provider: "google",
      model: model,
      label: model,
      good_for: "e2e",
      wire: "gemini_generate_content",
      provider_label: "Google",
      max_output_tokens: 32_768,
      position: position
    })
end

defmodule Rig do
  import Plug.Conn
  import Ecto.Query

  def init(install), do: install

  def call(conn, install) do
    config = Application.get_env(:burrow_cloud, Google)

    answer =
      case conn.path_info do
        ["grant", n] ->
          {:ok, _} =
            Credits.grant(install, String.to_integer(n),
              source: "operator_grant",
              operator: "e2e",
              note: "e2e"
            )

          %{ok: true}

        # Burrow's own key, as the provider sees it: right or refused.
        ["key", which] ->
          key = if which == "good", do: BurrowCloudWeb.Dev.FakeGemini.dev_key(), else: "goog-bad"
          Application.put_env(:burrow_cloud, Google, Keyword.put(config, :key_source, {:static, key}))
          %{ok: true}

        ["books"] ->
          %{
            lines:
              Repo.all(
                from(l in "credit_ledger_lines",
                  where: l.install_id == type(^install, :binary_id) and l.kind == "ai_usage",
                  order_by: l.inserted_at,
                  select: %{
                    model: l.model,
                    delta: l.delta_millicredits,
                    agent_ref: l.agent_ref,
                    request_id: l.request_id,
                    note: l.note
                  }
                )
              ),
            holds:
              Repo.aggregate(
                from(r in "credit_reservations", where: r.install_id == type(^install, :binary_id)),
                :count
              ),
            held:
              Repo.one(
                from(r in "credit_reservations",
                  where: r.install_id == type(^install, :binary_id),
                  select: type(coalesce(sum(r.millicredits), 0), :integer)
                )
              ),
            disabled:
              Repo.all(from(m in "gateway_models", where: not is_nil(m.disabled_at), select: m.model))
          }
      end

    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(answer))
  end
end

{:ok, _} = Bandit.start_link(plug: {Rig, install}, port: 4999, startup_log: false)
File.write!("/rig/cloud.up", "")
IO.puts("cloud up")
Process.sleep(:infinity)
