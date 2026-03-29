defmodule Bookie.Spot.Order do
  @moduledoc """
  Spot trading order.

  Simpler than futures orders — no leverage, no liquidation, no positions.
  Quantities are in the base currency's smallest unit.
  """

  @type side :: :buy | :sell
  @type order_type :: :limit | :market
  @type tif :: :gtc | :ioc | :fok
  @type state :: :pending | :open | :filled | :partially_filled | :cancelled | :rejected

  @enforce_keys [:id, :pair, :owner, :side, :quantity]
  defstruct [
    :id,
    :pair,
    :owner,
    :side,
    :price,
    :quantity,
    :remaining,
    :reject_reason,
    order_type: :limit,
    tif: :gtc,
    state: :pending,
    created_at: nil
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          pair: String.t(),
          owner: String.t(),
          side: side(),
          price: non_neg_integer() | nil,
          quantity: pos_integer(),
          remaining: non_neg_integer(),
          reject_reason: atom() | nil,
          order_type: order_type(),
          tif: tif(),
          state: state(),
          created_at: DateTime.t() | nil
        }

  @doc "Create a limit order."
  def limit(pair, owner, side, price, quantity)
      when side in [:buy, :sell] and is_integer(price) and price > 0 and
             is_integer(quantity) and quantity > 0 do
    {:ok,
     %__MODULE__{
       id: generate_id(),
       pair: pair,
       owner: owner,
       side: side,
       order_type: :limit,
       price: price,
       quantity: quantity,
       remaining: quantity,
       state: :pending,
       created_at: DateTime.utc_now()
     }}
  end

  def limit(_, _, _, _, _), do: {:error, :invalid_params}

  @doc "Create a market order."
  def market(pair, owner, side, quantity)
      when side in [:buy, :sell] and is_integer(quantity) and quantity > 0 do
    {:ok,
     %__MODULE__{
       id: generate_id(),
       pair: pair,
       owner: owner,
       side: side,
       order_type: :market,
       price: nil,
       quantity: quantity,
       remaining: quantity,
       state: :pending,
       created_at: DateTime.utc_now()
     }}
  end

  def market(_, _, _, _), do: {:error, :invalid_params}

  @doc "Fill quantity from an order."
  def fill(%__MODULE__{} = order, fill_qty) when fill_qty > 0 do
    new_remaining = max(order.remaining - fill_qty, 0)
    new_state = if new_remaining == 0, do: :filled, else: :partially_filled
    {:ok, %{order | remaining: new_remaining, state: new_state}}
  end

  @doc "Mark order as resting on the book."
  def rest(%__MODULE__{state: :pending} = order), do: {:ok, %{order | state: :open}}
  def rest(%__MODULE__{state: :partially_filled} = order), do: {:ok, %{order | state: :open}}
  def rest(%__MODULE__{}), do: {:error, :invalid_state}

  @doc "Cancel an order."
  def cancel(%__MODULE__{state: s} = order) when s in [:pending, :open, :partially_filled] do
    {:ok, %{order | state: :cancelled}}
  end

  def cancel(%__MODULE__{}), do: {:error, :invalid_state}

  @doc "Reject an order with a reason."
  def reject(%__MODULE__{state: :pending} = order, reason) do
    {:ok, %{order | state: :rejected, reject_reason: reason}}
  end

  def reject(%__MODULE__{}, _reason), do: {:error, :invalid_state}

  defp generate_id do
    Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end
end
