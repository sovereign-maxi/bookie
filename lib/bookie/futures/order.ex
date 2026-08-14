defmodule Bookie.Futures.Order do
  @moduledoc """
  Order aggregate for position entry/exit.

  Pure struct with creation, validation, and state transitions.
  No persistence, no side effects.

  ## Order Lifecycle

  ```
  PENDING -> MATCHED (found counterparty)
          -> RESTING (waiting on book)
          -> REJECTED (validation failed)
          -> CANCELLED (user cancelled)
          -> LIQUIDATED (price moved past liquidation while resting)
  ```

  ## Resting Order Liquidation

  Orders sitting on the book have an entry_price and liquidation_price.
  If the market moves past the liquidation price before matching,
  the order is removed (would be underwater from the start).

  This results in ZERO loss to the user - funds aren't locked yet since
  no counterparty has matched.
  """

  alias Bookie.Futures.Position

  defstruct [
    :id,
    :market,
    :pubkey,
    :pubkey_hash,
    :order_side,
    :leverage,
    :stake,
    :remaining,
    :entry_price,
    :liquidation_price,
    :trigger_price,
    :trigger_condition,
    :position_id,
    :state,
    :reject_reason,
    :filled_at,
    :created_at,
    order_type: :limit,
    time_in_force: :gtc,
    expires_at: nil,
    reduce_only: false
  ]

  @type order_side :: :open_long | :open_short | :close
  @type order_type :: :limit | :market
  @type state :: :pending | :resting | :filled | :rejected | :cancelled | :liquidated
  @type time_in_force :: :gtc | :ioc | :fok | :post_only | :gtd
  @type trigger_condition :: :gte | :lte
  @type t :: %__MODULE__{
          id: String.t(),
          market: String.t() | nil,
          pubkey: String.t(),
          pubkey_hash: String.t() | nil,
          order_side: order_side(),
          order_type: order_type(),
          leverage: pos_integer() | nil,
          stake: pos_integer() | nil,
          remaining: non_neg_integer() | nil,
          entry_price: Decimal.t() | nil,
          liquidation_price: Decimal.t() | nil,
          trigger_price: Decimal.t() | nil,
          trigger_condition: trigger_condition() | nil,
          position_id: String.t() | nil,
          state: state(),
          reject_reason: String.t() | nil,
          filled_at: DateTime.t() | nil,
          created_at: DateTime.t(),
          time_in_force: time_in_force(),
          expires_at: DateTime.t() | nil,
          reduce_only: boolean()
        }

  @default_market "BTCUSD"

  @min_stake 1_000
  @max_stake 1_000_000
  @min_leverage 10
  @max_leverage 1_000

  # --- Constructors ---

  @doc """
  Creates an order to open a long position.
  """
  @spec long(String.t(), pos_integer(), pos_integer(), Decimal.t(), keyword()) ::
          {:ok, t()} | {:error, atom()}
  def long(pubkey, stake, leverage, entry_price, opts \\ []) do
    new(
      Keyword.merge(opts,
        pubkey: pubkey,
        order_side: :open_long,
        stake: stake,
        leverage: leverage,
        entry_price: entry_price
      )
    )
  end

  @doc """
  Creates an order to open a short position.
  """
  @spec short(String.t(), pos_integer(), pos_integer(), Decimal.t(), keyword()) ::
          {:ok, t()} | {:error, atom()}
  def short(pubkey, stake, leverage, entry_price, opts \\ []) do
    new(
      Keyword.merge(opts,
        pubkey: pubkey,
        order_side: :open_short,
        stake: stake,
        leverage: leverage,
        entry_price: entry_price
      )
    )
  end

  @doc """
  Creates a market order to open a long position.

  Market orders have no entry price, skip slippage checks,
  and are implicitly IOC (fill what's available, never rest).
  """
  @spec market_long(String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, atom()}
  def market_long(pubkey, stake, leverage, opts \\ []) do
    new(
      Keyword.merge(opts,
        pubkey: pubkey,
        order_side: :open_long,
        order_type: :market,
        stake: stake,
        leverage: leverage,
        time_in_force: :ioc
      )
    )
  end

  @doc """
  Creates a market order to open a short position.
  """
  @spec market_short(String.t(), pos_integer(), pos_integer(), keyword()) ::
          {:ok, t()} | {:error, atom()}
  def market_short(pubkey, stake, leverage, opts \\ []) do
    new(
      Keyword.merge(opts,
        pubkey: pubkey,
        order_side: :open_short,
        order_type: :market,
        stake: stake,
        leverage: leverage,
        time_in_force: :ioc
      )
    )
  end

  @doc """
  Creates an order to close a position.
  """
  @spec close(String.t(), String.t(), keyword()) :: {:ok, t()} | {:error, atom()}
  def close(pubkey, position_id, opts \\ []) do
    new(
      Keyword.merge(opts,
        pubkey: pubkey,
        order_side: :close,
        position_id: position_id
      )
    )
  end

  @doc """
  Creates a new order.

  ## Options

  - `:market` - Market symbol (default: "BTCUSD")
  - `:pubkey` - Required. Trader's public key
  - `:order_side` - Required. One of `:open_long`, `:open_short`, or `:close`
  - `:stake` - Required for opening orders. Stake amount
  - `:leverage` - Required for opening orders. Leverage multiplier
  - `:entry_price` - Optional. Entry price from oracle
  - `:position_id` - Required for close orders
  - `:id_fn` - Optional. Zero-arity function returning a unique ID string
  - `:now_fn` - Optional. Zero-arity function returning current `DateTime.t()`
  - `:hash_fn` - Optional. Function `(String.t() -> String.t())` to hash pubkey
  """
  @spec new(keyword() | map()) :: {:ok, t()} | {:error, atom()}
  def new(attrs) when is_list(attrs), do: new(Map.new(attrs))

  def new(attrs) when is_map(attrs) do
    with :ok <- validate_pubkey(attrs[:pubkey]),
         :ok <- validate_order_side(attrs[:order_side]),
         :ok <- validate_market(attrs[:market]),
         :ok <- validate_order_type(attrs[:order_type]),
         :ok <- validate_open_params(attrs),
         :ok <- validate_time_in_force(attrs[:time_in_force]),
         :ok <- validate_expires_at(attrs[:time_in_force], attrs[:expires_at]),
         :ok <- validate_trigger(attrs[:trigger_price], attrs[:trigger_condition]),
         :ok <- validate_market_tif(attrs[:order_type], attrs[:time_in_force]) do
      liquidation_price = calculate_liquidation_price(attrs)

      id_fn = attrs[:id_fn] || (&generate_id/0)
      now_fn = attrs[:now_fn] || (&DateTime.utc_now/0)
      hash_fn = attrs[:hash_fn]
      pubkey_hash = if hash_fn, do: hash_fn.(attrs[:pubkey]), else: nil
      tif = attrs[:time_in_force] || :gtc
      order_type = attrs[:order_type] || :limit

      order = %__MODULE__{
        id: id_fn.(),
        market: attrs[:market] || @default_market,
        pubkey: attrs[:pubkey],
        pubkey_hash: pubkey_hash,
        order_side: attrs[:order_side],
        order_type: order_type,
        leverage: attrs[:leverage],
        stake: attrs[:stake],
        remaining: attrs[:stake],
        entry_price: attrs[:entry_price],
        liquidation_price: liquidation_price,
        trigger_price: attrs[:trigger_price],
        trigger_condition: attrs[:trigger_condition],
        position_id: attrs[:position_id],
        state: :pending,
        created_at: now_fn.(),
        time_in_force: tif,
        expires_at: attrs[:expires_at],
        reduce_only: attrs[:reduce_only] == true
      }

      {:ok, order}
    end
  end

  # --- State Transitions ---

  @doc """
  Marks order as filled (matched with counterparty).
  """
  @spec fill(t(), keyword()) :: {:ok, t()} | {:error, term()}
  def fill(order, opts \\ [])

  def fill(%__MODULE__{state: state} = order, opts) when state in [:pending, :resting] do
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    {:ok, %{order | state: :filled, filled_at: now_fn.()}}
  end

  def fill(%__MODULE__{state: state}, _opts), do: {:error, {:invalid_state, state}}

  @doc """
  Marks order as resting on book.
  """
  @spec rest(t()) :: {:ok, t()} | {:error, term()}
  def rest(%__MODULE__{state: :pending} = order) do
    {:ok, %{order | state: :resting}}
  end

  def rest(%__MODULE__{state: state}), do: {:error, {:invalid_state, state}}

  @doc """
  Rejects an order with a reason.
  """
  @spec reject(t(), String.t()) :: {:ok, t()} | {:error, term()}
  def reject(%__MODULE__{state: :pending} = order, reason) do
    {:ok, %{order | state: :rejected, reject_reason: reason}}
  end

  def reject(%__MODULE__{state: state}, _reason), do: {:error, {:invalid_state, state}}

  @doc """
  Cancels a pending or resting order.
  """
  @spec cancel(t()) :: {:ok, t()} | {:error, term()}
  def cancel(%__MODULE__{state: state} = order) when state in [:pending, :resting] do
    {:ok, %{order | state: :cancelled}}
  end

  def cancel(%__MODULE__{state: state}), do: {:error, {:invalid_state, state}}

  @doc """
  Marks a resting order as liquidated (price moved past liquidation while waiting).
  """
  @spec liquidate(t()) :: {:ok, t()} | {:error, term()}
  def liquidate(%__MODULE__{state: :resting} = order) do
    {:ok, %{order | state: :liquidated}}
  end

  def liquidate(%__MODULE__{state: state}), do: {:error, {:invalid_state, state}}

  @doc """
  Partially fills an order, decrementing remaining.

  If remaining reaches 0, transitions to :filled.
  """
  @spec partially_fill(t(), pos_integer(), keyword()) :: {:ok, t()} | {:error, term()}
  def partially_fill(order, fill_amount, opts \\ [])

  def partially_fill(%__MODULE__{state: state} = order, fill_amount, opts)
      when state in [:pending, :resting] do
    new_remaining = order.remaining - fill_amount

    cond do
      fill_amount <= 0 ->
        {:error, :invalid_fill_amount}

      fill_amount < @min_stake ->
        {:error, :fill_below_minimum}

      new_remaining < 0 ->
        {:error, :fill_exceeds_remaining}

      new_remaining == 0 ->
        now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
        {:ok, %{order | remaining: 0, state: :filled, filled_at: now_fn.()}}

      true ->
        {:ok, %{order | remaining: new_remaining}}
    end
  end

  def partially_fill(%__MODULE__{state: state}, _fill_amount, _opts),
    do: {:error, {:invalid_state, state}}

  @doc """
  Checks if a GTD order has expired.
  """
  @spec expired?(t(), DateTime.t()) :: boolean()
  def expired?(%__MODULE__{time_in_force: :gtd, expires_at: %DateTime{} = expires}, now) do
    DateTime.compare(now, expires) != :lt
  end

  def expired?(_order, _now), do: false

  @doc """
  Amends a resting order's price and/or stake.

  Returns the updated order. If entry_price changes, liquidation_price is recalculated.
  If stake changes, remaining is adjusted by the same delta.
  """
  @spec amend(t(), keyword()) :: {:ok, t()} | {:error, term()}
  def amend(%__MODULE__{state: :resting} = order, changes) do
    new_price = Keyword.get(changes, :entry_price, order.entry_price)
    new_stake = Keyword.get(changes, :stake, order.stake)

    stake_delta = new_stake - order.stake
    new_remaining = order.remaining + stake_delta

    with :ok <- validate_amend_stake(new_stake),
         :ok <- validate_amend_remaining(new_remaining) do
      liq_price =
        calculate_liquidation_price(%{
          order_side: order.order_side,
          entry_price: new_price,
          leverage: order.leverage
        })

      {:ok,
       %{
         order
         | entry_price: new_price,
           stake: new_stake,
           remaining: new_remaining,
           liquidation_price: liq_price
       }}
    end
  end

  def amend(%__MODULE__{state: state}, _changes), do: {:error, {:invalid_state, state}}

  @doc """
  Checks if a resting order should be liquidated at the given mark price.
  """
  @spec should_liquidate?(t(), Decimal.t()) :: boolean()
  def should_liquidate?(
        %__MODULE__{order_side: :open_long, liquidation_price: %Decimal{} = liq_price},
        mark_price
      ) do
    Decimal.compare(mark_price, liq_price) in [:lt, :eq]
  end

  def should_liquidate?(
        %__MODULE__{order_side: :open_short, liquidation_price: %Decimal{} = liq_price},
        mark_price
      ) do
    Decimal.compare(mark_price, liq_price) in [:gt, :eq]
  end

  def should_liquidate?(_order, _mark_price), do: false

  # --- Queries ---

  @doc """
  Checks if this is an opening order.
  """
  @spec opening?(t()) :: boolean()
  def opening?(%__MODULE__{order_side: side}) when side in [:open_long, :open_short], do: true
  def opening?(_order), do: false

  @doc """
  Checks if this is a closing order.
  """
  @spec closing?(t()) :: boolean()
  def closing?(%__MODULE__{order_side: :close}), do: true
  def closing?(_order), do: false

  @doc """
  Returns the position side for an opening order.
  """
  @spec position_side(t()) :: :long | :short | nil
  def position_side(%__MODULE__{order_side: :open_long}), do: :long
  def position_side(%__MODULE__{order_side: :open_short}), do: :short
  def position_side(_order), do: nil

  @doc """
  Returns the opposite side for matching.

  Longs match with shorts and vice versa.
  """
  @spec opposite_side(t()) :: :open_short | :open_long | nil
  def opposite_side(%__MODULE__{order_side: :open_long}), do: :open_short
  def opposite_side(%__MODULE__{order_side: :open_short}), do: :open_long
  def opposite_side(_order), do: nil

  @doc """
  Checks if this is a market order.
  """
  @spec market?(t()) :: boolean()
  def market?(%__MODULE__{order_type: :market}), do: true
  def market?(_order), do: false

  @doc """
  Checks if a trigger order's condition is met at the given mark price.

  Returns `true` if the order has a trigger and the condition is satisfied.
  Returns `false` for orders without triggers.
  """
  @spec triggered?(t(), Decimal.t()) :: boolean()
  def triggered?(%__MODULE__{trigger_price: tp, trigger_condition: :gte}, mark_price)
      when not is_nil(tp) do
    Decimal.compare(mark_price, tp) != :lt
  end

  def triggered?(%__MODULE__{trigger_price: tp, trigger_condition: :lte}, mark_price)
      when not is_nil(tp) do
    Decimal.compare(mark_price, tp) != :gt
  end

  def triggered?(_order, _mark_price), do: false

  @doc """
  Checks if this is a reduce-only order.
  """
  @spec reduce_only?(t()) :: boolean()
  def reduce_only?(%__MODULE__{reduce_only: true}), do: true
  def reduce_only?(_order), do: false

  # --- Limits ---

  @doc "Minimum stake amount."
  @spec min_stake() :: 1_000
  def min_stake, do: @min_stake

  @doc "Maximum stake amount."
  @spec max_stake() :: 1_000_000
  def max_stake, do: @max_stake

  @doc "Minimum leverage multiplier."
  @spec min_leverage() :: 10
  def min_leverage, do: @min_leverage

  @doc "Maximum leverage multiplier."
  @spec max_leverage() :: 1_000
  def max_leverage, do: @max_leverage

  # --- Private Functions ---

  defp calculate_liquidation_price(%{
         order_side: side,
         entry_price: entry_price,
         leverage: leverage
       })
       when side in [:open_long, :open_short] and not is_nil(entry_price) and
              not is_nil(leverage) do
    pos_side = if side == :open_long, do: :long, else: :short
    Position.calculate_liquidation_price(entry_price, pos_side, leverage)
  end

  defp calculate_liquidation_price(_attrs), do: nil

  defp generate_id do
    Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  end

  defp validate_pubkey(nil), do: {:error, :pubkey_required}
  defp validate_pubkey(pk) when is_binary(pk) and byte_size(pk) > 0, do: :ok
  defp validate_pubkey(_invalid), do: {:error, :invalid_pubkey}

  defp validate_market(nil), do: :ok
  defp validate_market(m) when is_binary(m) and byte_size(m) > 0, do: :ok
  defp validate_market(_invalid), do: {:error, :invalid_market}

  defp validate_order_side(side) when side in [:open_long, :open_short, :close], do: :ok
  defp validate_order_side(nil), do: {:error, :order_side_required}
  defp validate_order_side(_invalid), do: {:error, :invalid_order_side}

  defp validate_open_params(%{order_side: side} = attrs) when side in [:open_long, :open_short] do
    with :ok <- validate_stake(attrs[:stake]) do
      validate_leverage(attrs[:leverage])
    end
  end

  defp validate_open_params(%{order_side: :close, position_id: nil}) do
    {:error, :position_id_required}
  end

  defp validate_open_params(_other), do: :ok

  defp validate_stake(nil), do: {:error, :stake_required}

  defp validate_stake(s) when is_integer(s) and s >= @min_stake and s <= @max_stake,
    do: :ok

  defp validate_stake(s) when is_integer(s) and s < @min_stake, do: {:error, :stake_too_low}

  defp validate_stake(s) when is_integer(s) and s > @max_stake,
    do: {:error, :stake_too_high}

  defp validate_stake(_invalid), do: {:error, :invalid_stake}

  defp validate_leverage(nil), do: {:error, :leverage_required}

  defp validate_leverage(l) when is_integer(l) and l >= @min_leverage and l <= @max_leverage,
    do: :ok

  defp validate_leverage(l) when is_integer(l) and l < @min_leverage,
    do: {:error, :leverage_too_low}

  defp validate_leverage(l) when is_integer(l) and l > @max_leverage,
    do: {:error, :leverage_too_high}

  defp validate_leverage(_invalid), do: {:error, :invalid_leverage}

  defp validate_order_type(nil), do: :ok
  defp validate_order_type(t) when t in [:limit, :market], do: :ok
  defp validate_order_type(_invalid), do: {:error, :invalid_order_type}

  defp validate_trigger(nil, nil), do: :ok
  defp validate_trigger(%Decimal{}, condition) when condition in [:gte, :lte], do: :ok
  defp validate_trigger(%Decimal{}, nil), do: {:error, :trigger_condition_required}
  defp validate_trigger(nil, _condition), do: {:error, :trigger_price_required}
  defp validate_trigger(_price, _condition), do: {:error, :invalid_trigger}

  @valid_tifs [:gtc, :ioc, :fok, :post_only, :gtd]

  defp validate_time_in_force(nil), do: :ok
  defp validate_time_in_force(tif) when tif in @valid_tifs, do: :ok
  defp validate_time_in_force(_invalid), do: {:error, :invalid_time_in_force}

  # Market orders are implicitly IOC — they must never rest on the book.
  defp validate_market_tif(:market, :ioc), do: :ok
  defp validate_market_tif(:market, _tif), do: {:error, :market_order_must_be_ioc}
  defp validate_market_tif(_order_type, _tif), do: :ok

  defp validate_expires_at(:gtd, nil), do: {:error, :expires_at_required}
  defp validate_expires_at(:gtd, %DateTime{}), do: :ok
  defp validate_expires_at(:gtd, _invalid), do: {:error, :invalid_expires_at}
  defp validate_expires_at(_tif, nil), do: :ok
  defp validate_expires_at(_tif, _expires), do: {:error, :expires_at_not_allowed}

  defp validate_amend_stake(stake)
       when is_integer(stake) and stake >= @min_stake and stake <= @max_stake, do: :ok

  defp validate_amend_stake(stake) when is_integer(stake) and stake < @min_stake,
    do: {:error, :stake_too_low}

  defp validate_amend_stake(stake) when is_integer(stake) and stake > @max_stake,
    do: {:error, :stake_too_high}

  defp validate_amend_stake(_), do: {:error, :invalid_stake}

  defp validate_amend_remaining(remaining) when remaining > 0, do: :ok
  defp validate_amend_remaining(_), do: {:error, :remaining_would_be_negative}
end
