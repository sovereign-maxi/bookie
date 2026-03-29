defmodule Bookie.Spot.MatchingTest do
  use ExUnit.Case, async: true

  alias Bookie.Spot.Events.{SpotFill, SpotOrderRejected, SpotOrderResting}
  alias Bookie.Spot.{Matching, Order}

  @pair "BTC/XMR"

  defp limit_order(side, owner, price, quantity, opts \\ []) do
    {:ok, order} = Order.limit(@pair, owner, side, price, quantity)
    tif = Keyword.get(opts, :tif, :gtc)
    %{order | tif: tif}
  end

  defp resting_order(side, owner, price, quantity) do
    order = limit_order(side, owner, price, quantity)
    {:ok, resting} = Order.rest(order)
    resting
  end

  # --- Basic Matching ---

  describe "match/3 buy limit exact fill" do
    test "buy limit matches against ask book" do
      taker = limit_order(:buy, "alice", 100_000, 50_000)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:matched, [%SpotFill{} = fill], nil, []} = Matching.match(taker, asks)

      assert fill.taker_id == taker.id
      assert fill.maker_id == hd(asks).id
      assert fill.price == 100_000
      assert fill.quantity == 50_000
      assert fill.side == :buy
    end
  end

  describe "match/3 buy limit partial fill" do
    test "taker larger than book — partial fill" do
      taker = limit_order(:buy, "alice", 100_000, 80_000)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:matched, [%SpotFill{} = fill], residual, []} = Matching.match(taker, asks)

      assert fill.quantity == 50_000
      assert residual != nil
      assert residual.remaining == 30_000
    end
  end

  describe "match/3 sell limit" do
    test "sell limit matches against bid book" do
      taker = limit_order(:sell, "alice", 99_000, 50_000)
      bids = [resting_order(:buy, "bob", 100_000, 50_000)]

      assert {:matched, [%SpotFill{} = fill], nil, []} = Matching.match(taker, bids)

      assert fill.price == 100_000
      assert fill.side == :sell
    end
  end

  describe "match/3 market buy" do
    test "market buy fills against asks" do
      {:ok, taker} = Order.market(@pair, "alice", :buy, 50_000)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:matched, [%SpotFill{}], nil, []} = Matching.match(taker, asks)
    end

    test "market buy with no liquidity — rejected" do
      {:ok, taker} = Order.market(@pair, "alice", :buy, 50_000)

      assert {:rejected, %SpotOrderRejected{reason: :no_liquidity}, []} =
               Matching.match(taker, [])
    end
  end

  # --- Time-in-Force ---

  describe "match/3 GTC" do
    test "GTC limit with no liquidity — rests on book" do
      taker = limit_order(:buy, "alice", 100_000, 50_000, tif: :gtc)

      assert {:resting, %SpotOrderResting{order: resting}} = Matching.match(taker, [])
      assert resting.state == :open
    end
  end

  describe "match/3 IOC" do
    test "IOC partial fill — fills discarded remainder" do
      taker = limit_order(:buy, "alice", 100_000, 80_000, tif: :ioc)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:matched, [%SpotFill{quantity: 50_000}], nil, []} = Matching.match(taker, asks)
    end

    test "IOC with no liquidity — rejected" do
      taker = limit_order(:buy, "alice", 100_000, 50_000, tif: :ioc)

      assert {:rejected, %SpotOrderRejected{reason: :no_liquidity}, []} =
               Matching.match(taker, [])
    end
  end

  describe "match/3 FOK" do
    test "FOK insufficient liquidity — rejected" do
      taker = limit_order(:buy, "alice", 100_000, 80_000, tif: :fok)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:rejected, %SpotOrderRejected{reason: :insufficient_liquidity}, _book} =
               Matching.match(taker, asks)
    end

    test "FOK exact fill — matched" do
      taker = limit_order(:buy, "alice", 100_000, 50_000, tif: :fok)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:matched, [%SpotFill{}], nil, []} = Matching.match(taker, asks)
    end
  end

  # --- Self-Trade Prevention ---

  describe "match/3 self-trade prevention" do
    test "skip orders from same owner" do
      taker = limit_order(:buy, "alice", 100_000, 50_000)

      asks = [
        resting_order(:sell, "alice", 100_000, 50_000),
        resting_order(:sell, "bob", 100_000, 50_000)
      ]

      assert {:matched, [%SpotFill{} = fill], nil, remaining} =
               Matching.match(taker, asks, stp_owner: "alice")

      assert fill.maker_owner == "bob"
      # Alice's order is preserved on the book (not consumed)
      assert length(remaining) == 1
      assert hd(remaining).owner == "alice"
    end
  end

  # --- Book Management ---

  describe "insert_order/2 bids" do
    test "maintains price-time priority for bids (descending)" do
      bid_102 = resting_order(:buy, "b", 102_000, 10_000)

      book = [bid_102]
      new_order = limit_order(:buy, "c", 101_000, 10_000)
      updated = Matching.insert_order(book, new_order)

      prices = Enum.map(updated, & &1.price)
      assert prices == [102_000, 101_000]
    end

    test "bids sorted descending by price" do
      book = []

      o1 = limit_order(:buy, "a", 99_000, 10_000)
      o2 = limit_order(:buy, "b", 101_000, 10_000)
      o3 = limit_order(:buy, "c", 100_000, 10_000)

      book = Matching.insert_order(book, o1)
      book = Matching.insert_order(book, o2)
      book = Matching.insert_order(book, o3)

      prices = Enum.map(book, & &1.price)
      assert prices == [101_000, 100_000, 99_000]
    end
  end

  describe "insert_order/2 asks" do
    test "maintains price-time priority for asks (ascending)" do
      book = []

      o1 = limit_order(:sell, "a", 102_000, 10_000)
      o2 = limit_order(:sell, "b", 100_000, 10_000)
      o3 = limit_order(:sell, "c", 101_000, 10_000)

      book = Matching.insert_order(book, o1)
      book = Matching.insert_order(book, o2)
      book = Matching.insert_order(book, o3)

      prices = Enum.map(book, & &1.price)
      assert prices == [100_000, 101_000, 102_000]
    end
  end

  describe "cancel_order/2" do
    test "removes order by ID" do
      o1 = resting_order(:buy, "alice", 100_000, 10_000)
      o2 = resting_order(:buy, "bob", 99_000, 10_000)
      book = [o1, o2]

      {cancelled, remaining} = Matching.cancel_order(book, o1.id)
      assert cancelled.state == :cancelled
      assert cancelled.id == o1.id
      assert length(remaining) == 1
    end

    test "returns nil for unknown ID" do
      o1 = resting_order(:buy, "alice", 100_000, 10_000)
      {cancelled, remaining} = Matching.cancel_order([o1], "nonexistent")
      assert cancelled == nil
      assert length(remaining) == 1
    end
  end

  describe "cancel_all/2" do
    test "removes all from owner" do
      o1 = resting_order(:buy, "alice", 100_000, 10_000)
      o2 = resting_order(:buy, "alice", 99_000, 10_000)
      o3 = resting_order(:buy, "bob", 98_000, 10_000)
      book = [o1, o2, o3]

      {cancelled, surviving} = Matching.cancel_all(book, "alice")
      assert length(cancelled) == 2
      assert Enum.all?(cancelled, &(&1.state == :cancelled))
      assert length(surviving) == 1
      assert hd(surviving).owner == "bob"
    end
  end

  # --- Book Summary ---

  describe "book_summary/1" do
    test "returns correct best bid/ask/spread" do
      bids = [
        resting_order(:buy, "a", 100_000, 10_000),
        resting_order(:buy, "b", 99_000, 20_000)
      ]

      asks = [
        resting_order(:sell, "c", 101_000, 15_000),
        resting_order(:sell, "d", 102_000, 25_000)
      ]

      summary = Matching.book_summary(%{bids: bids, asks: asks})
      assert summary.best_bid == 100_000
      assert summary.best_ask == 101_000
      assert summary.spread == 1_000
      assert summary.bid_liquidity == 30_000
      assert summary.ask_liquidity == 40_000
      assert summary.bid_count == 2
      assert summary.ask_count == 2
    end

    test "empty book returns nils" do
      summary = Matching.book_summary(%{bids: [], asks: []})
      assert summary.best_bid == nil
      assert summary.best_ask == nil
      assert summary.spread == nil
      assert summary.bid_liquidity == 0
      assert summary.ask_liquidity == 0
    end
  end

  # --- Multiple Partial Fills ---

  describe "match/3 multiple partial fills" do
    test "one taker consumes N makers" do
      taker = limit_order(:buy, "alice", 100_000, 100_000)

      asks = [
        resting_order(:sell, "bob", 99_000, 30_000),
        resting_order(:sell, "carol", 99_500, 30_000),
        resting_order(:sell, "dave", 100_000, 40_000)
      ]

      assert {:matched, fills, nil, []} = Matching.match(taker, asks)
      assert length(fills) == 3

      total_filled = Enum.reduce(fills, 0, &(&1.quantity + &2))
      assert total_filled == 100_000
    end
  end

  describe "match/3 fill price" do
    test "fill price is always maker's price" do
      taker = limit_order(:buy, "alice", 105_000, 50_000)
      asks = [resting_order(:sell, "bob", 100_000, 50_000)]

      assert {:matched, [fill], nil, []} = Matching.match(taker, asks)
      assert fill.price == 100_000
    end
  end
end
