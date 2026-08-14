# Bookie

The house always wins.

Stateless matching engine primitives for spot and futures trading: price-time priority matching with partial fills, order lifecycle, depth aggregation, and fee calculation. No GenServers, no ETS, no state management. The parent application manages all persistence and process lifecycle.

Source: [github.com/sovereign-maxi/bookie](https://github.com/sovereign-maxi/bookie)

## Installation

Add `bookie` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:bookie, path: "../bookie"}
  ]
end
```

## Overview

```
┌──────────────────────────────────────────────────────────────────────┐
│                              bookie                                  │
│                                                                      │
│  Spot ─────────────────────────────────────────────────────────────  │
│                                                                      │
│  ┌───────────────┐  ┌────────────────┐  ┌──────────────────────────┐ │
│  │     Order     │  │    Matching    │  │           Fee            │ │
│  │(limit/market) │  │ (price-time)   │  │     (maker/taker)        │ │
│  └───────────────┘  └────────────────┘  └──────────────────────────┘ │
│                                                                      │
│  ┌───────────────┐  ┌────────────────┐                               │
│  │     Depth     │  │    Events      │                               │
│  │(aggregation)  │  │(fill/rest/rej) │                               │
│  └───────────────┘  └────────────────┘                               │
│                                                                      │
│  Futures ──────────────────────────────────────────────────────────  │
│                                                                      │
│  ┌───────────────┐  ┌────────────────┐  ┌──────────────────────────┐ │
│  │     Order     │  │   Position     │  │        Matching          │ │
│  │(long/short/   │  │  (PnL, liq)    │  │   (P2P, slippage)        │ │
│  │ close)        │  │                │  │                          │ │
│  └───────────────┘  └────────────────┘  └──────────────────────────┘ │
│                                                                      │
│  ┌───────────────┐  ┌────────────────┐  ┌──────────────────────────┐ │
│  │     Depth     │  │      Fee       │  │         Events           │ │
│  │(aggregation)  │  │   (taker)      │  │  (match/liq/amend)       │ │
│  └───────────────┘  └────────────────┘  └──────────────────────────┘ │
│                                                                      │
│  Stateless -- the consuming app manages persistence,                 │
│  book storage, process lifecycle, and PubSub.                        │
└──────────────────────────────────────────────────────────────────────┘
```

## Modules

### Spot

| Module | Purpose |
|--------|---------|
| `Bookie.Spot.Order` | Buy/sell orders (limit/market), state transitions, partial fills |
| `Bookie.Spot.Matching` | Price-time priority matching, TIF (GTC/IOC/FOK), self-trade prevention, book management |
| `Bookie.Spot.Depth` | Order book depth aggregation by price level with cumulative quantities |
| `Bookie.Spot.Fee` | Maker/taker fee calculation (20 bps taker, 10 bps maker, 1 min) |
| `Bookie.Spot.Events` | `SpotFill`, `SpotOrderResting`, `SpotOrderRejected` event structs |

### Futures

| Module | Purpose |
|--------|---------|
| `Bookie.Futures.Order` | Long/short/close orders, triggers, liquidation prices, reduce-only, amend |
| `Bookie.Futures.Position` | Position lifecycle, PnL (capped), liquidation calculation |
| `Bookie.Futures.Matching` | P2P matching, slippage protection, sweeps (liquidation + expiry), book diff |
| `Bookie.Futures.Depth` | Order book depth aggregation for charts |
| `Bookie.Futures.Fee` | Taker fee calculation (10 bps, 10 min) |
| `Bookie.Futures.Events` | `OrderMatched`, `OrderResting`, `OrderLiquidated`, `OrderRejected`, `OrderAmended`, `OrderExpired`, `MatchingFailed` |

## Usage — Spot

### Order Creation

```elixir
alias Bookie.Spot.Order

# Limit buy
{:ok, order} = Order.limit("BTC/XMR", "alice", :buy, 100_000, 50_000)
# => %Order{side: :buy, price: 100_000, quantity: 50_000, state: :pending}

# Limit sell
{:ok, order} = Order.limit("BTC/XMR", "alice", :sell, 101_000, 30_000)

# Market buy (price is nil)
{:ok, order} = Order.market("BTC/XMR", "alice", :buy, 50_000)

# State transitions
{:ok, resting} = Order.rest(order)       # pending -> open
{:ok, filled}  = Order.fill(order, qty)  # remaining decremented
{:ok, dead}    = Order.cancel(resting)   # open -> cancelled
{:ok, dead}    = Order.reject(order, :no_liquidity)  # pending -> rejected
```

### Matching

```elixir
alias Bookie.Spot.Matching

# Match a taker against the opposite book side
case Matching.match(taker, book_side) do
  {:matched, fills, nil, remaining_book} ->
    # Fully filled. fills = [%SpotFill{}], remaining_book = updated opposite side

  {:matched, fills, residual, remaining_book} ->
    # Partially filled (GTC). residual has remaining > 0

  {:resting, %SpotOrderResting{order: resting}} ->
    # No match (GTC limit). Caller inserts into book.

  {:rejected, %SpotOrderRejected{reason: reason}, book} ->
    # FOK insufficient liquidity / market with no liquidity
end

# Self-trade prevention
{:matched, fills, nil, book} = Matching.match(taker, asks, stp_owner: "alice")

# Book management
updated = Matching.insert_order(book_side, order)       # maintains price-time priority
{cancelled, remaining} = Matching.cancel_order(book, id)
{cancelled, surviving} = Matching.cancel_all(book, "alice")

# Book summary
summary = Matching.book_summary(%{bids: bids, asks: asks})
# => %{best_bid: 100_000, best_ask: 101_000, spread: 1_000,
#       bid_liquidity: 50_000, ask_liquidity: 30_000,
#       bid_count: 5, ask_count: 3}
```

### Depth Aggregation

```elixir
alias Bookie.Spot.Depth

depth = Depth.aggregate(%{bids: bids, asks: asks})
# => %{bids: [%{price: 100_000, quantity: 30_000, order_count: 2, cumulative: 30_000}, ...],
#       asks: [...], timestamp: ...}

# Limit depth levels
depth = Depth.aggregate(%{bids: bids, asks: asks}, levels: 10)
```

### Fee Calculation

```elixir
alias Bookie.Spot.Fee

Fee.taker_fee(1_000_000)        # => 2_000 (20 bps)
Fee.maker_fee(1_000_000)        # => 1_000 (10 bps)

Fee.calculate(100_000, 50_000)
# => %{notional: 5_000_000_000, taker_fee: 1_000_000, maker_fee: 500_000}

Fee.schedule()
# => %{taker_bps: 20, maker_bps: 10, taker_percent: 0.2, maker_percent: 0.1, min_fee: 1}
```

## Usage — Futures

### Order Creation

```elixir
alias Bookie.Futures.Order

{:ok, order} = Order.long("pubkey", 10_000, 100, Decimal.new("100000"))
{:ok, order} = Order.short("pubkey", 10_000, 100, Decimal.new("100000"))
{:ok, order} = Order.close("pubkey", "position_id")

# Market orders (no entry price, implicitly IOC)
{:ok, order} = Order.market_long("pubkey", 10_000, 100)

# Time-in-force: :gtc, :ioc, :fok, :post_only, :gtd
{:ok, order} = Order.long("pk", 10_000, 100, price, time_in_force: :ioc)

# Triggers (stop-loss / take-profit)
{:ok, order} = Order.long("pk", 10_000, 100, price,
  trigger_price: Decimal.new("99000"), trigger_condition: :lte)
```

### Matching

```elixir
alias Bookie.Futures.Matching

case Matching.match(taker, book_side, mark_price) do
  {:matched, fills, residual, remaining_book} -> # ...
  {:resting, %OrderResting{}} -> # ...
  {:rejected, %OrderRejected{}, book} -> # ...
  {:error, :price_slippage_too_high, %MatchingFailed{}, restored_book} -> # ...
end

# Sweeps
{liquidated, surviving} = Matching.sweep_liquidations(resting, mark_price)
{expired, surviving} = Matching.sweep_expired(resting, DateTime.utc_now())
```

### Position Calculations

```elixir
alias Bookie.Futures.Position

{:ok, pos} = Position.new(%{pubkey: "pk", side: :long, leverage: 100, stake: 10_000})
{:ok, open} = Position.open(pos, Decimal.new("100000"))

pnl = Position.calculate_pnl(open, Decimal.new("101000"))
liq = Position.calculate_liquidation_price(Decimal.new("100000"), :long, 100)
```

## Events

### Spot Events

| Event | Description |
|-------|-------------|
| `SpotFill` | Trade between taker and maker (trade_id, pair, price, quantity, side) |
| `SpotOrderResting` | Limit order added to book, waiting for match |
| `SpotOrderRejected` | FOK/IOC/market rejection (reason: no_liquidity, insufficient_liquidity) |

### Futures Events

| Event | Description |
|-------|-------------|
| `OrderMatched` | Two orders matched, linked positions created (includes fees, sequence) |
| `OrderResting` | Order added to book, waiting for counterparty |
| `OrderRejected` | FOK/IOC/post-only rejection |
| `OrderLiquidated` | Resting order liquidated at mark price |
| `OrderExpired` | GTD order past expiry |
| `OrderAmended` | Resting order price/size changed |
| `MatchingFailed` | Match failed (slippage, etc.) |

## Architecture

Bookie is **stateless** -- all functions are pure data transformations. The consuming application manages:

- Order book storage (ETS, DETS, or database)
- Position persistence
- Oracle price feeds
- PubSub broadcasts
- Credit/balance management
- Process lifecycle and supervision

Both spot and futures modules follow the same pattern: construct orders, feed them to the matching engine, handle the result events. No processes, no side effects.

## Development

### Pre-commit Hook

```bash
git config core.hooksPath hooks
```

### Testing

```bash
# Run all tests
mix test

# Unit tests only
mix test test/unit/

# Spot tests
mix test test/unit/bookie/spot/

# Futures tests
mix test test/unit/bookie/futures/

# Coverage
mix coveralls

# Code style
mix credo --strict

# Formatting
mix format --check-formatted

# Dialyzer
mix dialyzer
```

## Dependencies

```elixir
defp deps do
  [
    {:core, path: "../core"},
    {:decimal, "~> 3.0"},
    {:jason, "~> 1.4"}
  ]
end
```

## License

MIT. See [LICENSE](LICENSE).
