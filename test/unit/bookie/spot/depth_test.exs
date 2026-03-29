defmodule Bookie.Spot.DepthTest do
  use ExUnit.Case, async: true

  alias Bookie.Spot.{Depth, Order}

  @pair "BTC/XMR"

  defp resting_order(side, owner, price, quantity) do
    {:ok, order} = Order.limit(@pair, owner, side, price, quantity)
    {:ok, resting} = Order.rest(order)
    resting
  end

  describe "aggregate/1" do
    test "groups by price level" do
      bids = [
        resting_order(:buy, "a", 100_000, 10_000),
        resting_order(:buy, "b", 100_000, 20_000),
        resting_order(:buy, "c", 99_000, 15_000)
      ]

      asks = [
        resting_order(:sell, "d", 101_000, 5_000),
        resting_order(:sell, "e", 101_000, 10_000)
      ]

      result = Depth.aggregate(%{bids: bids, asks: asks})

      assert length(result.bids) == 2
      assert length(result.asks) == 1

      # Find the 100_000 bid level
      level_100k = Enum.find(result.bids, &(&1.price == 100_000))
      assert level_100k.quantity == 30_000
      assert level_100k.order_count == 2

      # Find the 101_000 ask level
      level_101k = Enum.find(result.asks, &(&1.price == 101_000))
      assert level_101k.quantity == 15_000
      assert level_101k.order_count == 2
    end

    test "respects max levels" do
      bids =
        Enum.map(1..10, fn i ->
          resting_order(:buy, "owner_#{i}", 100_000 - i * 1_000, 10_000)
        end)

      result = Depth.aggregate(%{bids: bids, asks: []}, levels: 3)
      assert length(result.bids) == 3
    end

    test "cumulative quantities are correct" do
      bids = [
        resting_order(:buy, "a", 100_000, 10_000),
        resting_order(:buy, "b", 99_000, 20_000),
        resting_order(:buy, "c", 98_000, 30_000)
      ]

      result = Depth.aggregate(%{bids: bids, asks: []})

      cumulatives = Enum.map(result.bids, & &1.cumulative)
      # Sorted by price ascending for bids (aggregate_side sorts by price)
      assert cumulatives == [30_000, 50_000, 60_000]
    end

    test "empty book returns empty lists" do
      result = Depth.aggregate(%{bids: [], asks: []})
      assert result.bids == []
      assert result.asks == []
    end
  end
end
