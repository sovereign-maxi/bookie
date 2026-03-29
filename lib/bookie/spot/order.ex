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
          pair: atom() | String.t(),
          owner: String.t(),
          side: side(),
          price: pos_integer() | nil,
          quantity: pos_integer(),
          remaining: non_neg_integer(),
          reject_reason: atom() | nil,
          order_type: order_type(),
          tif: tif(),
          state: state(),
          created_at: DateTime.t() | nil
        }

  @doc """
  Create a limit order.

  ## Options

  - `:id_fn` — zero-arity function for generating order IDs (default: random)
  - `:now_fn` — zero-arity function returning `DateTime.t()` (default: `DateTime.utc_now/0`)
  """
  @spec limit(atom() | String.t(), String.t(), side(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, :invalid_params}
  def limit(pair, owner, side, price, quantity, opts \\ [])

  def limit(pair, owner, side, price, quantity, opts)
      when side in [:buy, :sell] and is_integer(price) and price > 0 and
             is_integer(quantity) and quantity > 0 and pair != nil and
             is_binary(owner) and byte_size(owner) > 0 do
    id_fn = Keyword.get(opts, :id_fn, &generate_id/0)
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)

    {:ok,
     %__MODULE__{
       id: id_fn.(),
       pair: pair,
       owner: owner,
       side: side,
       order_type: :limit,
       price: price,
       quantity: quantity,
       remaining: quantity,
       state: :pending,
       created_at: now_fn.()
     }}
  end

  def limit(_, _, _, _, _, _), do: {:error, :invalid_params}

  @doc """
  Create a market order.

  ## Options

  - `:id_fn` — zero-arity function for generating order IDs
  - `:now_fn` — zero-arity function returning `DateTime.t()`
  """
  @spec market(atom() | String.t(), String.t(), side(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, :invalid_params}
  def market(pair, owner, side, quantity, opts \\ [])

  def market(pair, owner, side, quantity, opts)
      when side in [:buy, :sell] and is_integer(quantity) and quantity > 0 and
             pair != nil and is_binary(owner) and byte_size(owner) > 0 do
    id_fn = Keyword.get(opts, :id_fn, &generate_id/0)
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)

    {:ok,
     %__MODULE__{
       id: id_fn.(),
       pair: pair,
       owner: owner,
       side: side,
       order_type: :market,
       tif: :ioc,
       price: nil,
       quantity: quantity,
       remaining: quantity,
       state: :pending,
       created_at: now_fn.()
     }}
  end

  def market(_, _, _, _, _), do: {:error, :invalid_params}

  @doc "Fill quantity from an order. Returns error if fill_qty exceeds remaining."
  @spec fill(t(), pos_integer()) :: {:ok, t()} | {:error, :overfill}
  def fill(%__MODULE__{} = order, fill_qty)
      when is_integer(fill_qty) and fill_qty > 0 do
    if fill_qty > order.remaining do
      {:error, :overfill}
    else
      new_remaining = order.remaining - fill_qty
      new_state = if new_remaining == 0, do: :filled, else: :partially_filled
      {:ok, %{order | remaining: new_remaining, state: new_state}}
    end
  end

  @doc "Mark order as resting on the book."
  @spec rest(t()) :: {:ok, t()} | {:error, :invalid_state}
  def rest(%__MODULE__{state: :pending} = order), do: {:ok, %{order | state: :open}}
  def rest(%__MODULE__{state: :partially_filled} = order), do: {:ok, %{order | state: :open}}
  def rest(%__MODULE__{}), do: {:error, :invalid_state}

  @doc "Cancel an order."
  @spec cancel(t()) :: {:ok, t()} | {:error, :invalid_state}
  def cancel(%__MODULE__{state: s} = order) when s in [:pending, :open, :partially_filled] do
    {:ok, %{order | state: :cancelled}}
  end

  def cancel(%__MODULE__{}), do: {:error, :invalid_state}

  @doc "Reject an order with a reason."
  @spec reject(t(), atom()) :: {:ok, t()} | {:error, :invalid_state}
  def reject(%__MODULE__{state: :pending} = order, reason) do
    {:ok, %{order | state: :rejected, reject_reason: reason}}
  end

  def reject(%__MODULE__{}, _reason), do: {:error, :invalid_state}

  defp generate_id do
    Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end
end
