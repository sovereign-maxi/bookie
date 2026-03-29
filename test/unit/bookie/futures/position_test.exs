defmodule Bookie.Futures.PositionTest do
  use ExUnit.Case, async: true

  alias Bookie.Futures.Position

  @entry_price Decimal.new("100000")

  defp new_position(attrs \\ %{}) do
    defaults = %{
      pubkey: "02abc123",
      side: :long,
      leverage: 100,
      stake: 10_000,
      id_fn: fn -> "test_id" end,
      now_fn: fn -> ~U[2026-01-01 00:00:00Z] end
    }

    Position.new(Map.merge(defaults, attrs))
  end

  describe "new/1" do
    test "creates a pending position" do
      assert {:ok, pos} = new_position()
      assert pos.state == :pending
      assert pos.id == "test_id"
      assert pos.side == :long
      assert pos.leverage == 100
      assert pos.stake == 10_000
      assert pos.entry_price == nil
      assert pos.size == nil
    end

    test "rejects invalid side" do
      assert {:error, :invalid_side} = new_position(%{side: :up})
    end

    test "rejects leverage too low" do
      assert {:error, :leverage_too_low} = new_position(%{leverage: 5})
    end

    test "rejects stake too low" do
      assert {:error, :stake_too_low} = new_position(%{stake: 100})
    end
  end

  describe "open/2" do
    test "opens position with entry price" do
      {:ok, pos} = new_position()
      assert {:ok, open} = Position.open(pos, @entry_price)
      assert open.state == :open
      assert open.entry_price == @entry_price
      assert open.size == 1_000_000
      assert open.liquidation_price != nil
    end

    test "rejects opening non-pending position" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)
      assert {:error, {:invalid_state, :open}} = Position.open(open, @entry_price)
    end
  end

  describe "close/2" do
    test "closes open position with PnL" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)
      exit_price = Decimal.new("110000")
      assert {:ok, closed} = Position.close(open, exit_price)
      assert closed.state == :closed
      assert closed.exit_price == exit_price
      # 10% gain on 1M size = 100,000 sats
      assert closed.realized_pnl == 100_000
    end

    test "closes settling position" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)
      {:ok, settling} = Position.settle(open)
      assert {:ok, closed} = Position.close(settling, Decimal.new("105000"))
      assert closed.state == :closed
    end

    test "caps loss at stake" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)
      # Price drops 50% - raw PnL would be -500,000 but capped at -10,000
      exit_price = Decimal.new("50000")
      assert {:ok, closed} = Position.close(open, exit_price)
      assert closed.realized_pnl == -10_000
    end
  end

  describe "liquidate/2" do
    test "liquidates open position" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)
      assert {:ok, liq} = Position.liquidate(open, Decimal.new("99500"))
      assert liq.state == :liquidated
      assert liq.realized_pnl == -10_000
    end

    test "rejects liquidating pending position" do
      {:ok, pos} = new_position()
      assert {:error, {:invalid_state, :pending}} = Position.liquidate(pos, @entry_price)
    end
  end

  describe "calculate_pnl/2" do
    test "long profit" do
      {:ok, pos} = new_position(%{side: :long})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # 1% up = 1% of 1M size = 10,000 sats
      assert Position.calculate_pnl(open, Decimal.new("101000")) == 10_000
    end

    test "long loss" do
      {:ok, pos} = new_position(%{side: :long})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # 0.5% down = -5,000 sats
      assert Position.calculate_pnl(open, Decimal.new("99500")) == -5_000
    end

    test "short profit" do
      {:ok, pos} = new_position(%{side: :short})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # 1% down = 10,000 sats profit for short
      assert Position.calculate_pnl(open, Decimal.new("99000")) == 10_000
    end

    test "short loss" do
      {:ok, pos} = new_position(%{side: :short})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # 0.5% up = -5,000 sats
      assert Position.calculate_pnl(open, Decimal.new("100500")) == -5_000
    end

    test "returns 0 for nil entry_price" do
      {:ok, pos} = new_position()
      assert Position.calculate_pnl(pos, Decimal.new("100000")) == 0
    end
  end

  describe "calculate_pnl_capped/3" do
    test "caps profit at counterparty stake" do
      {:ok, pos} = new_position(%{side: :long})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # 50% up = 500,000 raw PnL, but counterparty only staked 5,000
      assert Position.calculate_pnl_capped(open, Decimal.new("150000"), 5_000) == 5_000
    end

    test "does not cap losses" do
      {:ok, pos} = new_position(%{side: :long})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      assert Position.calculate_pnl_capped(open, Decimal.new("99500"), 50_000) == -5_000
    end
  end

  describe "calculate_liquidation_price/3" do
    test "long liquidation price" do
      # entry * (1 - 0.5/leverage)
      liq = Position.calculate_liquidation_price(Decimal.new("100000"), :long, 100)
      assert Decimal.equal?(liq, Decimal.new("99500.00"))
    end

    test "short liquidation price" do
      # entry * (1 + 0.5/leverage)
      liq = Position.calculate_liquidation_price(Decimal.new("100000"), :short, 100)
      assert Decimal.equal?(liq, Decimal.new("100500.00"))
    end

    test "lower leverage = wider liquidation band" do
      liq_10x = Position.calculate_liquidation_price(Decimal.new("100000"), :long, 10)
      liq_100x = Position.calculate_liquidation_price(Decimal.new("100000"), :long, 100)
      # 10x has wider band (95000 vs 99500)
      assert Decimal.compare(liq_10x, liq_100x) == :lt
    end
  end

  describe "should_liquidate?/2" do
    test "long liquidated when price at or below liq price" do
      {:ok, pos} = new_position(%{side: :long})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # Liq price = 99500
      assert Position.should_liquidate?(open, Decimal.new("99500"))
      assert Position.should_liquidate?(open, Decimal.new("99000"))
      refute Position.should_liquidate?(open, Decimal.new("100000"))
    end

    test "short liquidated when price at or above liq price" do
      {:ok, pos} = new_position(%{side: :short})
      {:ok, open} = Position.open(pos, Decimal.new("100000"))
      # Liq price = 100500
      assert Position.should_liquidate?(open, Decimal.new("100500"))
      assert Position.should_liquidate?(open, Decimal.new("101000"))
      refute Position.should_liquidate?(open, Decimal.new("100000"))
    end

    test "non-open positions are never liquidatable" do
      {:ok, pos} = new_position()
      refute Position.should_liquidate?(pos, Decimal.new("0"))
    end
  end

  describe "calculate_size/2" do
    test "size = stake * leverage" do
      assert Position.calculate_size(10_000, 100) == 1_000_000
    end
  end

  describe "calculate_roi/1" do
    test "positive ROI" do
      {:ok, pos} = new_position()
      pos = %{pos | realized_pnl: 5_000}
      assert Position.calculate_roi(pos) == 50.0
    end

    test "negative ROI" do
      {:ok, pos} = new_position()
      pos = %{pos | realized_pnl: -2_000}
      assert Position.calculate_roi(pos) == -20.0
    end
  end

  describe "can_remove_stake?/2" do
    test "allows valid stake removal" do
      {:ok, pos} = new_position(%{stake: 50_000, leverage: 20})
      {:ok, open} = Position.open(pos, @entry_price)
      assert :ok = Position.can_remove_stake?(open, 10_000)
    end

    test "rejects removal below minimum stake" do
      {:ok, pos} = new_position(%{stake: 2_000})
      {:ok, open} = Position.open(pos, @entry_price)
      assert {:error, :below_minimum} = Position.can_remove_stake?(open, 1_500)
    end

    test "rejects removal that exceeds max leverage" do
      # 1M stake, 10x lev = 10M size. Removing 991k leaves 9k stake = 10M/9k = 1111x > 1000x max
      {:ok, pos} = new_position(%{stake: 1_000_000, leverage: 10})
      {:ok, open} = Position.open(pos, @entry_price)
      assert {:error, :leverage_too_high} = Position.can_remove_stake?(open, 991_000)
    end

    test "rejects for non-open positions" do
      {:ok, pos} = new_position()
      assert {:error, {:invalid_state, :pending}} = Position.can_remove_stake?(pos, 1_000)
    end
  end

  describe "recalculate_after_stake_change/2" do
    test "recalculates after adding stake" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)

      assert {:ok, changes} = Position.recalculate_after_stake_change(open, 10_000)
      assert changes.stake == 20_000
      # 1M size / 20k stake = 50x
      assert changes.leverage == 50
      assert changes.liquidation_price != nil
    end

    test "recalculates after removing stake" do
      {:ok, pos} = new_position(%{stake: 50_000, leverage: 20})
      {:ok, open} = Position.open(pos, @entry_price)

      assert {:ok, changes} = Position.recalculate_after_stake_change(open, -10_000)
      assert changes.stake == 40_000
      # 1M size / 40k stake = 25x
      assert changes.leverage == 25
    end

    test "rejects for non-open positions" do
      {:ok, pos} = new_position()

      assert {:error, {:invalid_state, :pending}} =
               Position.recalculate_after_stake_change(pos, 5_000)
    end
  end

  describe "new/1 with keyword list" do
    test "accepts keyword list" do
      assert {:ok, pos} =
               Position.new(
                 pubkey: "pk",
                 side: :long,
                 leverage: 100,
                 stake: 10_000
               )

      assert pos.side == :long
    end
  end

  describe "to_map/1" do
    test "produces JSON-safe map for open position" do
      {:ok, pos} = new_position()
      {:ok, open} = Position.open(pos, @entry_price)
      map = Position.to_map(open)

      assert map.side == "long"
      assert map.state == "open"
      assert is_binary(map.entry_price)
      assert map.leverage == 100
    end

    test "handles nil decimal fields on pending position" do
      {:ok, pos} = new_position()
      map = Position.to_map(pos)

      assert map.state == "pending"
      assert map.entry_price == nil
      assert map.exit_price == nil
      assert map.liquidation_price == nil
    end
  end
end
