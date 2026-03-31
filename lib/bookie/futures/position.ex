defmodule Bookie.Futures.Position do
  @moduledoc """
  Position aggregate with pure calculation functions.

  No persistence, no price lookups, no side effects. The parent application
  manages ETS/storage, oracle prices, and process lifecycle.

  ## Position Lifecycle

  ```
  PENDING -> OPEN -> SETTLING -> CLOSED
                   \\-> LIQUIDATED
  ```

  - **PENDING**: Awaiting stake payment
  - **OPEN**: Active position with entry price set
  - **SETTLING**: Being closed, awaiting counterparty settlement
  - **CLOSED**: User closed, PnL realized
  - **LIQUIDATED**: Hit liquidation price, stake lost

  ## Terminology

  - **stake**: What you pay to enter (your max loss)
  - **size**: Position value = stake x leverage (notional exposure)
  """

  defstruct id: nil,
            market: "BTCUSD",
            pubkey: nil,
            pubkey_hash: nil,
            counterparty_position_id: nil,
            side: nil,
            leverage: nil,
            stake: nil,
            size: nil,
            entry_price: nil,
            exit_price: nil,
            liquidation_price: nil,
            state: nil,
            realized_pnl: 0,
            opened_at: nil,
            closed_at: nil,
            created_at: nil

  @type side :: :long | :short
  @type state :: :pending | :open | :settling | :closed | :liquidated
  @type t :: %__MODULE__{
          id: String.t(),
          market: String.t(),
          pubkey: String.t() | nil,
          pubkey_hash: String.t() | nil,
          counterparty_position_id: String.t() | nil,
          side: side(),
          leverage: pos_integer(),
          stake: pos_integer(),
          size: pos_integer() | nil,
          entry_price: Decimal.t() | nil,
          exit_price: Decimal.t() | nil,
          liquidation_price: Decimal.t() | nil,
          state: state(),
          realized_pnl: integer(),
          opened_at: String.t() | nil,
          closed_at: String.t() | nil,
          created_at: String.t()
        }

  # --- Limits ---

  @min_stake 1_000
  @max_stake 1_000_000
  @min_leverage 10
  @max_leverage 1_000
  # 50% - liquidation threshold
  @maintenance_ratio Decimal.new("0.5")

  @doc "Minimum position stake."
  @spec min_stake() :: 1_000
  def min_stake, do: @min_stake

  @doc "Maximum position stake."
  @spec max_stake() :: 1_000_000
  def max_stake, do: @max_stake

  @doc "Minimum allowed leverage multiplier."
  @spec min_leverage() :: 10
  def min_leverage, do: @min_leverage

  @doc "Maximum allowed leverage multiplier."
  @spec max_leverage() :: 1_000
  def max_leverage, do: @max_leverage

  @doc "Maintenance margin ratio (liquidation threshold)."
  @spec maintenance_ratio() :: Decimal.t()
  def maintenance_ratio, do: @maintenance_ratio

  # --- Constructor ---

  @doc """
  Creates a new pending position.

  ## Options

  - `:pubkey` - Trader's public key
  - `:side` - `:long` or `:short`
  - `:leverage` - Leverage multiplier (10-1000)
  - `:stake` - Stake amount (1,000-1,000,000)
  - `:market` - Market symbol (default: "BTCUSD")
  - `:id_fn` - Optional. Zero-arity function returning a unique ID string
  - `:now_fn` - Optional. Zero-arity function returning current `DateTime.t()`
  - `:hash_fn` - Optional. Function `(String.t() -> String.t())` to hash pubkey
  """
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, atom()}
  def new(attrs) when is_list(attrs), do: new(Map.new(attrs))

  def new(attrs) when is_map(attrs) do
    with :ok <- validate_side(attrs[:side]),
         :ok <- validate_leverage(attrs[:leverage]),
         :ok <- validate_stake(attrs[:stake]) do
      id_fn = attrs[:id_fn] || (&generate_id/0)
      now_fn = attrs[:now_fn] || (&DateTime.utc_now/0)
      hash_fn = attrs[:hash_fn]
      pubkey_hash = if hash_fn && attrs[:pubkey], do: hash_fn.(attrs[:pubkey]), else: nil

      position = %__MODULE__{
        id: id_fn.(),
        market: attrs[:market] || "BTCUSD",
        pubkey: attrs[:pubkey],
        pubkey_hash: pubkey_hash,
        counterparty_position_id: nil,
        side: attrs[:side],
        leverage: attrs[:leverage],
        stake: attrs[:stake],
        size: nil,
        entry_price: nil,
        exit_price: nil,
        liquidation_price: nil,
        state: :pending,
        realized_pnl: 0,
        opened_at: nil,
        closed_at: nil,
        created_at: DateTime.to_iso8601(now_fn.())
      }

      {:ok, position}
    end
  end

  # --- State Transitions ---

  @doc """
  Opens a position at the given entry price.
  """
  @spec open(t(), Decimal.t(), keyword()) :: {:ok, t()} | {:error, {:invalid_state, state()}}
  def open(position, entry_price, opts \\ [])

  def open(%__MODULE__{state: :pending} = position, entry_price, opts) do
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    size = calculate_size(position.stake, position.leverage)
    liq_price = calculate_liquidation_price(entry_price, position.side, position.leverage)

    {:ok,
     %{
       position
       | state: :open,
         entry_price: entry_price,
         size: size,
         liquidation_price: liq_price,
         opened_at: DateTime.to_iso8601(now_fn.())
     }}
  end

  def open(%__MODULE__{state: state}, _price, _opts), do: {:error, {:invalid_state, state}}

  @doc """
  Transitions position to settling state.
  """
  @spec settle(t()) :: {:ok, t()} | {:error, {:invalid_state, state()}}
  def settle(%__MODULE__{state: :open} = position) do
    {:ok, %{position | state: :settling}}
  end

  def settle(%__MODULE__{state: state}), do: {:error, {:invalid_state, state}}

  @doc """
  Closes a position at the given exit price.
  """
  @spec close(t(), Decimal.t(), keyword()) :: {:ok, t()} | {:error, {:invalid_state, state()}}
  def close(position, exit_price, opts \\ [])

  def close(%__MODULE__{state: state} = position, exit_price, opts)
      when state in [:open, :settling] do
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    pnl = calculate_pnl(position, exit_price)

    {:ok,
     %{
       position
       | state: :closed,
         exit_price: exit_price,
         realized_pnl: pnl,
         closed_at: DateTime.to_iso8601(now_fn.())
     }}
  end

  def close(%__MODULE__{state: state}, _price, _opts), do: {:error, {:invalid_state, state}}

  @doc """
  Liquidates a position.
  """
  @spec liquidate(t(), Decimal.t(), keyword()) :: {:ok, t()} | {:error, {:invalid_state, state()}}
  def liquidate(position, mark_price, opts \\ [])

  def liquidate(%__MODULE__{state: :open} = position, mark_price, opts) do
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)

    {:ok,
     %{
       position
       | state: :liquidated,
         exit_price: mark_price,
         realized_pnl: -position.stake,
         closed_at: DateTime.to_iso8601(now_fn.())
     }}
  end

  def liquidate(%__MODULE__{state: state}, _price, _opts), do: {:error, {:invalid_state, state}}

  # --- Calculations ---

  @doc """
  Calculates unrealized PnL at a given mark price.

  PnL is capped at -stake (max loss). Max profit depends on
  counterparty's stake - use `calculate_pnl_capped/3` for settlement.
  """
  @spec calculate_pnl(t(), Decimal.t()) :: integer()
  def calculate_pnl(%__MODULE__{entry_price: nil}, _mark_price), do: 0
  def calculate_pnl(%__MODULE__{size: nil}, _mark_price), do: 0

  def calculate_pnl(%__MODULE__{} = position, mark_price) do
    price_change =
      Decimal.div(
        Decimal.sub(mark_price, position.entry_price),
        position.entry_price
      )

    direction = if position.side == :long, do: Decimal.new(1), else: Decimal.new(-1)

    raw_pnl =
      position.size
      |> Decimal.new()
      |> Decimal.mult(price_change)
      |> Decimal.mult(direction)
      |> Decimal.round(0, :floor)
      |> Decimal.to_integer()

    max(raw_pnl, -position.stake)
  end

  @doc """
  Calculates PnL capped by counterparty's stake (for settlement).

  In P2P trading, winner can't profit more than loser can lose.
  """
  @spec calculate_pnl_capped(t(), Decimal.t(), pos_integer()) :: integer()
  def calculate_pnl_capped(%__MODULE__{} = position, mark_price, counterparty_stake) do
    pnl = calculate_pnl(position, mark_price)

    if pnl > 0 do
      min(pnl, counterparty_stake)
    else
      pnl
    end
  end

  @doc """
  Calculates liquidation price.

  For long: `entry * (1 - maintenance_ratio / leverage)`
  For short: `entry * (1 + maintenance_ratio / leverage)`
  """
  @spec calculate_liquidation_price(Decimal.t(), side(), pos_integer()) :: Decimal.t()
  def calculate_liquidation_price(entry_price, side, leverage) do
    threshold = Decimal.div(@maintenance_ratio, Decimal.new(leverage))

    case side do
      :long ->
        multiplier = Decimal.sub(Decimal.new(1), threshold)
        Decimal.round(Decimal.mult(entry_price, multiplier), 2)

      :short ->
        multiplier = Decimal.add(Decimal.new(1), threshold)
        Decimal.round(Decimal.mult(entry_price, multiplier), 2)
    end
  end

  @doc """
  Checks if position should be liquidated at given mark price.
  """
  @spec should_liquidate?(t(), Decimal.t()) :: boolean()
  def should_liquidate?(
        %__MODULE__{state: :open, liquidation_price: liq_price, side: side},
        mark_price
      ) do
    case side do
      :long -> Decimal.compare(mark_price, liq_price) != :gt
      :short -> Decimal.compare(mark_price, liq_price) != :lt
    end
  end

  def should_liquidate?(_position, _mark_price), do: false

  @doc """
  Calculates position size (notional value).

  `size = stake x leverage`
  """
  @spec calculate_size(pos_integer(), pos_integer()) :: pos_integer()
  def calculate_size(stake, leverage), do: stake * leverage

  @doc """
  Calculates ROI percentage, rounded to 2 decimal places.
  """
  @spec calculate_roi(t()) :: float()
  def calculate_roi(%__MODULE__{stake: stake, realized_pnl: pnl}) when stake > 0 do
    Float.round(pnl / stake * 100, 2)
  end

  def calculate_roi(_position), do: 0.0

  @doc """
  Checks if stake can be removed without triggering issues.

  Returns `:ok` if safe, or `{:error, reason}` if not. Does NOT check
  current market price (that's the app's responsibility).
  """
  @spec can_remove_stake?(t(), pos_integer()) :: :ok | {:error, atom()}
  def can_remove_stake?(%__MODULE__{state: :open} = position, amount) do
    new_stake = position.stake - amount

    cond do
      new_stake < @min_stake ->
        {:error, :below_minimum}

      div(position.size, max(new_stake, 1)) > @max_leverage ->
        {:error, :leverage_too_high}

      true ->
        :ok
    end
  end

  def can_remove_stake?(%__MODULE__{state: state}, _amount), do: {:error, {:invalid_state, state}}

  @doc """
  Recalculates liquidation price after stake change.

  Returns updated position fields (new stake, leverage, liquidation price).
  """
  @spec recalculate_after_stake_change(t(), integer()) ::
          {:ok, %{stake: pos_integer(), leverage: pos_integer(), liquidation_price: Decimal.t()}}
          | {:error, atom()}
  def recalculate_after_stake_change(%__MODULE__{state: :open} = position, delta) do
    new_stake = position.stake + delta
    new_leverage = div(position.size, new_stake)

    cond do
      new_stake < @min_stake ->
        {:error, :stake_too_low}

      new_stake > @max_stake ->
        {:error, :stake_too_high}

      new_leverage < @min_leverage ->
        {:error, :leverage_too_low}

      new_leverage > @max_leverage ->
        {:error, :leverage_too_high}

      true ->
        new_liq_price =
          calculate_liquidation_price(position.entry_price, position.side, new_leverage)

        {:ok,
         %{
           stake: new_stake,
           leverage: new_leverage,
           liquidation_price: new_liq_price
         }}
    end
  end

  def recalculate_after_stake_change(%__MODULE__{state: state}, _delta) do
    {:error, {:invalid_state, state}}
  end

  # --- Serialization ---

  @doc """
  Converts position to a JSON-safe map.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = position) do
    %{
      id: position.id,
      market: position.market,
      pubkey_hash: position.pubkey_hash,
      counterparty_position_id: position.counterparty_position_id,
      side: Atom.to_string(position.side),
      leverage: position.leverage,
      stake: position.stake,
      size: position.size,
      entry_price: decimal_to_string(position.entry_price),
      exit_price: decimal_to_string(position.exit_price),
      liquidation_price: decimal_to_string(position.liquidation_price),
      state: Atom.to_string(position.state),
      realized_pnl: position.realized_pnl,
      opened_at: position.opened_at,
      closed_at: position.closed_at
    }
  end

  # --- Private Functions ---

  defp generate_id do
    Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
  end

  defp validate_side(side) when side in [:long, :short], do: :ok
  defp validate_side(_invalid), do: {:error, :invalid_side}

  defp validate_leverage(lev)
       when is_integer(lev) and lev >= @min_leverage and lev <= @max_leverage,
       do: :ok

  defp validate_leverage(lev) when is_integer(lev) and lev < @min_leverage,
    do: {:error, :leverage_too_low}

  defp validate_leverage(lev) when is_integer(lev) and lev > @max_leverage,
    do: {:error, :leverage_too_high}

  defp validate_leverage(_invalid), do: {:error, :invalid_leverage}

  defp validate_stake(stake)
       when is_integer(stake) and stake >= @min_stake and stake <= @max_stake,
       do: :ok

  defp validate_stake(stake) when is_integer(stake) and stake < @min_stake,
    do: {:error, :stake_too_low}

  defp validate_stake(stake) when is_integer(stake) and stake > @max_stake,
    do: {:error, :stake_too_high}

  defp validate_stake(_invalid), do: {:error, :invalid_stake}

  defp decimal_to_string(nil), do: nil
  defp decimal_to_string(%Decimal{} = d), do: Decimal.to_string(d)
end
