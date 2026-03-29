defmodule Bookie.Futures.Fee do
  @moduledoc """
  Fee calculation for trading.

  ## Fee Schedule

  - Taker fee: 0.10% of notional value (10 bps)
  - Minimum fee: 10

  Pure calculations only. Invoice creation and collection are the
  parent application's responsibility.
  """

  @taker_fee_bps 10
  @min_fee 10

  @doc """
  Calculates the taker fee for a given notional value.

  Returns the fee amount (minimum 10).
  """
  @spec calculate(non_neg_integer()) :: non_neg_integer()
  def calculate(notional) do
    max(div(notional * @taker_fee_bps, 10_000), @min_fee)
  end

  @doc """
  Calculates all fees for opening a position.

  Returns a map with fee breakdown.
  """
  @spec breakdown(non_neg_integer(), pos_integer()) :: map()
  def breakdown(stake, leverage) do
    notional = stake * leverage
    fee = calculate(notional)

    %{
      notional: notional,
      fee: fee,
      total_required: stake + fee
    }
  end

  @doc """
  Returns the current fee schedule.
  """
  @spec schedule() :: %{taker_fee_bps: 10, taker_fee_percent: float(), min_fee: 10}
  def schedule do
    %{
      taker_fee_bps: @taker_fee_bps,
      taker_fee_percent: @taker_fee_bps / 100,
      min_fee: @min_fee
    }
  end
end
