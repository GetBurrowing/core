defmodule Platform.Hosting.UsageNoticesTest do
  @moduledoc """
  The 50% and 90% monthly agent usage notices (task 01a22e24 stage 3): one
  push per install admin on the first crossing of each threshold in a
  period, deduped by a row per (period_start, threshold).

  Mutant this names:

    * notify on every poll above 50% -> "each threshold notifies once per
      period" goes red.
  """
  use Platform.DataCase, async: false

  alias Platform.Hosting.UsageNotices
  alias Platform.TenancyFixtures

  @today ~D[2026-11-30]

  setup do
    admins = [TenancyFixtures.root_admin!(), TenancyFixtures.root_admin!()]
    %{admin_ids: Enum.map(admins, & &1.id)}
  end

  defp check(pct, opts \\ []) do
    test_pid = self()

    UsageNotices.check(
      balance: fn ->
        {:ok,
         %{"used_pct" => pct, "monthly_limit_millicredits" => 50_000}
         |> Map.merge(Map.new(opts[:extra] || []))}
      end,
      notify: fn user_id, payload -> send(test_pid, {:notified, user_id, payload}) end,
      today: Keyword.get(opts, :today, @today)
    )
  end

  defp notified do
    receive do
      {:notified, user_id, payload} -> [{user_id, payload} | notified()]
    after
      0 -> []
    end
  end

  test "each threshold notifies once per period", %{admin_ids: admin_ids} do
    assert check(10) == {:ok, []}
    assert notified() == []

    assert check(55) == {:ok, [50]}
    sent = notified()
    assert Enum.all?(admin_ids, fn id -> Enum.any?(sent, &(elem(&1, 0) == id)) end)

    assert {_, %{body: body}} = hd(sent)
    assert body == "This install has used 50% of its $50 monthly limit."

    # Polling again above 50 (and moving within it) notifies nobody.
    assert check(55) == {:ok, []}
    assert check(70) == {:ok, []}
    assert check(89) == {:ok, []}
    assert notified() == []

    assert check(91) == {:ok, [90]}
    [{_, %{body: body90}} | _] = sent90 = notified()
    assert length(sent90) >= length(admin_ids)

    assert body90 ==
             "This install has used 90% of its $50 monthly limit. Agents and transcription stop at $50."

    assert check(95) == {:ok, []}
    assert check(100) == {:ok, []}
    assert notified() == []

    # A new period starts over.
    assert check(51, today: ~D[2026-12-02]) == {:ok, [50]}
    assert notified() != []
  end

  test "crossing both at once marks both and sends only the 90% notice" do
    assert check(93) == {:ok, [90]}

    assert Enum.all?(notified(), fn {_, %{body: body}} ->
             body =~ "Agents and transcription stop at"
           end)

    assert check(60) == {:ok, []}
    assert Repo.aggregate(UsageNotices, :count) == 2
  end

  test "the gateway's period_start keys the period when it sends one" do
    assert check(55, extra: [{"period_start", "2026-11-01"}]) == {:ok, [50]}
    assert check(55, today: ~D[2026-11-15]) == {:ok, []}
    _ = notified()
  end

  test "a failed balance read notifies nobody" do
    test_pid = self()

    assert UsageNotices.check(
             balance: fn -> {:error, :unreachable} end,
             notify: fn id, p -> send(test_pid, {:notified, id, p}) end
           ) == {:error, :unreachable}

    assert notified() == []
  end
end
