# Bookie

Stateless matching engine primitives: orders, positions, price-time priority matching with partial fills, depth aggregation, and fee calculation.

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
┌─────────────────────────────────────────────────────────────────┐
│                           bookie                                │
│                                                                 │
│  Events In                              Events Out              │
│  ──────────                             ──────────              │
│  OrderSubmitted ──►┌──────────────┐───► OrderMatched (N fills)  │
│                    │   Matching   │───► OrderResting            │
│                    └──────────────┘───► OrderRejected           │
│                                   └───► MatchingFailed          │
│                                                                 │
│  (mark_price) ────►┌──────────────┐───► OrderLiquidated         │
│                    │  Sweep Liqs  │                             │
│                    └──────────────┘                             │
│                                                                 │
│  (now) ───────────►┌──────────────┐───► OrderExpired            │
│                    │ Sweep Expiry │                             │
│                    └──────────────┘                             │
│                                                                 │
│  (order_book) ────►┌──────────────┐───► depth_data              │
│                    │    Depth     │                             │
│                    └──────────────┘                             │
│                                                                 │
│  (Stateless - app manages ETS/persistence)                      │
└─────────────────────────────────────────────────────────────────┘
```

## Modules

| Module | Purpose |
|--------|---------|
| `Bookie.Order` | Order creation (limit/market), validation, triggers, state transitions, partial fills |
| `Bookie.Position` | Position lifecycle, PnL, liquidation calculations |
| `Bookie.Matching` | Price-time priority matching, partial fills, TIF, STP modes, triggers, book diff/serialization |
| `Bookie.Depth` | Order book depth aggregation for charts |
| `Bookie.Fee` | Fee calculation (10 bps taker, 10 minimum) |
| `Bookie.Events` | Input/output event structs |

## Usage

### Creating Orders

```elixir
alias Bookie.Order

# Open a long position (defaults to GTC)
{:ok, order} = Order.long("pubkey_hex", 10_000, 100, Decimal.new("100000"))
# => %Order{order_side: :open_long, stake: 10_000, remaining: 10_000, time_in_force: :gtc}

# Open a short position
{:ok, order} = Order.short("pubkey_hex", 10_000, 100, Decimal.new("100000"))

# Close a position
{:ok, order} = Order.close("pubkey_hex", "position_id")

# Time-in-force options
{:ok, order} = Order.long("pk", 10_000, 100, price, time_in_force: :ioc)   # Immediate-or-cancel
{:ok, order} = Order.long("pk", 10_000, 100, price, time_in_force: :fok)   # Fill-or-kill
{:ok, order} = Order.long("pk", 10_000, 100, price, time_in_force: :post_only)  # Maker only
{:ok, order} = Order.long("pk", 10_000, 100, price,
  time_in_force: :gtd, expires_at: ~U[2026-04-01 00:00:00Z])  # Good-till-date

# Market orders (no entry price, implicitly IOC)
{:ok, order} = Order.market_long("pubkey_hex", 10_000, 100)
{:ok, order} = Order.market_short("pubkey_hex", 10_000, 100)

# Reduce-only (can only reduce an existing position, never increase)
{:ok, order} = Order.long("pk", 10_000, 100, price, reduce_only: true)

# Trigger orders (stop-loss / take-profit)
{:ok, order} = Order.long("pk", 10_000, 100, price,
  trigger_price: Decimal.new("99000"), trigger_condition: :lte)  # Stop-loss
{:ok, order} = Order.long("pk", 10_000, 100, price,
  trigger_price: Decimal.new("105000"), trigger_condition: :gte)  # Take-profit

# With custom ID and time (for deterministic testing)
{:ok, order} = Order.long("pubkey_hex", 10_000, 100, Decimal.new("100000"),
  id_fn: fn -> "my_id" end,
  now_fn: fn -> DateTime.utc_now() end,
  hash_fn: fn pk -> :crypto.hash(:sha256, pk) |> Base.encode16(case: :lower) |> binary_part(0, 32) end
)
```

### Matching Orders

```elixir
alias Bookie.Matching

mark_price = Decimal.new("100000")
{:ok, taker} = Order.long("alice", 30_000, 100, mark_price)

# Match walks the book with price-time priority, producing N fills
case Matching.match(taker, book_side, mark_price) do
  {:matched, fills, nil, remaining_book} ->
    # Taker fully filled — fills is a list of OrderMatched events
    # Each fill has linked long_position + short_position
    # remaining_book = opposite side with consumed makers removed

  {:matched, fills, residual, remaining_book} ->
    # Taker partially filled — residual has remaining > 0
    # Caller decides whether to rest the residual (GTC/GTD do, IOC discards)

  {:resting, %OrderResting{order: resting}} ->
    # No counterparty found, caller appends resting to own book side

  {:rejected, %OrderRejected{reason: reason}, book} ->
    # FOK insufficient liquidity, post-only would match, IOC no liquidity

  {:error, :price_slippage_too_high, %MatchingFailed{}, restored_book} ->
    # Match price too far from mark price, book restored
end

# Process a batch of orders
result = Matching.process_batch(orders, %{bids: [], asks: []}, mark_price)
# => %{matched: [...], resting: [...], rejected: [...], errors: [...], book: %{bids: [...], asks: [...]}}

# Sweep resting orders that should be liquidated
{liquidated_events, surviving} = Matching.sweep_liquidations(resting_orders, mark_price)

# Sweep expired GTD orders
{expired_events, surviving} = Matching.sweep_expired(resting_orders, DateTime.utc_now())

# Amend a resting order (price change loses time priority)
{:ok, %OrderAmended{}, updated_book} = Matching.amend_order(book_side, order_id,
  entry_price: Decimal.new("101000"))

# Insert into a pre-sorted book (maintains price-time order)
updated_book = Matching.insert_sorted(book_side, resting_order, :asks)

# Cancel a single order from the book
{:ok, cancelled_order, updated_book} = Matching.cancel_order(book_side, order_id)

# Cancel all orders from a pubkey
{cancelled_orders, surviving_book} = Matching.cancel_all(book_side, "pubkey_hex")

# Book summary (best bid/ask, spread, liquidity, counts)
summary = Matching.book_summary(%{bids: bids, asks: asks})
# => %{best_bid: Decimal, best_ask: Decimal, spread: Decimal,
#       bid_liquidity: 50_000, ask_liquidity: 30_000,
#       bid_count: 5, ask_count: 3}

# Validate book invariants (all resting, correct sides, no duplicates)
:ok = Matching.validate_book(%{bids: bids, asks: asks})

# Minimum fill size (fills below this are skipped to prevent dust positions)
Matching.min_fill()
# => 1_000

# Market orders (no entry price, skip slippage, implicitly IOC)
{:ok, market_taker} = Order.market_long("alice", 30_000, 100)
{:matched, fills, nil, remaining} = Matching.match(market_taker, asks, mark_price)

# Trigger orders (stop-loss / take-profit)
{:ok, stop_loss} = Order.short("alice", 10_000, 100, mark_price,
  trigger_price: Decimal.new("99000"), trigger_condition: :lte)
{triggered, waiting} = Matching.check_triggers(resting_triggers, mark_price)
# => triggered orders should be submitted for matching by the caller

# Self-trade prevention modes
{:matched, fills, nil, book} = Matching.match(taker, book_side, mark_price,
  stp_mode: :cancel_resting)   # cancel the resting maker
# Modes: :skip (default), :cancel_resting, :cancel_incoming, :cancel_both

# Book diffing (for incremental WebSocket updates)
diff = Matching.book_diff(old_book, new_book)
# => %{bids: %{added: [...], removed: [...], changed: [...]},
#       asks: %{added: [...], removed: [...], changed: [...]}}

# Match result summary
summary = Matching.match_summary(fills)
# => %{fill_count: 3, total_filled: 30_000, avg_price: Decimal, makers: [...]}

# Book serialization (for JSON persistence)
json_data = Matching.serialize_book(%{bids: bids, asks: asks})
{:ok, book} = Matching.deserialize_book(json_data)

# Reduce-only validation (caller provides current position size)
:ok = Matching.validate_reduce_only(order, 10_000)
# => {:error, :reduce_only_exceeds_position} if order > position

# Price band validation (reject obviously mispriced orders)
:ok = Matching.validate_price_band(order, mark_price)
# => {:error, :price_out_of_band} if too far from mark

# Sequence numbers for event ordering
{sequenced_fills, next_sequence} = Matching.with_sequences(fills, 0)

# VWAP from fills
vwap = Matching.vwap(fills)
# => Decimal.new("100150")

# Mid-price and extended book metrics
mid = Matching.mid_price(%{bids: bids, asks: asks})
metrics = Matching.book_metrics(%{bids: bids, asks: asks})
# => %{best_bid: ..., best_ask: ..., spread: ..., mid_price: ...,
#       imbalance: 0.5, total_liquidity: 40_000, ...}
```

### Position Calculations

```elixir
alias Bookie.Position

# Create and open a position
{:ok, pos} = Position.new(%{pubkey: "pk", side: :long, leverage: 100, stake: 10_000})
{:ok, open} = Position.open(pos, Decimal.new("100000"))

# Calculate unrealized PnL
pnl = Position.calculate_pnl(open, Decimal.new("101000"))
# => 10_000 (1% of 1M size)

# Calculate PnL capped by counterparty stake (for settlement)
capped = Position.calculate_pnl_capped(open, Decimal.new("150000"), 5_000)
# => 5_000 (capped at counterparty's stake)

# Liquidation price
liq = Position.calculate_liquidation_price(Decimal.new("100000"), :long, 100)
# => Decimal.new("99500.00")

# Check if should liquidate
Position.should_liquidate?(open, Decimal.new("99000"))
# => true
```

### Depth Aggregation

```elixir
alias Bookie.Depth

order_book = %{
  bids: [%{entry_price: Decimal.new("100000"), stake: 5_000}, ...],
  asks: [%{entry_price: Decimal.new("100500"), stake: 3_000}, ...]
}

depth = Depth.aggregate(order_book)
# => %{bids: [...], asks: [...], mid_price: 100250.0, spread: 500.0}

chart_data = Depth.format_for_chart(depth)
# => %{bids: [[price, cumulative], ...], asks: [...]}
```

### Fee Calculation

```elixir
alias Bookie.Fee

Fee.calculate(1_000_000)
# => 1_000 (10 bps of 1M)

Fee.breakdown(10_000, 100)
# => %{notional: 1_000_000, fee: 1_000, total_required: 11_000}
```

## Events

### Input Events

| Event | Description |
|-------|-------------|
| `OrderSubmitted` | Request to submit an order |
| `BatchSubmitted` | Request to process a batch of orders |

### Output Events

| Event | Description |
|-------|-------------|
| `OrderMatched` | Two orders matched, positions created (includes fees, optional sequence) |
| `OrderResting` | Order added to book, waiting for counterparty |
| `OrderRejected` | FOK/IOC/post-only rejection |
| `OrderLiquidated` | Resting order liquidated at mark price |
| `OrderExpired` | GTD order past expiry |
| `OrderAmended` | Resting order price/size changed |
| `MatchingFailed` | Match failed (slippage, etc.) |

## Time-in-Force

| TIF | Behavior |
|-----|----------|
| `gtc` | Fill what you can, rest the remainder (default) |
| `ioc` | Fill what you can, discard the rest |
| `fok` | Fill entire amount or reject completely |
| `post_only` | Rejected if it would match immediately |
| `gtd` | Like GTC but with an expiry time |

## Self-Trade Prevention

| Mode | Behavior |
|------|----------|
| `:skip` | Skip self-match orders, leave on book (default) |
| `:cancel_resting` | Cancel the resting maker order, continue matching |
| `:cancel_incoming` | Reject the incoming taker |
| `:cancel_both` | Cancel resting maker, reject taker |

## Architecture

Bookie is **stateless** — apps manage their own:

- ETS tables for order book storage
- Position persistence (ETS, DETS, JSONL)
- Oracle price feeds
- PubSub broadcasts
- Credit/balance management

Example app integration:

```elixir
defmodule MyApp.MatchingEngine do
  use GenServer

  def handle_cast({:submit, order}, state) do
    mark_price = MyApp.Oracle.get_price(:btc_usd)
    book_side = get_opposite_side(state.book, order)

    case Bookie.Matching.match(order, book_side, mark_price) do
      {:matched, fills, residual, remaining} ->
        # Persist each fill's position pair
        for fill <- fills do
          :ets.insert(:positions, {fill.long_position.id, fill.long_position})
          :ets.insert(:positions, {fill.short_position.id, fill.short_position})
          Phoenix.PubSub.broadcast(MyApp.PubSub, "trades", {:matched, fill})
        end

        # Update opposite side
        new_book = put_in(state.book[opposite_side(order)], remaining)

        # Rest residual if partially filled
        new_book = if residual do
          {:ok, resting} = Bookie.Order.rest(residual)
          this_side = if order.order_side == :open_long, do: :bids, else: :asks
          Bookie.Matching.insert_sorted(new_book[this_side], resting, this_side)
          |> then(&put_in(new_book[this_side], &1))
        else
          new_book
        end

        {:noreply, %{state | book: new_book}}

      {:resting, event} ->
        this_side = if order.order_side == :open_long, do: :bids, else: :asks
        new_book = Bookie.Matching.insert_sorted(state.book[this_side], event.order, this_side)
        |> then(&put_in(state.book[this_side], &1))
        {:noreply, %{state | book: new_book}}

      {:rejected, _event, _book} ->
        {:noreply, state}
    end
  end
end
```

## Development

### Pre-commit Hook

```bash
# Enable pre-commit hooks (format, credo, tests, dialyzer)
git config core.hooksPath hooks
```

### Testing

```bash
# Run tests
mix test

# Run with coverage
mix coveralls

# Check code style
mix credo --strict
```

## Dependencies

```elixir
defp deps do
  [
    {:core, path: "../core"},
    {:decimal, "~> 2.1"},
    {:jason, "~> 1.4"}
  ]
end
```

## License

MIT
