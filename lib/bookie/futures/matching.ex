defmodule Bookie.Futures.Matching do
  @moduledoc """
  Price-time priority P2P order matching with partial fills.

  Takes a taker order and a list of resting orders (the book side),
  walks the book producing fills until the taker is fully consumed or
  the book is exhausted. No GenServer, no ETS, no side effects.

  ## Matching Rules

  - Price-time priority: best price first, FIFO within each price level
  - Longs match against asks (lowest price first), shorts against bids (highest first)
  - Partial fills: a single taker can produce N fills against N makers
  - Self-match prevention: skip orders from the same pubkey
  - Match price is the maker's entry price (maker sets the price)
  - Slippage check: each match price must be within threshold of mark price

  ## Time-in-Force

  - `:gtc` (default) — Good till cancelled. Fill what you can, rest the remainder.
  - `:ioc` — Immediate or cancel. Fill what you can, discard the rest.
  - `:fok` — Fill or kill. Fill the entire amount or reject completely.
  - `:post_only` — Maker only. Rejected if it would match immediately.
  - `:gtd` — Good till date. Like GTC but with an expiry time.

  ## P2P Guarantees

  - Every position has a counterparty
  - Platform has zero directional risk
  - Unmatched orders rest until matched, expired, or liquidated
  """

  alias Bookie.Futures.Events.{
    MatchingFailed,
    OrderAmended,
    OrderExpired,
    OrderLiquidated,
    OrderMatched,
    OrderRejected,
    OrderResting
  }

  alias Bookie.Futures.{Fee, Order, Position}

  require Logger

  # Max price slippage: 5% = 500 basis points
  @max_slippage_bps 500

  # --- Public API ---

  @doc """
  Matches a taker order against a book side, walking the book with partial fills.

  The book is sorted by price-time priority before matching. Each fill produces
  an `OrderMatched` event with a linked position pair.

  ## Parameters

  - `taker` - The incoming order to match
  - `book_side` - List of resting orders on the opposite side
  - `mark_price` - Current oracle price for slippage check
  - `opts` - Options:
    - `:id_fn` - Zero-arity function for generating trade/position IDs
    - `:now_fn` - Zero-arity function returning current `DateTime.t()`
    - `:hash_fn` - Function `(String.t() -> String.t())` for pubkey hashing
    - `:stp_mode` - Self-trade prevention mode (default `:skip`):
      - `:skip` - Skip self-match orders, leave them on book
      - `:cancel_resting` - Cancel the resting maker order
      - `:cancel_incoming` - Reject the taker
      - `:cancel_both` - Cancel both orders

  ## Returns

  - `{:matched, [%OrderMatched{}], residual | nil, remaining_book}` - One or more fills
  - `{:resting, %OrderResting{}}` - No match, order rests (GTC/GTD only)
  - `{:rejected, %OrderRejected{}, book}` - FOK/post-only/IOC rejection
  - `{:error, reason, %MatchingFailed{}, restored_book}` - Matching failed
  """
  @spec match(Order.t(), [Order.t()], Decimal.t(), keyword()) ::
          {:matched, [OrderMatched.t()], Order.t() | nil, [Order.t()]}
          | {:resting, OrderResting.t()}
          | {:rejected, OrderRejected.t(), [Order.t()]}
          | {:error, atom(), MatchingFailed.t(), [Order.t()]}
  def match(%Order{} = taker, book_side, mark_price, opts \\ []) do
    sorted_book = sort_book_side(book_side, taker.order_side)

    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)

    case taker.time_in_force do
      :post_only ->
        handle_post_only(taker, sorted_book, mark_price, now_fn)

      :fok ->
        handle_fok(taker, sorted_book, mark_price, opts)

      _tif ->
        handle_walk(taker, sorted_book, mark_price, opts)
    end
  end

  @doc """
  Processes a batch of orders against a two-sided book.

  ## Parameters

  - `orders` - List of opening orders to process (sorted by submission time)
  - `book` - Map with `:bids` (open_long resting) and `:asks` (open_short resting)
  - `mark_price` - Current oracle price
  - `opts` - Same options as `match/4`

  ## Returns

  Map with `:matched`, `:resting`, `:rejected`, `:errors` lists and updated `:book`.
  """
  @spec process_batch([Order.t()], map(), Decimal.t(), keyword()) :: %{
          matched: [OrderMatched.t()],
          resting: [OrderResting.t()],
          rejected: [OrderRejected.t()],
          errors: [{String.t(), atom()}],
          book: map()
        }
  def process_batch(orders, book, mark_price, opts \\ []) do
    initial = %{matched: [], resting: [], rejected: [], errors: [], book: book}

    Enum.reduce(orders, initial, fn order, acc ->
      opposite = opposite_book_side(order)
      book_side = Map.get(acc.book, opposite, [])

      match_result = match(order, book_side, mark_price, opts)
      apply_batch_result(acc, order, opposite, match_result)
    end)
    |> then(fn result ->
      %{
        result
        | matched: Enum.reverse(result.matched),
          resting: Enum.reverse(result.resting),
          rejected: Enum.reverse(result.rejected)
      }
    end)
  end

  # --- Batch Result Handling ---

  defp apply_batch_result(acc, order, opposite, {:matched, fills, residual, remaining}) do
    updated_book = Map.put(acc.book, opposite, remaining)
    acc = %{acc | matched: Enum.reverse(fills) ++ acc.matched, book: updated_book}
    maybe_rest_residual(acc, order, residual)
  end

  defp apply_batch_result(acc, order, _opposite, {:resting, event}) do
    this_side = this_book_side(order)
    current = Map.get(acc.book, this_side, [])
    updated_book = Map.put(acc.book, this_side, current ++ [event.order])
    %{acc | resting: [event | acc.resting], book: updated_book}
  end

  defp apply_batch_result(acc, _order, opposite, {:rejected, event, restored}) do
    updated_book = Map.put(acc.book, opposite, restored)
    %{acc | rejected: [event | acc.rejected], book: updated_book}
  end

  defp apply_batch_result(acc, order, opposite, {:error, reason, _event, restored}) do
    updated_book = Map.put(acc.book, opposite, restored)
    %{acc | errors: [{order.id, reason} | acc.errors], book: updated_book}
  end

  defp maybe_rest_residual(acc, _order, nil), do: acc

  defp maybe_rest_residual(acc, order, residual) do
    {:ok, resting_order} = Order.rest(residual)
    this_side = this_book_side(order)
    current = Map.get(acc.book, this_side, [])
    updated_book = Map.put(acc.book, this_side, current ++ [resting_order])
    event = %OrderResting{order: resting_order}
    %{acc | resting: [event | acc.resting], book: updated_book}
  end

  @doc """
  Sweeps resting orders that should be liquidated at the given mark price.

  Returns `{liquidated_events, surviving_orders}`.
  """
  @spec sweep_liquidations([Order.t()], Decimal.t()) :: {[OrderLiquidated.t()], [Order.t()]}
  def sweep_liquidations(resting_orders, mark_price) do
    {liquidated, surviving} =
      Enum.split_with(resting_orders, fn order ->
        Order.should_liquidate?(order, mark_price)
      end)

    events =
      Enum.map(liquidated, fn order ->
        {:ok, liq_order} = Order.liquidate(order)
        %OrderLiquidated{order: liq_order}
      end)

    {events, surviving}
  end

  @doc """
  Sweeps resting orders that have expired (GTD past expiry).

  Returns `{expired_events, surviving_orders}`.
  """
  @spec sweep_expired([Order.t()], DateTime.t()) :: {[OrderExpired.t()], [Order.t()]}
  def sweep_expired(resting_orders, now) do
    {expired, surviving} =
      Enum.split_with(resting_orders, fn order ->
        Order.expired?(order, now)
      end)

    events =
      Enum.map(expired, fn order ->
        {:ok, cancelled} = Order.cancel(order)
        %OrderExpired{order: cancelled}
      end)

    {events, surviving}
  end

  @doc """
  Amends a resting order on a book side.

  Finds the order by ID, applies changes, and returns the updated book.
  If `entry_price` changes, the order loses time priority (moves to end of price level).

  ## Parameters

  - `book_side` - List of resting orders
  - `order_id` - ID of the order to amend
  - `changes` - Keyword list of changes (`:entry_price`, `:stake`)

  ## Returns

  - `{:ok, %OrderAmended{}, updated_book}` - Amendment applied
  - `{:error, reason}` - Order not found or invalid amendment
  """
  @spec amend_order([Order.t()], String.t(), keyword()) ::
          {:ok, OrderAmended.t(), [Order.t()]} | {:error, atom()}
  def amend_order(book_side, order_id, changes) do
    with {:ok, before, order, after_} <- find_order_in_book(book_side, order_id),
         {:ok, amended} <- Order.amend(order, changes) do
      updated_book = rebuild_book_after_amend(before, order, amended, after_, changes)
      event = %OrderAmended{old_order: order, new_order: amended}
      {:ok, event, updated_book}
    end
  end

  @doc """
  Calculates slippage in basis points between two prices.
  """
  @spec calculate_slippage_bps(Decimal.t(), Decimal.t()) :: non_neg_integer()
  def calculate_slippage_bps(match_price, mark_price) do
    if Decimal.equal?(mark_price, Decimal.new(0)) do
      0
    else
      diff = Decimal.abs(Decimal.sub(match_price, mark_price))
      ratio = Decimal.div(diff, mark_price)
      bps = Decimal.mult(ratio, Decimal.new(10_000))
      Decimal.to_integer(Decimal.round(bps, 0))
    end
  end

  @doc """
  Returns the maximum allowed slippage in basis points.
  """
  @spec max_slippage_bps() :: 500
  def max_slippage_bps, do: @max_slippage_bps

  @doc """
  Inserts an order into a pre-sorted book side, maintaining price-time order.

  Use this to maintain sorted book order without re-sorting the entire book.
  """
  @spec insert_sorted([Order.t()], Order.t(), :bids | :asks) :: [Order.t()]
  def insert_sorted(book_side, order, side) do
    insert_sorted_impl(book_side, order, side, [])
  end

  @doc """
  Cancels and removes an order from a book side by ID.

  Returns the cancelled order and the updated book, or an error if not found.
  """
  @spec cancel_order([Order.t()], String.t()) ::
          {:ok, Order.t(), [Order.t()]} | {:error, atom()}
  def cancel_order(book_side, order_id) do
    with {:ok, before, order, after_} <- find_order_in_book(book_side, order_id),
         {:ok, cancelled} <- Order.cancel(order) do
      {:ok, cancelled, before ++ after_}
    end
  end

  @doc """
  Cancels and removes all orders from a pubkey on a book side.

  Returns the list of cancelled orders and the surviving book.
  """
  @spec cancel_all([Order.t()], String.t()) :: {[Order.t()], [Order.t()]}
  def cancel_all(book_side, pubkey) do
    {to_cancel, surviving} = Enum.split_with(book_side, &(&1.pubkey == pubkey))

    cancelled =
      to_cancel
      |> Enum.map(&Order.cancel/1)
      |> Enum.filter(&match?({:ok, _}, &1))
      |> Enum.map(fn {:ok, c} -> c end)

    {cancelled, surviving}
  end

  @doc """
  Returns a summary of a two-sided order book.

  Useful for health checks, logging, and lightweight API responses.

  ## Returns

  Map with `:best_bid`, `:best_ask`, `:spread`, `:bid_liquidity`,
  `:ask_liquidity`, `:bid_count`, `:ask_count`.
  """
  @spec book_summary(map()) :: map()
  def book_summary(book) do
    bids = Map.get(book, :bids, [])
    asks = Map.get(book, :asks, [])

    sorted_bids = sort_book_side(bids, :open_short)
    sorted_asks = sort_book_side(asks, :open_long)

    best_bid = best_price(sorted_bids)
    best_ask = best_price(sorted_asks)

    spread = calculate_spread(best_bid, best_ask)

    %{
      best_bid: best_bid,
      best_ask: best_ask,
      spread: spread,
      bid_liquidity: sum_remaining(bids),
      ask_liquidity: sum_remaining(asks),
      bid_count: length(bids),
      ask_count: length(asks)
    }
  end

  @doc """
  Validates book invariants. Returns `:ok` or `{:error, reasons}`.

  Checks:
  - All orders are in `:resting` state
  - No duplicate order IDs
  - Bids are open_long, asks are open_short
  - All orders have `remaining > 0`
  - Best bid does not cross best ask (bid < ask)
  """
  @spec validate_book(map()) :: :ok | {:error, [atom()]}
  def validate_book(book) do
    bids = Map.get(book, :bids, [])
    asks = Map.get(book, :asks, [])

    errors =
      []
      |> check_all_resting(bids, :bids)
      |> check_all_resting(asks, :asks)
      |> check_correct_sides(bids, :open_long, :bids)
      |> check_correct_sides(asks, :open_short, :asks)
      |> check_no_duplicates(bids ++ asks)
      |> check_positive_remaining(bids ++ asks)
      |> check_no_crossing(bids, asks)

    if errors == [], do: :ok, else: {:error, errors}
  end

  @doc """
  Returns the minimum fill size.

  Fills below this amount are rejected to prevent dust positions.
  This equals `Position.min_stake()` since each fill creates a position.
  """
  @spec min_fill() :: pos_integer()
  def min_fill, do: Position.min_stake()

  @doc """
  Validates that a reduce-only order doesn't exceed the current position size.

  The caller must provide the current position size. Bookie is stateless
  and cannot look up positions.

  ## Parameters

  - `order` - The reduce-only order to validate
  - `position_size` - Current position size (0 if no position exists)

  ## Returns

  - `:ok` - Order is valid (not reduce-only, or within position size)
  - `{:error, :reduce_only_no_position}` - No position to reduce
  - `{:error, :reduce_only_exceeds_position}` - Order larger than position
  """
  @spec validate_reduce_only(Order.t(), non_neg_integer()) :: :ok | {:error, atom()}
  def validate_reduce_only(%Order{reduce_only: false}, _position_size), do: :ok
  def validate_reduce_only(%Order{reduce_only: nil}, _position_size), do: :ok

  def validate_reduce_only(%Order{reduce_only: true}, 0) do
    {:error, :reduce_only_no_position}
  end

  def validate_reduce_only(%Order{reduce_only: true} = order, position_size) do
    if order.remaining <= position_size do
      :ok
    else
      {:error, :reduce_only_exceeds_position}
    end
  end

  @doc """
  Validates that an order's entry price is within the allowed price band.

  Rejects orders whose entry price is too far from the mark price.
  Uses the same threshold as the slippage check (#{@max_slippage_bps} bps).
  Market orders and orders without an entry price are always valid.

  ## Parameters

  - `order` - The order to validate
  - `mark_price` - Current oracle price
  - `opts` - Options:
    - `:max_band_bps` - Override the default band (default: #{@max_slippage_bps})
  """
  @spec validate_price_band(Order.t(), Decimal.t(), keyword()) :: :ok | {:error, atom()}
  def validate_price_band(order, mark_price, opts \\ [])

  def validate_price_band(%Order{order_type: :market}, _mark_price, _opts), do: :ok
  def validate_price_band(%Order{entry_price: nil}, _mark_price, _opts), do: :ok

  def validate_price_band(%Order{entry_price: price}, mark_price, opts) do
    max_bps = Keyword.get(opts, :max_band_bps, @max_slippage_bps)
    bps = calculate_slippage_bps(price, mark_price)

    if bps <= max_bps do
      :ok
    else
      {:error, :price_out_of_band}
    end
  end

  @doc """
  Assigns monotonically increasing sequence numbers to a list of fill events.

  Returns `{sequenced_fills, next_sequence}`. The caller tracks the sequence
  counter across operations.

  ## Parameters

  - `fills` - List of `OrderMatched` events
  - `start_sequence` - First sequence number to assign
  """
  @spec with_sequences([OrderMatched.t()], non_neg_integer()) ::
          {[OrderMatched.t()], non_neg_integer()}
  def with_sequences(fills, start_sequence) do
    {sequenced, next} =
      Enum.map_reduce(fills, start_sequence, fn fill, seq ->
        {%{fill | sequence: seq}, seq + 1}
      end)

    {sequenced, next}
  end

  @doc """
  Calculates the volume-weighted average price from a list of fills.

  Returns `nil` for empty fills.
  """
  @spec vwap([OrderMatched.t()]) :: Decimal.t() | nil
  def vwap([]), do: nil

  def vwap(fills) do
    average_fill_price(fills)
  end

  @doc """
  Returns the mid-price of a two-sided book.

  Mid-price is the average of the best bid and best ask.
  Returns `nil` if either side is empty.
  """
  @spec mid_price(map()) :: Decimal.t() | nil
  def mid_price(book) do
    bids = Map.get(book, :bids, [])
    asks = Map.get(book, :asks, [])

    sorted_bids = sort_book_side(bids, :open_short)
    sorted_asks = sort_book_side(asks, :open_long)

    case {best_price(sorted_bids), best_price(sorted_asks)} do
      {nil, _} -> nil
      {_, nil} -> nil
      {bid, ask} -> Decimal.div(Decimal.add(bid, ask), Decimal.new(2))
    end
  end

  @doc """
  Extended book metrics including mid-price and order imbalance.

  Imbalance ratio ranges from -1.0 (all asks) to +1.0 (all bids).
  Zero means balanced liquidity.
  """
  @spec book_metrics(map()) :: map()
  def book_metrics(book) do
    summary = book_summary(book)
    mid = mid_price(book)

    total_liquidity = summary.bid_liquidity + summary.ask_liquidity

    imbalance =
      if total_liquidity > 0 do
        Decimal.div(
          Decimal.new(summary.bid_liquidity - summary.ask_liquidity),
          Decimal.new(total_liquidity)
        )
      else
        Decimal.new(0)
      end

    Map.merge(summary, %{
      mid_price: mid,
      imbalance: imbalance,
      total_liquidity: total_liquidity
    })
  end

  @doc """
  Checks which trigger orders have been activated by the current mark price.

  Returns `{triggered_orders, remaining_orders}`. Triggered orders should be
  submitted for matching by the caller.
  """
  @spec check_triggers([Order.t()], Decimal.t()) :: {[Order.t()], [Order.t()]}
  def check_triggers(orders, mark_price) do
    Enum.split_with(orders, fn order -> Order.triggered?(order, mark_price) end)
  end

  @doc """
  Computes the difference between two book snapshots.

  Returns a map of `:added`, `:removed`, and `:changed` orders for each side.
  Useful for incremental book updates over a WebSocket.
  """
  @spec book_diff(map(), map()) :: map()
  def book_diff(old_book, new_book) do
    %{
      bids: side_diff(Map.get(old_book, :bids, []), Map.get(new_book, :bids, [])),
      asks: side_diff(Map.get(old_book, :asks, []), Map.get(new_book, :asks, []))
    }
  end

  @doc """
  Summarizes a list of `OrderMatched` fill events.

  Useful for logging, analytics, and returning a compact result to the caller
  after a match or batch operation.
  """
  @spec match_summary([OrderMatched.t()]) :: map()
  def match_summary([]), do: %{fill_count: 0, total_filled: 0, prices: [], makers: []}

  def match_summary(fills) do
    %{
      fill_count: length(fills),
      total_filled: Enum.reduce(fills, 0, fn f, acc -> acc + f.stake end),
      prices: Enum.map(fills, & &1.match_price) |> Enum.uniq(),
      makers: Enum.map(fills, & &1.maker_order.pubkey) |> Enum.uniq(),
      avg_price: average_fill_price(fills),
      min_price: fills |> Enum.map(& &1.match_price) |> Enum.min(Decimal),
      max_price: fills |> Enum.map(& &1.match_price) |> Enum.max(Decimal)
    }
  end

  @doc """
  Serializes a two-sided book to a plain map suitable for JSON encoding.

  Order structs are converted to maps with string keys and Decimal values
  converted to strings.
  """
  @spec serialize_book(map()) :: map()
  def serialize_book(book) do
    %{
      "bids" => Enum.map(Map.get(book, :bids, []), &serialize_order/1),
      "asks" => Enum.map(Map.get(book, :asks, []), &serialize_order/1)
    }
  end

  @doc """
  Deserializes a plain map (from JSON) back to a two-sided book with Order structs.

  Accepts both string and atom keys. Decimal fields are parsed from strings.
  """
  @spec deserialize_book(map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def deserialize_book(data, opts \\ []) do
    bids_data = Map.get(data, "bids", Map.get(data, :bids, []))
    asks_data = Map.get(data, "asks", Map.get(data, :asks, []))

    with {:ok, bids} <- deserialize_orders(bids_data, opts),
         {:ok, asks} <- deserialize_orders(asks_data, opts) do
      {:ok, %{bids: bids, asks: asks}}
    end
  end

  # --- Private Functions ---

  # Post-only: reject only if the order would actually match — an eligible maker
  # must cross the taker's limit and pass the slippage check, mirroring the walk.
  defp handle_post_only(taker, sorted_book, mark_price, now_fn) do
    if would_match?(taker, sorted_book, mark_price, now_fn) do
      {:rejected, %OrderRejected{order: taker, reason: :would_match}, sorted_book}
    else
      {:ok, resting_order} = Order.rest(taker)
      {:resting, %OrderResting{order: resting_order}}
    end
  end

  # FOK: pre-check liquidity, then walk
  defp handle_fok(taker, sorted_book, mark_price, opts) do
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    available = sum_eligible_liquidity(taker, sorted_book, mark_price, now_fn)

    if available >= taker.remaining do
      case walk_book(taker, sorted_book, mark_price, opts, []) do
        {:ok, fills, nil, remaining_book} ->
          {:matched, fills, nil, remaining_book}

        {:ok, _fills, %Order{}, _remaining_book} ->
          # The walk could not consume the full taker (dust gap, mid-walk error).
          # FOK is all-or-nothing: discard the fills and leave the book untouched.
          {:rejected, %OrderRejected{order: taker, reason: :insufficient_liquidity}, sorted_book}

        {:error, reason, event, restored_book} ->
          {:error, reason, event, restored_book}
      end
    else
      {:rejected, %OrderRejected{order: taker, reason: :insufficient_liquidity}, sorted_book}
    end
  end

  # GTC/IOC/GTD: walk the book, then handle residual based on TIF
  defp handle_walk(taker, sorted_book, mark_price, opts) do
    case walk_book(taker, sorted_book, mark_price, opts, []) do
      {:ok, [], taker, remaining_book} ->
        handle_no_fills(taker, remaining_book)

      {:ok, fills, nil, remaining_book} ->
        {:matched, fills, nil, remaining_book}

      {:ok, fills, residual, remaining_book} ->
        handle_residual(taker, fills, residual, remaining_book)

      {:error, reason, event, restored_book} ->
        {:error, reason, event, restored_book}
    end
  end

  defp handle_no_fills(taker, remaining_book) do
    case taker.time_in_force do
      :ioc ->
        {:rejected, %OrderRejected{order: taker, reason: :no_liquidity}, remaining_book}

      _gtc_or_gtd ->
        {:ok, resting_order} = Order.rest(taker)
        {:resting, %OrderResting{order: resting_order}}
    end
  end

  defp handle_residual(taker, fills, residual, remaining_book) do
    case taker.time_in_force do
      :ioc ->
        {:matched, fills, nil, remaining_book}

      _gtc_or_gtd ->
        {:matched, fills, residual, remaining_book}
    end
  end

  # Walk the book, producing fills until taker is consumed or book is exhausted
  defp walk_book(taker, book, mark_price, opts, fills),
    do: walk_book(taker, book, mark_price, opts, fills, [])

  defp walk_book(%Order{remaining: 0} = taker, book, _mark_price, _opts, fills, skipped) do
    {:ok, Enum.reverse(fills), nil, restore_skipped(book, skipped, taker)}
  end

  defp walk_book(taker, [], _mark_price, _opts, fills, skipped) do
    book = restore_skipped([], skipped, taker)

    if fills == [] do
      {:ok, [], taker, book}
    else
      {:ok, Enum.reverse(fills), taker, book}
    end
  end

  defp walk_book(taker, book, mark_price, opts, fills, skipped) do
    stp_mode = Keyword.get(opts, :stp_mode, :skip)
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)

    case find_next_eligible(taker, book, stp_mode, now_fn) do
      {:found, maker, remaining} ->
        walk_with_maker(taker, maker, remaining, mark_price, opts, fills, skipped)

      {:self_match_reject, remaining} ->
        book = restore_skipped(remaining, skipped, taker)

        if fills == [] do
          {:ok, [], taker, book}
        else
          {:ok, Enum.reverse(fills), taker, book}
        end

      :no_match ->
        finish_walk(fills, taker, restore_skipped(book, skipped, taker))
    end
  end

  defp walk_with_maker(taker, maker, remaining, mark_price, opts, fills, skipped) do
    match_price = maker.entry_price || mark_price

    cond do
      # Market orders skip limit and slippage checks
      Order.market?(taker) ->
        try_fill(taker, maker, match_price, remaining, mark_price, opts, fills, skipped)

      # Limit orders never fill past their limit. The book is sorted
      # best-price-first, so once a maker does not cross, no deeper maker
      # will either — stop the walk with the book left intact.
      not prices_cross?(taker, match_price) ->
        book =
          remaining
          |> insert_sorted(maker, opposite_book_side(taker))
          |> restore_skipped(skipped, taker)

        finish_walk(fills, taker, book)

      true ->
        case check_slippage(match_price, mark_price) do
          :ok ->
            try_fill(taker, maker, match_price, remaining, mark_price, opts, fills, skipped)

          {:error, :price_slippage_too_high, _details} ->
            # Skip this maker but keep it on the book
            walk_book(taker, remaining, mark_price, opts, fills, [maker | skipped])
        end
    end
  end

  defp try_fill(taker, maker, match_price, remaining, mark_price, opts, fills, skipped) do
    case execute_fill(taker, maker, match_price, opts) do
      {:ok, event, updated_taker, updated_maker} ->
        new_remaining = maybe_return_maker(updated_maker, remaining)
        walk_book(updated_taker, new_remaining, mark_price, opts, [event | fills], skipped)

      {:error, :fill_below_minimum} ->
        # Fill would create a dust position — skip this maker but keep it on the book
        walk_book(taker, remaining, mark_price, opts, fills, [maker | skipped])

      {:error, reason} ->
        handle_fill_error(taker, maker, remaining, fills, skipped, reason)
    end
  end

  defp maybe_return_maker(%Order{remaining: 0}, remaining), do: remaining
  defp maybe_return_maker(updated_maker, remaining), do: [updated_maker | remaining]

  defp handle_fill_error(taker, maker, remaining, [] = _fills, skipped, reason) do
    book =
      remaining
      |> insert_sorted(maker, opposite_book_side(taker))
      |> restore_skipped(skipped, taker)

    {:error, reason, %MatchingFailed{taker_order: taker, reason: reason}, book}
  end

  defp handle_fill_error(taker, maker, remaining, fills, skipped, reason) do
    Logger.warning(
      "Matching: committed #{length(fills)} fill(s) for taker #{taker.id} " <>
        "before error: #{inspect(reason)}"
    )

    book =
      remaining
      |> insert_sorted(maker, opposite_book_side(taker))
      |> restore_skipped(skipped, taker)

    {:ok, Enum.reverse(fills), taker, book}
  end

  # Limit-price check: a limit taker never fills past its own entry price.
  # Market orders (and orders without a limit price) always cross.
  defp prices_cross?(%Order{order_type: :market}, _match_price), do: true
  defp prices_cross?(%Order{entry_price: nil}, _match_price), do: true

  defp prices_cross?(%Order{order_side: :open_long, entry_price: limit}, match_price),
    do: Decimal.compare(match_price, limit) != :gt

  defp prices_cross?(%Order{order_side: :open_short, entry_price: limit}, match_price),
    do: Decimal.compare(match_price, limit) != :lt

  # Re-inserts skipped makers into the book at their price-time positions.
  # Skipped makers never matched — they must not silently disappear from the book.
  defp restore_skipped(book, [], _taker), do: book

  defp restore_skipped(book, skipped, taker) do
    side = opposite_book_side(taker)
    Enum.reduce(skipped, book, fn order, acc -> insert_sorted(acc, order, side) end)
  end

  defp finish_walk([], taker, book), do: {:ok, [], taker, book}
  defp finish_walk(fills, taker, book), do: {:ok, Enum.reverse(fills), taker, book}

  # Execute a single fill between taker and maker
  defp execute_fill(taker, maker, match_price, opts) do
    id_fn = Keyword.get(opts, :id_fn, &generate_id/0)
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    hash_fn = Keyword.get(opts, :hash_fn)

    with :ok <- validate_entry_price(match_price),
         :ok <- validate_fill_size(taker, maker) do
      fill_amount = min(taker.remaining, maker.remaining)

      {long_order, short_order} =
        case taker.order_side do
          :open_long -> {taker, maker}
          :open_short -> {maker, taker}
        end

      pos_opts = [id_fn: id_fn, now_fn: now_fn]
      pos_opts = if hash_fn, do: Keyword.put(pos_opts, :hash_fn, hash_fn), else: pos_opts

      with {:ok, long_pos} <-
             create_position(long_order, :long, match_price, fill_amount, pos_opts),
           {:ok, short_pos} <-
             create_position(short_order, :short, match_price, fill_amount, pos_opts) do
        long_pos = %{long_pos | counterparty_position_id: short_pos.id}
        short_pos = %{short_pos | counterparty_position_id: long_pos.id}

        {:ok, updated_taker} = Order.partially_fill(taker, fill_amount, now_fn: now_fn)
        {:ok, updated_maker} = Order.partially_fill(maker, fill_amount, now_fn: now_fn)

        notional = fill_amount * (taker.leverage || 100)
        taker_fee = Fee.calculate(notional)
        # Makers pay zero fees (they provide liquidity)
        maker_fee = 0

        event = %OrderMatched{
          trade_id: id_fn.(),
          taker_order: taker,
          maker_order: maker,
          match_price: match_price,
          long_position: long_pos,
          short_position: short_pos,
          stake: fill_amount,
          taker_fee: taker_fee,
          maker_fee: maker_fee,
          timestamp: now_fn.()
        }

        {:ok, event, updated_taker, updated_maker}
      end
    end
  end

  # Sort book side by price-time priority using Decimal.compare (no float conversion).
  defp sort_book_side(book, :open_long) do
    # Taker is long, matching against asks: lowest price first, then FIFO
    Enum.sort(book, fn a, b ->
      compare_price_time(a, b, :asc)
    end)
  end

  defp sort_book_side(book, :open_short) do
    # Taker is short, matching against bids: highest price first, then FIFO
    Enum.sort(book, fn a, b ->
      compare_price_time(a, b, :desc)
    end)
  end

  defp compare_price_time(a, b, direction) do
    a_price = a.entry_price || Decimal.new(0)
    b_price = b.entry_price || Decimal.new(0)

    case Decimal.compare(a_price, b_price) do
      :eq -> DateTime.compare(a.created_at, b.created_at) != :gt
      :lt -> direction == :asc
      :gt -> direction == :desc
    end
  end

  # Find next eligible maker (handles self-matches and expired orders)
  defp find_next_eligible(taker, book, stp_mode, now_fn) do
    find_next_eligible_impl(taker, book, [], stp_mode, now_fn)
  end

  defp find_next_eligible_impl(_taker, [], _skipped, _stp_mode, _now_fn), do: :no_match

  defp find_next_eligible_impl(taker, [maker | rest], skipped, stp_mode, now_fn) do
    cond do
      # Skip expired GTD orders (always, regardless of STP mode)
      Order.expired?(maker, now_fn.()) ->
        find_next_eligible_impl(taker, rest, skipped, stp_mode, now_fn)

      # Self-match: handle according to STP mode
      maker.pubkey == taker.pubkey ->
        handle_self_match(taker, maker, rest, skipped, stp_mode, now_fn)

      true ->
        remaining = Enum.reverse(skipped) ++ rest
        {:found, maker, remaining}
    end
  end

  defp handle_self_match(taker, maker, rest, skipped, :skip, now_fn) do
    find_next_eligible_impl(taker, rest, [maker | skipped], :skip, now_fn)
  end

  defp handle_self_match(taker, maker, rest, skipped, :cancel_resting, now_fn) do
    # Remove the resting order, continue searching
    {:ok, _cancelled} = Order.cancel(maker)
    find_next_eligible_impl(taker, rest, skipped, :cancel_resting, now_fn)
  end

  defp handle_self_match(_taker, maker, rest, skipped, :cancel_incoming, _now_fn) do
    # Reject the taker entirely
    remaining = Enum.reverse(skipped) ++ [maker | rest]
    {:self_match_reject, remaining}
  end

  defp handle_self_match(_taker, maker, rest, skipped, :cancel_both, _now_fn) do
    # Cancel resting order, signal to reject taker
    {:ok, _cancelled} = Order.cancel(maker)
    remaining = Enum.reverse(skipped) ++ rest
    {:self_match_reject, remaining}
  end

  # Check if the taker would actually fill against any maker (for post-only):
  # mirrors the walk — non-self, non-expired, crossing the limit, within slippage.
  defp would_match?(taker, book, mark_price, now_fn) do
    Enum.any?(book, fn maker ->
      match_price = maker.entry_price || mark_price

      maker.pubkey != taker.pubkey and
        not Order.expired?(maker, now_fn.()) and
        prices_cross?(taker, match_price) and
        slippage_ok?(maker, mark_price)
    end)
  end

  # Sum available liquidity for FOK pre-check
  defp sum_eligible_liquidity(taker, book, mark_price, now_fn) do
    Enum.reduce(book, 0, fn maker, acc ->
      acc + eligible_liquidity(taker, maker, mark_price, now_fn)
    end)
  end

  defp eligible_liquidity(taker, maker, mark_price, now_fn) do
    match_price = maker.entry_price || mark_price

    cond do
      maker.pubkey == taker.pubkey -> 0
      Order.expired?(maker, now_fn.()) -> 0
      not prices_cross?(taker, match_price) -> 0
      not slippage_ok?(maker, mark_price) -> 0
      true -> maker.remaining
    end
  end

  defp slippage_ok?(maker, mark_price) do
    match_price = maker.entry_price || mark_price
    check_slippage(match_price, mark_price) == :ok
  end

  defp check_slippage(match_price, mark_price) do
    slippage = calculate_slippage_bps(match_price, mark_price)

    if slippage <= @max_slippage_bps do
      :ok
    else
      {:error, :price_slippage_too_high,
       %{
         slippage_bps: slippage,
         max_slippage_bps: @max_slippage_bps,
         match_price: match_price,
         mark_price: mark_price
       }}
    end
  end

  defp validate_fill_size(taker, maker) do
    fill_amount = min(taker.remaining, maker.remaining)

    if fill_amount >= Position.min_stake() do
      :ok
    else
      {:error, :fill_below_minimum}
    end
  end

  defp validate_entry_price(%Decimal{} = price) do
    if Decimal.positive?(price), do: :ok, else: {:error, :entry_price_not_positive}
  end

  defp validate_entry_price(nil), do: {:error, :entry_price_missing}
  defp validate_entry_price(_other), do: {:error, :entry_price_invalid_type}

  defp create_position(order, side, entry_price, fill_amount, opts) do
    id_fn = Keyword.get(opts, :id_fn, &generate_id/0)
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    hash_fn = Keyword.get(opts, :hash_fn)

    pos_attrs = %{
      pubkey: order.pubkey,
      side: side,
      leverage: order.leverage,
      stake: fill_amount,
      market: order.market || "BTCUSD",
      id_fn: id_fn,
      now_fn: now_fn
    }

    pos_attrs = if hash_fn, do: Map.put(pos_attrs, :hash_fn, hash_fn), else: pos_attrs

    with {:ok, position} <- Position.new(pos_attrs) do
      Position.open(position, entry_price, now_fn: now_fn)
    end
  end

  # Insert into a sorted book maintaining price-time order
  defp insert_sorted_impl([], order, _side, acc) do
    Enum.reverse([order | acc])
  end

  defp insert_sorted_impl([head | tail], order, side, acc) do
    if should_insert_before?(order, head, side) do
      Enum.reverse(acc) ++ [order, head | tail]
    else
      insert_sorted_impl(tail, order, side, [head | acc])
    end
  end

  defp should_insert_before?(order, existing, :bids) do
    op = order.entry_price || Decimal.new(0)
    ep = existing.entry_price || Decimal.new(0)

    case Decimal.compare(op, ep) do
      :gt -> true
      :eq -> DateTime.compare(order.created_at, existing.created_at) == :lt
      :lt -> false
    end
  end

  defp should_insert_before?(order, existing, :asks) do
    op = order.entry_price || Decimal.new(0)
    ep = existing.entry_price || Decimal.new(0)

    case Decimal.compare(op, ep) do
      :lt -> true
      :eq -> DateTime.compare(order.created_at, existing.created_at) == :lt
      :gt -> false
    end
  end

  defp find_order_in_book(book_side, order_id) do
    case Enum.split_while(book_side, fn order -> order.id != order_id end) do
      {_before, []} -> {:error, :order_not_found}
      {before, [order | after_]} -> {:ok, before, order, after_}
    end
  end

  defp rebuild_book_after_amend(before, order, amended, after_, changes) do
    price_changed =
      Keyword.has_key?(changes, :entry_price) and
        Keyword.get(changes, :entry_price) != order.entry_price

    if price_changed do
      # Price changed — remove from old position, re-insert at correct price-time position.
      book_without = before ++ after_
      side = if order.order_side == :open_long, do: :bids, else: :asks
      insert_sorted(book_without, amended, side)
    else
      before ++ [amended | after_]
    end
  end

  # --- Book Summary Helpers ---

  defp best_price([]), do: nil
  defp best_price([order | _]), do: order.entry_price

  defp calculate_spread(nil, _), do: nil
  defp calculate_spread(_, nil), do: nil

  defp calculate_spread(best_bid, best_ask) do
    Decimal.sub(best_ask, best_bid)
  end

  defp sum_remaining(orders) do
    Enum.reduce(orders, 0, fn order, acc -> acc + (order.remaining || 0) end)
  end

  # --- Book Validation Helpers ---

  defp check_all_resting(errors, orders, side) do
    if Enum.all?(orders, &(&1.state == :resting)) do
      errors
    else
      [:"non_resting_on_#{side}" | errors]
    end
  end

  defp check_correct_sides(errors, orders, expected_side, side) do
    if Enum.all?(orders, &(&1.order_side == expected_side)) do
      errors
    else
      [:"wrong_side_on_#{side}" | errors]
    end
  end

  defp check_no_duplicates(errors, orders) do
    ids = Enum.map(orders, & &1.id)

    if length(ids) == length(Enum.uniq(ids)) do
      errors
    else
      [:duplicate_order_ids | errors]
    end
  end

  defp check_positive_remaining(errors, orders) do
    if Enum.all?(orders, &(&1.remaining > 0)) do
      errors
    else
      [:zero_remaining | errors]
    end
  end

  defp check_no_crossing(errors, bids, asks) do
    sorted_bids = sort_book_side(bids, :open_short)
    sorted_asks = sort_book_side(asks, :open_long)

    case {best_price(sorted_bids), best_price(sorted_asks)} do
      {nil, _} -> errors
      {_, nil} -> errors
      {bid, ask} -> if Decimal.compare(bid, ask) != :lt, do: [:crossed_book | errors], else: errors
    end
  end

  defp opposite_book_side(%Order{order_side: :open_long}), do: :asks
  defp opposite_book_side(%Order{order_side: :open_short}), do: :bids

  defp this_book_side(%Order{order_side: :open_long}), do: :bids
  defp this_book_side(%Order{order_side: :open_short}), do: :asks

  defp generate_id do
    Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  end

  # --- Book Diff Helpers ---

  defp side_diff(old_orders, new_orders) do
    old_map = Map.new(old_orders, fn o -> {o.id, o} end)
    new_map = Map.new(new_orders, fn o -> {o.id, o} end)

    old_ids = MapSet.new(Map.keys(old_map))
    new_ids = MapSet.new(Map.keys(new_map))

    added = MapSet.difference(new_ids, old_ids) |> Enum.map(&Map.get(new_map, &1))
    removed = MapSet.difference(old_ids, new_ids) |> Enum.map(&Map.get(old_map, &1))

    changed =
      MapSet.intersection(old_ids, new_ids)
      |> Enum.filter(fn id ->
        Map.get(old_map, id).remaining != Map.get(new_map, id).remaining
      end)
      |> Enum.map(fn id -> Map.get(new_map, id) end)

    %{added: added, removed: removed, changed: changed}
  end

  # --- Match Summary Helpers ---

  defp average_fill_price(fills) do
    total_filled = Enum.reduce(fills, 0, fn f, acc -> acc + f.stake end)

    if total_filled == 0 do
      nil
    else
      weighted_sum =
        Enum.reduce(fills, Decimal.new(0), fn f, acc ->
          Decimal.add(acc, Decimal.mult(f.match_price, Decimal.new(f.stake)))
        end)

      Decimal.div(weighted_sum, Decimal.new(total_filled))
    end
  end

  # --- Serialization Helpers ---

  @serialize_decimal_fields [:entry_price, :liquidation_price, :trigger_price]
  @serialize_datetime_fields [:created_at, :filled_at, :expires_at]

  defp serialize_order(%Order{} = order) do
    order
    |> Map.from_struct()
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      Map.put(acc, Atom.to_string(k), serialize_value(k, v))
    end)
  end

  defp serialize_value(_key, nil), do: nil

  defp serialize_value(key, %Decimal{} = val) when key in @serialize_decimal_fields do
    Decimal.to_string(val)
  end

  defp serialize_value(key, %DateTime{} = val) when key in @serialize_datetime_fields do
    DateTime.to_iso8601(val)
  end

  defp serialize_value(_key, val) when is_atom(val), do: Atom.to_string(val)
  defp serialize_value(_key, val), do: val

  defp deserialize_orders(orders_data, opts) do
    results = Enum.map(orders_data, &deserialize_order(&1, opts))
    errors = Enum.filter(results, &match?({:error, _}, &1))

    if errors == [] do
      {:ok, Enum.map(results, fn {:ok, o} -> o end)}
    else
      {:error, :invalid_order_data}
    end
  end

  defp deserialize_order(data, _opts) do
    order = %Order{
      id: get_field(data, "id"),
      market: get_field(data, "market"),
      pubkey: get_field(data, "pubkey"),
      pubkey_hash: get_field(data, "pubkey_hash"),
      order_side: get_field(data, "order_side") |> to_existing_atom(),
      order_type: get_field(data, "order_type", "limit") |> to_existing_atom(),
      leverage: get_field(data, "leverage"),
      stake: get_field(data, "stake"),
      remaining: get_field(data, "remaining"),
      entry_price: get_field(data, "entry_price") |> parse_decimal(),
      liquidation_price: get_field(data, "liquidation_price") |> parse_decimal(),
      trigger_price: get_field(data, "trigger_price") |> parse_decimal(),
      trigger_condition: get_field(data, "trigger_condition") |> maybe_to_atom(),
      position_id: get_field(data, "position_id"),
      state: get_field(data, "state") |> to_existing_atom(),
      reject_reason: get_field(data, "reject_reason"),
      filled_at: get_field(data, "filled_at") |> parse_datetime(),
      created_at: get_field(data, "created_at") |> parse_datetime(),
      time_in_force: get_field(data, "time_in_force", "gtc") |> to_existing_atom(),
      expires_at: get_field(data, "expires_at") |> parse_datetime(),
      reduce_only: get_field(data, "reduce_only", false) == true
    }

    {:ok, order}
  rescue
    _ -> {:error, :invalid_order_data}
  end

  defp get_field(data, key, default \\ nil) do
    Map.get(data, key, Map.get(data, String.to_existing_atom(key), default))
  rescue
    ArgumentError -> default
  end

  defp parse_decimal(nil), do: nil
  defp parse_decimal(%Decimal{} = d), do: d

  defp parse_decimal(s) when is_binary(s) do
    Decimal.new(s)
  rescue
    Decimal.Error -> nil
  end

  defp parse_datetime(nil), do: nil
  defp parse_datetime(%DateTime{} = dt), do: dt

  defp parse_datetime(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      {:error, _} -> nil
    end
  end

  defp to_existing_atom(s) when is_binary(s), do: String.to_existing_atom(s)
  defp to_existing_atom(a) when is_atom(a), do: a

  defp maybe_to_atom(nil), do: nil
  defp maybe_to_atom(s) when is_binary(s), do: String.to_existing_atom(s)
  defp maybe_to_atom(a) when is_atom(a), do: a
end
