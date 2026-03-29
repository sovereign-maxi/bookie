defmodule Bookie.Futures.FeeTest do
  use ExUnit.Case, async: true

  alias Bookie.Futures.Fee

  describe "calculate/1" do
    test "calculates 10 bps fee" do
      # 1,000,000 * 10 / 10,000 = 1,000
      assert Fee.calculate(1_000_000) == 1_000
    end

    test "enforces minimum fee" do
      # Very small notional -> fee would be < 10, floored to 10
      assert Fee.calculate(100) == 10
    end

    test "zero notional returns minimum" do
      assert Fee.calculate(0) == 10
    end
  end

  describe "breakdown/2" do
    test "returns full fee breakdown" do
      result = Fee.breakdown(10_000, 100)
      assert result.notional == 1_000_000
      assert result.fee == 1_000
      assert result.total_required == 11_000
    end
  end

  describe "schedule/0" do
    test "returns fee schedule" do
      sched = Fee.schedule()
      assert sched.taker_fee_bps == 10
      assert sched.min_fee == 10
    end
  end
end
