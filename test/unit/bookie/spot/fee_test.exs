defmodule Bookie.Spot.FeeTest do
  use ExUnit.Case, async: true

  alias Bookie.Spot.Fee

  describe "taker_fee/2" do
    test "default 20 bps" do
      # 1_000_000 * 20 / 10_000 = 2_000
      assert Fee.taker_fee(1_000_000) == 2_000
    end

    test "custom bps via opts" do
      # 1_000_000 * 30 / 10_000 = 3_000
      assert Fee.taker_fee(1_000_000, taker_bps: 30) == 3_000
    end

    test "min fee of 1" do
      # Very small notional: 10 * 20 / 10_000 = 0, floored to 1
      assert Fee.taker_fee(10) == 1
    end
  end

  describe "maker_fee/2" do
    test "default 10 bps" do
      # 1_000_000 * 10 / 10_000 = 1_000
      assert Fee.maker_fee(1_000_000) == 1_000
    end

    test "custom bps via opts" do
      # 1_000_000 * 5 / 10_000 = 500
      assert Fee.maker_fee(1_000_000, maker_bps: 5) == 500
    end

    test "min fee of 1" do
      assert Fee.maker_fee(10) == 1
    end
  end

  describe "calculate/3" do
    test "returns notional + both fees" do
      result = Fee.calculate(100_000, 50_000)
      assert result.notional == 100_000 * 50_000
      assert result.taker_fee == Fee.taker_fee(result.notional)
      assert result.maker_fee == Fee.maker_fee(result.notional)
    end

    test "accepts custom bps" do
      result = Fee.calculate(100_000, 50_000, taker_bps: 30, maker_bps: 5)
      notional = 100_000 * 50_000
      assert result.notional == notional
      assert result.taker_fee == Fee.taker_fee(notional, taker_bps: 30)
      assert result.maker_fee == Fee.maker_fee(notional, maker_bps: 5)
    end
  end

  describe "schedule/0" do
    test "returns correct map" do
      sched = Fee.schedule()
      assert sched.taker_bps == 20
      assert sched.maker_bps == 10
      assert sched.taker_percent == 20 / 100
      assert sched.maker_percent == 10 / 100
      assert sched.min_fee == 1
    end
  end
end
