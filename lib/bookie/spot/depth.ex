defmodule Bookie.Spot.Depth do
  @moduledoc """
  Order book depth aggregation for spot UI.

  Groups orders by price level and computes cumulative quantities.
  """

  @default_levels 25

  @doc "Aggregate a book into price levels."
  def aggregate(book, opts \\ []) do
    levels = Keyword.get(opts, :levels, @default_levels)

    bids = aggregate_side(Map.get(book, :bids, []), levels)
    asks = aggregate_side(Map.get(book, :asks, []), levels)

    %{
      bids: bids,
      asks: asks,
      timestamp: System.system_time(:millisecond)
    }
  end

  defp aggregate_side(orders, max_levels) do
    orders
    |> Enum.group_by(& &1.price)
    |> Enum.map(fn {price, orders_at_price} ->
      %{
        price: price,
        quantity: Enum.reduce(orders_at_price, 0, &(&1.remaining + &2)),
        order_count: length(orders_at_price)
      }
    end)
    |> Enum.sort_by(& &1.price)
    |> Enum.take(max_levels)
    |> add_cumulative()
  end

  defp add_cumulative(levels) do
    {result, _} =
      Enum.map_reduce(levels, 0, fn level, acc ->
        cumulative = acc + level.quantity
        {Map.put(level, :cumulative, cumulative), cumulative}
      end)

    result
  end
end
