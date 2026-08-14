defmodule Bookie.Futures.OrderTest do
  use ExUnit.Case, async: true

  alias Bookie.Futures.Order

  @valid_pubkey "02abc123def456"
  @entry_price Decimal.new("100000")

  describe "long/4" do
    test "creates a valid long order" do
      assert {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert order.order_side == :open_long
      assert order.stake == 10_000
      assert order.leverage == 100
      assert order.entry_price == @entry_price
      assert order.state == :pending
      assert order.market == "BTCUSD"
      assert order.liquidation_price != nil
    end
  end

  describe "short/4" do
    test "creates a valid short order" do
      assert {:ok, order} = Order.short(@valid_pubkey, 10_000, 100, @entry_price)
      assert order.order_side == :open_short
      assert order.state == :pending
    end
  end

  describe "close/2" do
    test "creates a close order" do
      assert {:ok, order} = Order.close(@valid_pubkey, "pos_123")
      assert order.order_side == :close
      assert order.position_id == "pos_123"
      assert order.state == :pending
    end

    test "rejects close without position_id" do
      assert {:error, :position_id_required} = Order.close(@valid_pubkey, nil)
    end
  end

  describe "new/1 validation" do
    test "rejects nil pubkey" do
      assert {:error, :pubkey_required} =
               Order.new(pubkey: nil, order_side: :open_long, stake: 10_000, leverage: 100)
    end

    test "rejects invalid order_side" do
      assert {:error, :invalid_order_side} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :invalid,
                 stake: 10_000,
                 leverage: 100
               )
    end

    test "rejects stake below minimum" do
      assert {:error, :stake_too_low} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 stake: 500,
                 leverage: 100,
                 entry_price: @entry_price
               )
    end

    test "rejects stake above maximum" do
      assert {:error, :stake_too_high} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 stake: 2_000_000,
                 leverage: 100,
                 entry_price: @entry_price
               )
    end

    test "rejects leverage below minimum" do
      assert {:error, :leverage_too_low} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 stake: 10_000,
                 leverage: 5,
                 entry_price: @entry_price
               )
    end

    test "rejects leverage above maximum" do
      assert {:error, :leverage_too_high} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 stake: 10_000,
                 leverage: 2_000,
                 entry_price: @entry_price
               )
    end

    test "accepts custom id_fn and now_fn" do
      {:ok, order} =
        Order.new(
          pubkey: @valid_pubkey,
          order_side: :open_long,
          stake: 10_000,
          leverage: 100,
          entry_price: @entry_price,
          id_fn: fn -> "custom_id" end,
          now_fn: fn -> ~U[2026-01-01 00:00:00Z] end
        )

      assert order.id == "custom_id"
      assert order.created_at == ~U[2026-01-01 00:00:00Z]
    end

    test "accepts custom hash_fn" do
      {:ok, order} =
        Order.new(
          pubkey: @valid_pubkey,
          order_side: :open_long,
          stake: 10_000,
          leverage: 100,
          entry_price: @entry_price,
          hash_fn: fn pk -> "hashed_#{pk}" end
        )

      assert order.pubkey_hash == "hashed_#{@valid_pubkey}"
    end
  end

  describe "state transitions" do
    setup do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      %{order: order}
    end

    test "fill from pending", %{order: order} do
      assert {:ok, filled} = Order.fill(order)
      assert filled.state == :filled
      assert filled.filled_at != nil
    end

    test "rest from pending", %{order: order} do
      assert {:ok, resting} = Order.rest(order)
      assert resting.state == :resting
    end

    test "fill from resting", %{order: order} do
      {:ok, resting} = Order.rest(order)
      assert {:ok, filled} = Order.fill(resting)
      assert filled.state == :filled
    end

    test "reject from pending", %{order: order} do
      assert {:ok, rejected} = Order.reject(order, "insufficient funds")
      assert rejected.state == :rejected
      assert rejected.reject_reason == "insufficient funds"
    end

    test "cancel from pending", %{order: order} do
      assert {:ok, cancelled} = Order.cancel(order)
      assert cancelled.state == :cancelled
    end

    test "cancel from resting", %{order: order} do
      {:ok, resting} = Order.rest(order)
      assert {:ok, cancelled} = Order.cancel(resting)
      assert cancelled.state == :cancelled
    end

    test "liquidate from resting", %{order: order} do
      {:ok, resting} = Order.rest(order)
      assert {:ok, liquidated} = Order.liquidate(resting)
      assert liquidated.state == :liquidated
    end

    test "cannot fill from filled", %{order: order} do
      {:ok, filled} = Order.fill(order)
      assert {:error, {:invalid_state, :filled}} = Order.fill(filled)
    end

    test "cannot liquidate from pending", %{order: order} do
      assert {:error, {:invalid_state, :pending}} = Order.liquidate(order)
    end
  end

  describe "should_liquidate?/2" do
    test "long order liquidated when price at or below liquidation" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, Decimal.new("100000"))
      {:ok, resting} = Order.rest(order)

      # Liquidation price for 100x long at 100k = 100000 * (1 - 0.5/100) = 99500
      assert Order.should_liquidate?(resting, Decimal.new("99500"))
      assert Order.should_liquidate?(resting, Decimal.new("99000"))
      refute Order.should_liquidate?(resting, Decimal.new("100000"))
    end

    test "short order liquidated when price at or above liquidation" do
      {:ok, order} = Order.short(@valid_pubkey, 10_000, 100, Decimal.new("100000"))
      {:ok, resting} = Order.rest(order)

      # Liquidation price for 100x short at 100k = 100000 * (1 + 0.5/100) = 100500
      assert Order.should_liquidate?(resting, Decimal.new("100500"))
      assert Order.should_liquidate?(resting, Decimal.new("101000"))
      refute Order.should_liquidate?(resting, Decimal.new("100000"))
    end
  end

  describe "remaining and time_in_force" do
    test "remaining set to stake on creation" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert order.remaining == 10_000
    end

    test "defaults to GTC" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert order.time_in_force == :gtc
    end

    test "accepts time_in_force option" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price, time_in_force: :ioc)
      assert order.time_in_force == :ioc
    end

    test "rejects invalid time_in_force" do
      assert {:error, :invalid_time_in_force} =
               Order.long(@valid_pubkey, 10_000, 100, @entry_price, time_in_force: :invalid)
    end

    test "GTD requires expires_at" do
      assert {:error, :expires_at_required} =
               Order.long(@valid_pubkey, 10_000, 100, @entry_price, time_in_force: :gtd)
    end

    test "GTD accepts expires_at" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price,
          time_in_force: :gtd,
          expires_at: future
        )

      assert order.time_in_force == :gtd
      assert order.expires_at == future
    end

    test "non-GTD rejects expires_at" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)

      assert {:error, :expires_at_not_allowed} =
               Order.long(@valid_pubkey, 10_000, 100, @entry_price,
                 time_in_force: :gtc,
                 expires_at: future
               )
    end
  end

  describe "partially_fill/3" do
    test "decrements remaining" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert {:ok, updated} = Order.partially_fill(order, 3_000)
      assert updated.remaining == 7_000
      assert updated.state == :pending
    end

    test "fills when remaining reaches zero" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert {:ok, filled} = Order.partially_fill(order, 10_000)
      assert filled.remaining == 0
      assert filled.state == :filled
      assert filled.filled_at != nil
    end

    test "works on resting orders" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, resting} = Order.rest(order)
      assert {:ok, updated} = Order.partially_fill(resting, 5_000)
      assert updated.remaining == 5_000
    end

    test "rejects fill exceeding remaining" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert {:error, :fill_exceeds_remaining} = Order.partially_fill(order, 20_000)
    end

    test "rejects invalid state" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, filled} = Order.fill(order)
      assert {:error, {:invalid_state, :filled}} = Order.partially_fill(filled, 1_000)
    end
  end

  describe "expired?/2" do
    test "GTD order expired when now >= expires_at" do
      past = DateTime.add(DateTime.utc_now(), -3600, :second)

      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price,
          time_in_force: :gtd,
          expires_at: past
        )

      assert Order.expired?(order, DateTime.utc_now())
    end

    test "GTD order not expired when now < expires_at" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price,
          time_in_force: :gtd,
          expires_at: future
        )

      refute Order.expired?(order, DateTime.utc_now())
    end

    test "GTC orders never expire" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      refute Order.expired?(order, DateTime.utc_now())
    end
  end

  describe "amend/2" do
    test "amends entry price on resting order" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, resting} = Order.rest(order)

      new_price = Decimal.new("101000")
      assert {:ok, amended} = Order.amend(resting, entry_price: new_price)
      assert amended.entry_price == new_price
      assert amended.liquidation_price != resting.liquidation_price
    end

    test "amends stake on resting order" do
      {:ok, order} = Order.long(@valid_pubkey, 50_000, 100, @entry_price)
      {:ok, resting} = Order.rest(order)

      assert {:ok, amended} = Order.amend(resting, stake: 30_000)
      assert amended.stake == 30_000
      assert amended.remaining == 30_000
    end

    test "adjusts remaining by stake delta" do
      {:ok, order} = Order.long(@valid_pubkey, 50_000, 100, @entry_price)
      {:ok, resting} = Order.rest(order)
      # Partially fill first
      {:ok, partial} = Order.partially_fill(resting, 10_000)
      assert partial.remaining == 40_000

      # Increase stake by 20k, remaining should also increase by 20k
      assert {:ok, amended} = Order.amend(partial, stake: 70_000)
      assert amended.remaining == 60_000
    end

    test "rejects amending non-resting order" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert {:error, {:invalid_state, :pending}} = Order.amend(order, stake: 5_000)
    end

    test "rejects stake below minimum" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, resting} = Order.rest(order)
      assert {:error, :stake_too_low} = Order.amend(resting, stake: 100)
    end
  end

  describe "market orders" do
    test "market_long creates market order" do
      assert {:ok, order} = Order.market_long(@valid_pubkey, 10_000, 100)
      assert order.order_type == :market
      assert order.order_side == :open_long
      assert order.time_in_force == :ioc
      assert order.entry_price == nil
    end

    test "market_short creates market order" do
      assert {:ok, order} = Order.market_short(@valid_pubkey, 10_000, 100)
      assert order.order_type == :market
      assert order.order_side == :open_short
      assert order.time_in_force == :ioc
    end

    test "market? returns true for market orders" do
      {:ok, order} = Order.market_long(@valid_pubkey, 10_000, 100)
      assert Order.market?(order)
    end

    test "market? returns false for limit orders" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      refute Order.market?(order)
    end

    test "rejects invalid order_type" do
      assert {:error, :invalid_order_type} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 order_type: :stop,
                 stake: 10_000,
                 leverage: 100,
                 entry_price: @entry_price
               )
    end

    test "rejects market order without explicit :ioc time in force" do
      assert {:error, :market_order_must_be_ioc} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 order_type: :market,
                 stake: 10_000,
                 leverage: 100
               )
    end

    test "rejects market order with non-IOC time in force" do
      assert {:error, :market_order_must_be_ioc} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 order_type: :market,
                 time_in_force: :fok,
                 stake: 10_000,
                 leverage: 100
               )
    end

    test "accepts market order with explicit :ioc time in force" do
      assert {:ok, order} =
               Order.new(
                 pubkey: @valid_pubkey,
                 order_side: :open_long,
                 order_type: :market,
                 time_in_force: :ioc,
                 stake: 10_000,
                 leverage: 100
               )

      assert order.order_type == :market
      assert order.time_in_force == :ioc
      assert order.entry_price == nil
    end
  end

  describe "trigger orders" do
    test "creates order with trigger" do
      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price,
          trigger_price: Decimal.new("99000"),
          trigger_condition: :lte
        )

      assert order.trigger_price == Decimal.new("99000")
      assert order.trigger_condition == :lte
    end

    test "triggered? returns true when GTE condition met" do
      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price,
          trigger_price: Decimal.new("105000"),
          trigger_condition: :gte
        )

      assert Order.triggered?(order, Decimal.new("105000"))
      assert Order.triggered?(order, Decimal.new("110000"))
      refute Order.triggered?(order, Decimal.new("104000"))
    end

    test "triggered? returns true when LTE condition met" do
      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price,
          trigger_price: Decimal.new("95000"),
          trigger_condition: :lte
        )

      assert Order.triggered?(order, Decimal.new("95000"))
      assert Order.triggered?(order, Decimal.new("90000"))
      refute Order.triggered?(order, Decimal.new("96000"))
    end

    test "triggered? returns false for non-trigger orders" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      refute Order.triggered?(order, Decimal.new("50000"))
    end

    test "rejects trigger_price without trigger_condition" do
      assert {:error, :trigger_condition_required} =
               Order.long(@valid_pubkey, 10_000, 100, @entry_price,
                 trigger_price: Decimal.new("99000")
               )
    end

    test "rejects trigger_condition without trigger_price" do
      assert {:error, :trigger_price_required} =
               Order.long(@valid_pubkey, 10_000, 100, @entry_price, trigger_condition: :lte)
    end
  end

  describe "reduce-only orders" do
    test "creates order with reduce_only flag" do
      {:ok, order} =
        Order.long(@valid_pubkey, 10_000, 100, @entry_price, reduce_only: true)

      assert order.reduce_only == true
    end

    test "defaults to non-reduce-only" do
      {:ok, order} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      assert order.reduce_only == false
    end

    test "reduce_only? query" do
      {:ok, ro} = Order.long(@valid_pubkey, 10_000, 100, @entry_price, reduce_only: true)
      {:ok, normal} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)

      assert Order.reduce_only?(ro)
      refute Order.reduce_only?(normal)
    end
  end

  describe "queries" do
    test "opening?/1" do
      {:ok, long} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, close} = Order.close(@valid_pubkey, "pos_123")

      assert Order.opening?(long)
      refute Order.opening?(close)
    end

    test "closing?/1" do
      {:ok, long} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, close} = Order.close(@valid_pubkey, "pos_123")

      refute Order.closing?(long)
      assert Order.closing?(close)
    end

    test "position_side/1" do
      {:ok, long} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, short} = Order.short(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, close} = Order.close(@valid_pubkey, "pos_123")

      assert Order.position_side(long) == :long
      assert Order.position_side(short) == :short
      assert Order.position_side(close) == nil
    end

    test "opposite_side/1" do
      {:ok, long} = Order.long(@valid_pubkey, 10_000, 100, @entry_price)
      {:ok, short} = Order.short(@valid_pubkey, 10_000, 100, @entry_price)

      assert Order.opposite_side(long) == :open_short
      assert Order.opposite_side(short) == :open_long
    end
  end
end
