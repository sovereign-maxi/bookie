defmodule Bookie.Futures.DepthTest do
  use ExUnit.Case, async: true

  alias Bookie.Futures.Depth

  describe "aggregate/2" do
    test "aggregates orders by price level" do
      bids = [
        %{entry_price: 100.0, stake: 5_000},
        %{entry_price: 100.0, stake: 3_000},
        %{entry_price: 99.0, stake: 2_000}
      ]

      asks = [
        %{entry_price: 101.0, stake: 4_000},
        %{entry_price: 102.0, stake: 6_000}
      ]

      result = Depth.aggregate(%{bids: bids, asks: asks})

      assert length(result.bids) == 2
      assert length(result.asks) == 2

      [best_bid | _] = result.bids
      assert best_bid.price == 100.0
      assert best_bid.size == 8_000
      assert best_bid.order_count == 2
      assert best_bid.cumulative == 8_000
    end

    test "handles empty book" do
      result = Depth.aggregate(%{bids: [], asks: []})
      assert result.bids == []
      assert result.asks == []
      assert result.mid_price == nil
      assert result.spread == 0.0
    end

    test "calculates mid price and spread" do
      bids = [%{entry_price: 100.0, stake: 1_000}]
      asks = [%{entry_price: 102.0, stake: 1_000}]

      result = Depth.aggregate(%{bids: bids, asks: asks})
      assert result.mid_price == 101.0
      assert result.spread == 2.0
    end

    test "handles Decimal prices" do
      bids = [%{entry_price: Decimal.new("100000"), stake: 5_000}]
      asks = [%{entry_price: Decimal.new("100500"), stake: 3_000}]

      result = Depth.aggregate(%{bids: bids, asks: asks})
      assert length(result.bids) == 1
      assert length(result.asks) == 1
    end

    test "respects level limit" do
      bids = Enum.map(1..10, fn i -> %{entry_price: 100.0 - i, stake: 1_000} end)
      result = Depth.aggregate(%{bids: bids, asks: []}, 3)
      assert length(result.bids) == 3
    end

    test "accepts longs/shorts keys" do
      result = Depth.aggregate(%{longs: [%{entry_price: 100.0, stake: 1_000}], shorts: []})
      assert length(result.bids) == 1
    end
  end

  describe "format_for_chart/1" do
    test "formats depth data for charts" do
      depth =
        Depth.aggregate(%{
          bids: [%{entry_price: 100.0, stake: 5_000}],
          asks: [%{entry_price: 101.0, stake: 3_000}]
        })

      chart = Depth.format_for_chart(depth)
      assert [[100.0, 5_000]] = chart.bids
      assert [[101.0, 3_000]] = chart.asks
      assert chart.mid_price == 100.5
    end
  end
end
