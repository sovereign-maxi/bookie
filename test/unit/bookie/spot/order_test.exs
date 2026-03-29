defmodule Bookie.Spot.OrderTest do
  use ExUnit.Case, async: true

  alias Bookie.Spot.Order

  @pair "BTC/XMR"
  @owner "alice"

  describe "limit/5" do
    test "valid params returns {:ok, order} with correct fields" do
      assert {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      assert order.pair == @pair
      assert order.owner == @owner
      assert order.side == :buy
      assert order.price == 100_000
      assert order.quantity == 50_000
      assert order.remaining == 50_000
      assert order.order_type == :limit
      assert order.tif == :gtc
      assert order.state == :pending
      assert %DateTime{} = order.created_at
      assert is_binary(order.id)
    end

    test "sell side is valid" do
      assert {:ok, order} = Order.limit(@pair, @owner, :sell, 100_000, 50_000)
      assert order.side == :sell
    end

    test "invalid side returns error" do
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, :short, 100_000, 50_000)
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, :long, 100_000, 50_000)
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, "buy", 100_000, 50_000)
    end

    test "zero price returns error" do
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, :buy, 0, 50_000)
    end

    test "negative price returns error" do
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, :buy, -1, 50_000)
    end

    test "zero quantity returns error" do
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, :buy, 100_000, 0)
    end

    test "negative quantity returns error" do
      assert {:error, :invalid_params} = Order.limit(@pair, @owner, :buy, 100_000, -1)
    end
  end

  describe "market/4" do
    test "valid params returns {:ok, order} with price nil" do
      assert {:ok, order} = Order.market(@pair, @owner, :buy, 50_000)
      assert order.order_type == :market
      assert order.price == nil
      assert order.quantity == 50_000
      assert order.remaining == 50_000
      assert order.state == :pending
    end

    test "sell side is valid" do
      assert {:ok, order} = Order.market(@pair, @owner, :sell, 50_000)
      assert order.side == :sell
    end

    test "invalid side returns error" do
      assert {:error, :invalid_params} = Order.market(@pair, @owner, :short, 50_000)
    end

    test "zero quantity returns error" do
      assert {:error, :invalid_params} = Order.market(@pair, @owner, :buy, 0)
    end

    test "negative quantity returns error" do
      assert {:error, :invalid_params} = Order.market(@pair, @owner, :buy, -1)
    end
  end

  describe "fill/2" do
    test "full fill sets state to :filled and remaining to 0" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      assert {:ok, filled} = Order.fill(order, 50_000)
      assert filled.state == :filled
      assert filled.remaining == 0
    end

    test "partial fill sets state to :partially_filled" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      assert {:ok, partial} = Order.fill(order, 20_000)
      assert partial.state == :partially_filled
      assert partial.remaining == 30_000
    end
  end

  describe "rest/1" do
    test "pending order becomes :open" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      assert {:ok, resting} = Order.rest(order)
      assert resting.state == :open
    end

    test "partially_filled order becomes :open" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      {:ok, partial} = Order.fill(order, 10_000)
      assert {:ok, resting} = Order.rest(partial)
      assert resting.state == :open
    end

    test "filled order returns error" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      {:ok, filled} = Order.fill(order, 50_000)
      assert {:error, :invalid_state} = Order.rest(filled)
    end
  end

  describe "cancel/1" do
    test "open order becomes :cancelled" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      {:ok, resting} = Order.rest(order)
      assert {:ok, cancelled} = Order.cancel(resting)
      assert cancelled.state == :cancelled
    end

    test "pending order becomes :cancelled" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      assert {:ok, cancelled} = Order.cancel(order)
      assert cancelled.state == :cancelled
    end

    test "filled order returns error" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      {:ok, filled} = Order.fill(order, 50_000)
      assert {:error, :invalid_state} = Order.cancel(filled)
    end
  end

  describe "reject/2" do
    test "pending order gets reason" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      assert {:ok, rejected} = Order.reject(order, :no_liquidity)
      assert rejected.state == :rejected
      assert rejected.reject_reason == :no_liquidity
    end

    test "non-pending order returns error" do
      {:ok, order} = Order.limit(@pair, @owner, :buy, 100_000, 50_000)
      {:ok, resting} = Order.rest(order)
      assert {:error, :invalid_state} = Order.reject(resting, :no_liquidity)
    end
  end
end
