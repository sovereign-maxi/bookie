defmodule Bookie do
  @moduledoc """
  Stateless matching engine for spot and futures trading.

  Price-time priority matching with partial fills, depth aggregation,
  and fee calculation. No GenServers, no ETS, no state management.
  The parent application manages all persistence and process lifecycle.

  ## Spot Trading (`Bookie.Spot.*`)

  | Module | Purpose |
  |--------|---------|
  | `Bookie.Spot.Order` | Buy/sell orders (limit/market), state transitions |
  | `Bookie.Spot.Matching` | Price-time priority matching, TIF, STP |
  | `Bookie.Spot.Depth` | Order book depth aggregation |
  | `Bookie.Spot.Fee` | Maker/taker fee calculation |
  | `Bookie.Spot.Events` | Fill, resting, rejected event structs |

  ## Futures Trading (`Bookie.Futures.*`)

  | Module | Purpose |
  |--------|---------|
  | `Bookie.Futures.Order` | Long/short orders, triggers, liquidation |
  | `Bookie.Futures.Position` | Position lifecycle, PnL, liquidation |
  | `Bookie.Futures.Matching` | P2P matching, slippage, sweeps |
  | `Bookie.Futures.Depth` | Order book depth aggregation |
  | `Bookie.Futures.Fee` | Taker fee calculation |
  | `Bookie.Futures.Events` | Match, resting, liquidated event structs |
  """
end
