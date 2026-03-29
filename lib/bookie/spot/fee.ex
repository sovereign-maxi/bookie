defmodule Bookie.Spot.Fee do
  @moduledoc """
  Spot trading fee calculation.

  Default: 20 bps taker, 10 bps maker.
  Fees are calculated on the trade's notional value (price * quantity).
  """

  @default_taker_bps 20
  @default_maker_bps 10
  @min_fee 1

  @doc "Calculate taker fee for a notional value."
  @spec taker_fee(non_neg_integer(), keyword()) :: non_neg_integer()
  def taker_fee(notional, opts \\ []) do
    bps = Keyword.get(opts, :taker_bps, @default_taker_bps)
    max(div(notional * bps, 10_000), @min_fee)
  end

  @doc "Calculate maker fee for a notional value."
  @spec maker_fee(non_neg_integer(), keyword()) :: non_neg_integer()
  def maker_fee(notional, opts \\ []) do
    bps = Keyword.get(opts, :maker_bps, @default_maker_bps)
    max(div(notional * bps, 10_000), @min_fee)
  end

  @doc "Calculate both fees for a fill."
  @spec calculate(pos_integer(), pos_integer(), keyword()) :: %{
          notional: non_neg_integer(),
          taker_fee: non_neg_integer(),
          maker_fee: non_neg_integer()
        }
  def calculate(price, quantity, opts \\ []) do
    notional = price * quantity

    %{
      notional: notional,
      taker_fee: taker_fee(notional, opts),
      maker_fee: maker_fee(notional, opts)
    }
  end

  @doc "Return the fee schedule."
  @spec schedule() :: map()
  def schedule do
    %{
      taker_bps: @default_taker_bps,
      maker_bps: @default_maker_bps,
      min_fee: @min_fee
    }
  end
end
