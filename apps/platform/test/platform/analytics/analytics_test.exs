defmodule Platform.AnalyticsTest do
  use Platform.DataCase, async: true

  alias Platform.Analytics

  defp errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  @valid_attrs %{
    model: "anthropic/claude-sonnet-4-6",
    provider: "anthropic",
    session_key: "sess-test-001",
    input_tokens: 1500,
    output_tokens: 800,
    cache_read_tokens: 500,
    cache_write_tokens: 100,
    cost_usd: 0.023,
    latency_ms: 3200,
    tool_calls: ["read", "exec"],
    metadata: %{"source" => "test"}
  }

  defp create_event(overrides \\ %{}) do
    {:ok, event} = Analytics.record_usage_event(Map.merge(@valid_attrs, overrides))
    event
  end

  describe "record_usage_event/1" do
    test "inserts a valid event and computes total_tokens" do
      assert {:ok, event} = Analytics.record_usage_event(@valid_attrs)
      assert event.id != nil
      assert event.model == "anthropic/claude-sonnet-4-6"
      assert event.total_tokens == 1500 + 800 + 500 + 100
      assert event.inserted_at != nil
    end

    test "always recomputes total_tokens from components (ignores caller value)" do
      attrs = Map.put(@valid_attrs, :total_tokens, 42)
      assert {:ok, event} = Analytics.record_usage_event(attrs)
      # Should be recomputed, not the caller's 42
      assert event.total_tokens == 1500 + 800 + 500 + 100
    end

    test "computes cost_usd server-side (ignores caller-provided cost)" do
      # @valid_attrs has cost_usd: 999.99 — should be overridden
      assert {:ok, event} = Analytics.record_usage_event(@valid_attrs)
      assert event.cost_usd != 999.99
      assert event.cost_usd > 0
      # Verify it matches the pricing module calculation
      expected =
        Platform.Analytics.Pricing.calculate_cost(%{
          model: "anthropic/claude-sonnet-4-6",
          input_tokens: 1500,
          output_tokens: 800,
          cache_read_tokens: 500,
          cache_write_tokens: 100
        })

      assert event.cost_usd == expected
    end

    test "keeps caller-provided cost for models the pricing table does not cover" do
      attrs = Map.merge(@valid_attrs, %{model: "unknown/model", provider: "unknown"})
      assert {:ok, event} = Analytics.record_usage_event(attrs)
      # The runtime holds the provider's receipt for models the table has
      # no rates for; zeroing it threw away the one number that was right.
      assert event.cost_usd == 0.023
    end

    test "returns 0.0 cost for unknown models when the caller supplies none" do
      attrs =
        Map.merge(@valid_attrs, %{model: "unknown/model", provider: "unknown", cost_usd: nil})

      assert {:ok, event} = Analytics.record_usage_event(attrs)
      assert event.cost_usd == 0.0
    end

    test "returns error for missing required fields" do
      assert {:error, changeset} = Analytics.record_usage_event(%{})
      errors = errors_on(changeset)
      assert "can't be blank" in errors.model
      assert "can't be blank" in errors.provider
      assert "can't be blank" in errors.session_key
    end
  end

  # Task 01a2acfd stage 1: the token and latency columns are Postgres
  # `integer`. A value they cannot hold used to raise DBConnection.EncodeError
  # inside Repo.insert; it is now a changeset error naming the field.
  @range_fields ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens latency_ms)a

  describe "integer column range" do
    for field <- @range_fields do
      test "refuses #{field} above 2_147_483_647 with an error naming it" do
        attrs = Map.put(@valid_attrs, unquote(field), 2_147_483_648)

        assert {:error, changeset} = Analytics.record_usage_event(attrs)
        errors = errors_on(changeset)
        assert errors[unquote(field)] == ["must be less than or equal to 2147483647"]
      end

      test "refuses #{field} below -2_147_483_648 with an error naming it" do
        attrs = Map.put(@valid_attrs, unquote(field), -2_147_483_649)

        assert {:error, changeset} = Analytics.record_usage_event(attrs)
        assert Map.has_key?(errors_on(changeset), unquote(field))
      end
    end

    test "the 25 Dec value is refused, not raised" do
      attrs = Map.put(@valid_attrs, :cache_read_tokens, 2_924_641_294)

      assert {:error, changeset} = Analytics.record_usage_event(attrs)
      assert Map.has_key?(errors_on(changeset), :cache_read_tokens)
    end

    test "parts that each fit but sum past the column are refused on total_tokens" do
      attrs =
        Map.merge(@valid_attrs, %{
          input_tokens: 600_000_000,
          output_tokens: 600_000_000,
          cache_read_tokens: 600_000_000,
          cache_write_tokens: 600_000_000
        })

      assert {:error, changeset} = Analytics.record_usage_event(attrs)
      errors = errors_on(changeset)
      assert errors[:total_tokens] == ["must be less than or equal to 2147483647"]
      refute Map.has_key?(errors, :input_tokens)
    end

    test "the column's edges are accepted, and so are negative values accepted today" do
      attrs =
        Map.merge(@valid_attrs, %{
          input_tokens: 2_147_483_647,
          output_tokens: -5,
          cache_read_tokens: 0,
          cache_write_tokens: 0,
          latency_ms: -2_147_483_648
        })

      assert {:ok, event} = Analytics.record_usage_event(attrs)
      assert event.total_tokens == 2_147_483_642
      assert event.latency_ms == -2_147_483_648
    end
  end

  describe "binary_id validation" do
    # Ecto's `cast/4` does not check UUID shape for `:binary_id`; without an
    # explicit validation the failure is a RAISED Ecto.ChangeError at dump
    # time, which killed PlatformWeb.RuntimeChannel in production.
    for field <- [:space_id, :agent_id, :participant_id, :triggered_by] do
      test "rejects a non-UUID #{field} with a changeset error rather than raising" do
        attrs = Map.put(@valid_attrs, unquote(field), "higgins")

        assert {:error, changeset} = Analytics.record_usage_event(attrs)
        refute changeset.valid?
        assert "is not a valid UUID" in errors_on(changeset)[unquote(field)]
      end
    end

    test "Repo.insert on an invalid-UUID changeset returns an error tuple, never raises" do
      changeset =
        Platform.Analytics.UsageEvent.changeset(
          %Platform.Analytics.UsageEvent{},
          Map.put(@valid_attrs, :space_id, "higgins")
        )

      refute changeset.valid?

      assert {:error, %Ecto.Changeset{}} = Platform.Repo.insert(changeset)
    end

    test "rejects a 16-byte slug that Ecto.UUID.cast/1 would accept" do
      # `Ecto.UUID.cast/1` hex-encodes any raw 16-byte binary, but
      # `Ecto.UUID.dump/1` rejects it — so a cast-based guard would let this
      # through and still raise inside Repo.insert.
      sixteen = "higginshigginsxx"
      assert byte_size(sixteen) == 16
      assert match?({:ok, _}, Ecto.UUID.cast(sixteen))

      assert {:error, changeset} =
               Analytics.record_usage_event(Map.put(@valid_attrs, :space_id, sixteen))

      assert "is not a valid UUID" in errors_on(changeset).space_id
    end

    test "a valid UUID space_id round-trips unchanged" do
      space_id = Ecto.UUID.generate()

      assert {:ok, event} =
               Analytics.record_usage_event(Map.put(@valid_attrs, :space_id, space_id))

      assert event.space_id == space_id
      assert Platform.Repo.get(Platform.Analytics.UsageEvent, event.id).space_id == space_id
    end

    test "nil binary_id fields are left alone" do
      assert {:ok, event} =
               Analytics.record_usage_event(Map.put(@valid_attrs, :space_id, nil))

      assert event.space_id == nil
    end
  end

  describe "usage_summary/1" do
    test "returns zeroes when no events exist" do
      summary = Analytics.usage_summary()
      assert summary.total_requests == 0
      assert summary.total_tokens == 0
      assert summary.total_cost == 0.0
      assert summary.avg_latency_ms == 0.0
    end

    test "aggregates across multiple events" do
      create_event(%{latency_ms: 1000, input_tokens: 100, output_tokens: 50})
      create_event(%{latency_ms: 2000, input_tokens: 200, output_tokens: 100})

      summary = Analytics.usage_summary()
      assert summary.total_requests == 2
      # Cost is now server-computed; both events use claude-sonnet-4-6 pricing
      assert summary.total_cost > 0
    end

    test "filters by agent_id" do
      agent_a = Ecto.UUID.generate()
      agent_b = Ecto.UUID.generate()

      create_event(%{agent_id: agent_a})
      create_event(%{agent_id: agent_b})
      create_event(%{agent_id: agent_a})

      summary = Analytics.usage_summary(%{agent_id: agent_a})
      assert summary.total_requests == 2
    end

    test "filters by date range" do
      old_time = DateTime.utc_now() |> DateTime.add(-10, :day)

      create_event()
      # Insert an old event via repo directly
      {:ok, _} =
        %Platform.Analytics.UsageEvent{}
        |> Platform.Analytics.UsageEvent.changeset(@valid_attrs)
        |> Ecto.Changeset.put_change(:inserted_at, old_time)
        |> Repo.insert()

      from_dt = DateTime.utc_now() |> DateTime.add(-1, :day)
      summary = Analytics.usage_summary(%{from: from_dt})
      assert summary.total_requests == 1
    end
  end

  describe "usage_time_series/2" do
    test "returns empty list when no events" do
      assert Analytics.usage_time_series() == []
    end

    test "buckets events by day" do
      create_event()
      create_event()

      series = Analytics.usage_time_series()
      assert length(series) == 1
      [day] = series
      assert day.requests == 2
      assert day.tokens > 0
    end
  end

  describe "recent_events/2" do
    test "returns events ordered by most recent first" do
      _e1 = create_event(%{session_key: "first"})
      e2 = create_event(%{session_key: "second"})

      [most_recent | _] = Analytics.recent_events()
      assert most_recent.id == e2.id
    end

    test "respects limit" do
      for i <- 1..5, do: create_event(%{session_key: "sess-#{i}"})

      events = Analytics.recent_events(%{}, 3)
      assert length(events) == 3
    end

    test "filters by agent_id" do
      agent_id = Ecto.UUID.generate()
      create_event(%{agent_id: agent_id})
      create_event(%{agent_id: Ecto.UUID.generate()})

      events = Analytics.recent_events(%{agent_id: agent_id})
      assert length(events) == 1
      assert hd(events).agent_id == agent_id
    end
  end
end
