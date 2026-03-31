defmodule Bookie.Spot.Matching do
  @moduledoc """
  Price-time priority spot matching with partial fills.

  Stateless. Takes a taker order and a sorted book side, walks the book
  producing fills. No positions, no leverage, no liquidation.

  ## Matching Rules

  - Price-time priority: best price first, FIFO within price level
  - Buy takers match against asks (lowest first)
  - Sell takers match against bids (highest first)
  - Match price = maker's price (maker sets the price)
  - Partial fills: one taker can fill against N makers
  - Self-trade prevention: skip orders from same owner

  ## Time-in-Force

  - :gtc — fill what you can, rest the remainder
  - :ioc — fill what you can, discard the remainder
  - :fok — fill entirely or reject
  """

  alias Bookie.Spot.{Events, Fee, Order}

  # --- Public API ---

  @doc """
  Match a taker against the opposite book side.

  The `book_side` is sorted internally by price-time priority before matching.

  ## Options

  - `:stp_owner` — skip orders from this owner (self-trade prevention)

  ## Returns

  - `{:matched, [SpotFill.t()], residual_order | nil, updated_book}` — fills occurred
  - `{:resting, SpotOrderResting.t()}` — no match, order rests (GTC limit only)
  - `{:rejected, SpotOrderRejected.t(), book}` — FOK/market with no liquidity
  """
  @spec match(Order.t(), [Order.t()], keyword()) ::
          {:matched, [Events.SpotFill.t()], Order.t() | nil, [Order.t()]}
          | {:resting, Events.SpotOrderResting.t()}
          | {:rejected, Events.SpotOrderRejected.t(), [Order.t()]}
  def match(%Order{} = taker, book_side, opts \\ []) do
    sorted = sort_book(book_side, taker.side)
    stp_owner = Keyword.get(opts, :stp_owner)

    {fills, updated_taker, remaining_book, skipped} =
      walk_book(taker, sorted, stp_owner, [], [])

    handle_tif(taker, fills, updated_taker, remaining_book, skipped, sorted)
  end

  @doc """
  Insert an order into a sorted book side maintaining price-time priority.

  Returns the updated book side. The order must be in `:pending` or
  `:partially_filled` state.
  """
  @spec insert_order([Order.t()], Order.t()) :: [Order.t()] | {:error, atom()}
  def insert_order(book_side, %Order{side: :buy} = order) do
    case Order.rest(order) do
      {:ok, resting} -> do_insert_bid(resting, book_side, [])
      error -> error
    end
  end

  def insert_order(book_side, %Order{side: :sell} = order) do
    case Order.rest(order) do
      {:ok, resting} -> do_insert_ask(resting, book_side, [])
      error -> error
    end
  end

  @doc "Cancel an order by ID. Returns `{cancelled_order | nil, updated_book}`."
  @spec cancel_order([Order.t()], String.t()) :: {Order.t() | nil, [Order.t()]}
  def cancel_order(book_side, order_id) do
    case Enum.split_with(book_side, &(&1.id == order_id)) do
      {[order], rest} ->
        case Order.cancel(order) do
          {:ok, cancelled} -> {cancelled, rest}
          {:error, _} -> {nil, book_side}
        end

      {[], _} ->
        {nil, book_side}
    end
  end

  @doc "Cancel all orders from an owner."
  @spec cancel_all([Order.t()], String.t()) :: {[Order.t()], [Order.t()]}
  def cancel_all(book_side, owner) do
    {to_cancel, surviving} = Enum.split_with(book_side, &(&1.owner == owner))

    cancelled =
      to_cancel
      |> Enum.map(&Order.cancel/1)
      |> Enum.filter(&match?({:ok, _}, &1))
      |> Enum.map(fn {:ok, c} -> c end)

    {cancelled, surviving}
  end

  @doc """
  Book summary: best bid, best ask, spread, liquidity.

  The book sides are sorted internally — no requirement on input order.
  """
  @spec book_summary(map()) :: map()
  def book_summary(book) do
    bids = sort_book(Map.get(book, :bids, []), :sell)
    asks = sort_book(Map.get(book, :asks, []), :buy)

    best_bid =
      case bids do
        [h | _] -> h.price
        [] -> nil
      end

    best_ask =
      case asks do
        [h | _] -> h.price
        [] -> nil
      end

    spread = if best_bid && best_ask, do: best_ask - best_bid, else: nil

    %{
      best_bid: best_bid,
      best_ask: best_ask,
      spread: spread,
      bid_liquidity: Enum.reduce(bids, 0, &(&1.remaining + &2)),
      ask_liquidity: Enum.reduce(asks, 0, &(&1.remaining + &2)),
      bid_count: length(bids),
      ask_count: length(asks)
    }
  end

  # --- Private: Book Walking ---

  defp walk_book(%Order{remaining: 0} = taker, book, _, fills, skipped) do
    {Enum.reverse(fills), taker, book, skipped}
  end

  defp walk_book(%Order{} = taker, [], _, fills, skipped) do
    {Enum.reverse(fills), taker, [], skipped}
  end

  defp walk_book(%Order{} = taker, [maker | rest], stp_owner, fills, skipped) do
    cond do
      # Self-trade prevention — preserve the maker, skip it
      stp_owner != nil and maker.owner == stp_owner ->
        walk_book(taker, rest, stp_owner, fills, [maker | skipped])

      # Prices don't cross — done
      not prices_cross?(taker, maker) ->
        {Enum.reverse(fills), taker, [maker | rest], skipped}

      true ->
        fill_qty = min(taker.remaining, maker.remaining)

        fees = Fee.calculate(maker.price, fill_qty)

        fill = %Events.SpotFill{
          trade_id: generate_trade_id(),
          pair: taker.pair,
          taker_id: taker.id,
          taker_owner: taker.owner,
          maker_id: maker.id,
          maker_owner: maker.owner,
          side: taker.side,
          price: maker.price,
          quantity: fill_qty,
          taker_fee: fees.taker_fee,
          maker_fee: fees.maker_fee,
          timestamp: DateTime.utc_now()
        }

        {:ok, updated_taker} = Order.fill(taker, fill_qty)
        {:ok, updated_maker} = Order.fill(maker, fill_qty)

        new_book = if updated_maker.remaining > 0, do: [updated_maker | rest], else: rest
        walk_book(updated_taker, new_book, stp_owner, [fill | fills], skipped)
    end
  end

  # --- Private: TIF Handling ---

  # No fills at all
  defp handle_tif(original_taker, [], _, remaining_book, skipped, _original_book) do
    restored = restore_skipped(remaining_book, skipped)

    case original_taker.tif do
      :gtc when original_taker.order_type == :limit ->
        {:ok, resting} = Order.rest(original_taker)
        {:resting, %Events.SpotOrderResting{order: resting}}

      _ ->
        {:ok, rejected} = Order.reject(original_taker, :no_liquidity)
        {:rejected, %Events.SpotOrderRejected{order: rejected, reason: :no_liquidity}, restored}
    end
  end

  # Fully filled
  defp handle_tif(_, fills, %Order{remaining: 0}, remaining_book, skipped, _original_book) do
    restored = restore_skipped(remaining_book, skipped)
    {:matched, fills, nil, restored}
  end

  # Partially filled
  defp handle_tif(
         original_taker,
         fills,
         %Order{} = residual,
         remaining_book,
         skipped,
         original_book
       ) do
    case original_taker.tif do
      :fok ->
        # FOK requires full fill — reject and RESTORE original book
        {:ok, rejected} = Order.reject(original_taker, :insufficient_liquidity)

        {:rejected, %Events.SpotOrderRejected{order: rejected, reason: :insufficient_liquidity},
         restore_skipped(original_book, [])}

      :ioc ->
        # IOC — keep fills, discard remainder
        restored = restore_skipped(remaining_book, skipped)
        {:matched, fills, nil, restored}

      :gtc ->
        # GTC — keep fills, rest remainder
        restored = restore_skipped(remaining_book, skipped)
        {:matched, fills, residual, restored}
    end
  end

  # Re-insert skipped (STP) makers back into the book in their original positions.
  # Since skipped orders were collected in reverse during walk, reverse them first.
  defp restore_skipped(book, []), do: book

  defp restore_skipped(book, skipped) do
    Enum.reduce(Enum.reverse(skipped), book, fn order, acc ->
      # Re-insert at the correct price-time position
      case order.side do
        :buy -> do_insert_bid(order, acc, [])
        :sell -> do_insert_ask(order, acc, [])
      end
    end)
  end

  # --- Private: Price Crossing ---

  defp prices_cross?(%Order{order_type: :market}, _maker), do: true
  defp prices_cross?(%Order{side: :buy, price: tp}, %Order{price: mp}), do: tp >= mp
  defp prices_cross?(%Order{side: :sell, price: tp}, %Order{price: mp}), do: tp <= mp

  # --- Private: Book Sorting ---

  # Buy takers match against asks (ascending price)
  defp sort_book(book, :buy) do
    Enum.sort_by(book, fn o -> {o.price, o.created_at} end)
  end

  # Sell takers match against bids (descending price, then ascending time)
  defp sort_book(book, :sell) do
    Enum.sort_by(book, fn o -> {-o.price, o.created_at} end)
  end

  # --- Private: Book Insertion ---

  defp do_insert_bid(order, [], acc), do: Enum.reverse([order | acc])

  defp do_insert_bid(order, [h | t], acc) do
    if order.price > h.price do
      Enum.reverse(acc) ++ [order, h | t]
    else
      do_insert_bid(order, t, [h | acc])
    end
  end

  defp do_insert_ask(order, [], acc), do: Enum.reverse([order | acc])

  defp do_insert_ask(order, [h | t], acc) do
    if order.price < h.price do
      Enum.reverse(acc) ++ [order, h | t]
    else
      do_insert_ask(order, t, [h | acc])
    end
  end

  defp generate_trade_id do
    Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end
end
