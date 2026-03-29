defmodule Bookie.Futures.Depth do
  @moduledoc """
  Aggregates order book data into depth chart format.

  Transforms individual orders into aggregated price levels with
  cumulative depth for visualization. Stateless — pass in orders, get
  back aggregated depth data.
  """

  @type price_level :: %{
          price: float(),
          size: non_neg_integer(),
          cumulative: non_neg_integer(),
          order_count: non_neg_integer()
        }

  @type depth_data :: %{
          bids: [price_level()],
          asks: [price_level()],
          mid_price: float() | nil,
          spread: float(),
          timestamp: integer()
        }

  @doc """
  Aggregates orders by price level.

  ## Parameters

  - `order_book` - Map with `:bids`/`:asks` (or `:longs`/`:shorts`) lists of order maps
  - `levels` - Maximum number of levels to return per side (default 50)

  Orders must have `:entry_price` (or `:price`) and `:stake` (or `:total_stake`) fields.
  """
  @spec aggregate(map(), pos_integer() | keyword()) :: depth_data()
  def aggregate(order_book, opts_or_levels \\ 50)

  def aggregate(order_book, opts) when is_list(opts) do
    levels = Keyword.get(opts, :levels, 50)
    now_fn = Keyword.get(opts, :now_fn, fn -> System.system_time(:second) end)
    do_aggregate(order_book, levels, now_fn)
  end

  def aggregate(order_book, levels) when is_integer(levels) do
    do_aggregate(order_book, levels, fn -> System.system_time(:second) end)
  end

  defp do_aggregate(order_book, levels, now_fn) do
    bids = order_book[:bids] || order_book[:longs] || []
    asks = order_book[:asks] || order_book[:shorts] || []

    aggregated_bids = aggregate_side(bids, :bids, levels)
    aggregated_asks = aggregate_side(asks, :asks, levels)

    mid_price = calculate_mid_price(aggregated_bids, aggregated_asks)
    spread = calculate_spread(aggregated_bids, aggregated_asks)

    %{
      bids: aggregated_bids,
      asks: aggregated_asks,
      mid_price: mid_price,
      spread: spread,
      timestamp: now_fn.()
    }
  end

  @doc """
  Formats depth data for chart consumption.

  Converts price levels to `[price, cumulative]` pairs.
  """
  @spec format_for_chart(depth_data()) :: map()
  def format_for_chart(%{bids: bids, asks: asks, mid_price: mid_price, spread: spread}) do
    %{
      bids: Enum.map(bids, fn level -> [level.price, level.cumulative] end),
      asks: Enum.map(asks, fn level -> [level.price, level.cumulative] end),
      mid_price: mid_price,
      spread: spread
    }
  end

  # --- Private Functions ---

  defp aggregate_side(orders, side, levels) do
    orders
    |> group_by_price()
    |> sort_by_price(side)
    |> Enum.take(levels)
    |> calculate_cumulative()
  end

  defp group_by_price(orders) do
    orders
    |> Enum.group_by(&get_price/1)
    |> Enum.map(fn {price, orders_at_price} ->
      {total_stake, count} =
        Enum.reduce(orders_at_price, {0, 0}, fn order, {stake, cnt} ->
          {stake + get_stake(order), cnt + 1}
        end)

      %{
        price: price,
        size: total_stake,
        order_count: count
      }
    end)
  end

  defp get_price(%{entry_price: price}) when is_float(price), do: price
  defp get_price(%{entry_price: price}) when is_struct(price, Decimal), do: Decimal.to_float(price)
  defp get_price(%{price: price}) when is_float(price), do: price
  defp get_price(%{price: price}) when is_struct(price, Decimal), do: Decimal.to_float(price)
  defp get_price(_other), do: 0.0

  defp get_stake(%{remaining: sats}) when is_integer(sats) and sats > 0, do: sats
  defp get_stake(%{stake: sats}) when is_integer(sats), do: sats
  defp get_stake(%{total_stake: sats}) when is_integer(sats), do: sats
  defp get_stake(_other), do: 0

  # Bids sorted descending (best/highest first)
  defp sort_by_price(levels, :bids), do: Enum.sort_by(levels, & &1.price, :desc)
  # Asks sorted ascending (best/lowest first)
  defp sort_by_price(levels, :asks), do: Enum.sort_by(levels, & &1.price, :asc)

  defp calculate_cumulative(levels) do
    {result, _total} =
      Enum.reduce(levels, {[], 0}, fn level, {acc, cumulative} ->
        new_cumulative = cumulative + level.size
        updated_level = Map.put(level, :cumulative, new_cumulative)
        {[updated_level | acc], new_cumulative}
      end)

    Enum.reverse(result)
  end

  defp calculate_mid_price([], _asks), do: nil
  defp calculate_mid_price(_bids, []), do: nil

  defp calculate_mid_price([best_bid | _], [best_ask | _]) do
    (best_bid.price + best_ask.price) / 2
  end

  defp calculate_spread([], _asks), do: 0.0
  defp calculate_spread(_bids, []), do: 0.0

  defp calculate_spread([best_bid | _], [best_ask | _]) do
    best_ask.price - best_bid.price
  end
end
