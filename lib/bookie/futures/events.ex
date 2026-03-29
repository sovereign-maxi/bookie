defmodule Bookie.Futures.Events do
  @moduledoc """
  Input and output event structs for Bookie.

  Events are pure data structures used as contracts between Bookie and
  the parent application. All events are serializable to JSON.
  """

  # --- Input Events ---

  defmodule OrderSubmitted do
    @moduledoc """
    Request to submit an order for matching.
    """
    @enforce_keys [:pubkey, :order_side, :market]
    defstruct [:pubkey, :order_side, :stake, :leverage, :entry_price, :market, :position_id]

    @type t :: %__MODULE__{
            pubkey: String.t(),
            order_side: :open_long | :open_short | :close,
            stake: pos_integer() | nil,
            leverage: pos_integer() | nil,
            entry_price: Decimal.t() | nil,
            market: String.t(),
            position_id: String.t() | nil
          }
  end

  defmodule BatchSubmitted do
    @moduledoc """
    Request to process a batch of orders.
    """
    @enforce_keys [:orders, :mark_price]
    defstruct [:orders, :mark_price]

    @type t :: %__MODULE__{
            orders: [Bookie.Futures.Order.t()],
            mark_price: Decimal.t()
          }
  end

  # --- Output Events ---

  defmodule OrderMatched do
    @moduledoc """
    Two orders were matched, creating linked positions.
    """
    @enforce_keys [
      :trade_id,
      :taker_order,
      :maker_order,
      :match_price,
      :long_position,
      :short_position
    ]
    defstruct [
      :trade_id,
      :taker_order,
      :maker_order,
      :match_price,
      :long_position,
      :short_position,
      :stake,
      :taker_fee,
      :maker_fee,
      :sequence,
      :timestamp
    ]

    @type t :: %__MODULE__{
            trade_id: String.t(),
            taker_order: Bookie.Futures.Order.t(),
            maker_order: Bookie.Futures.Order.t(),
            match_price: Decimal.t(),
            long_position: Bookie.Futures.Position.t(),
            short_position: Bookie.Futures.Position.t(),
            stake: pos_integer(),
            taker_fee: non_neg_integer() | nil,
            maker_fee: non_neg_integer() | nil,
            sequence: non_neg_integer() | nil,
            timestamp: DateTime.t()
          }
  end

  defmodule OrderResting do
    @moduledoc """
    Order added to book, waiting for counterparty.
    """
    @enforce_keys [:order]
    defstruct [:order]

    @type t :: %__MODULE__{
            order: Bookie.Futures.Order.t()
          }
  end

  defmodule OrderLiquidated do
    @moduledoc """
    Resting order liquidated (price moved past liquidation while waiting).
    """
    @enforce_keys [:order]
    defstruct [:order]

    @type t :: %__MODULE__{
            order: Bookie.Futures.Order.t()
          }
  end

  defmodule MatchingFailed do
    @moduledoc """
    Matching failed (e.g., slippage too high).
    """
    @enforce_keys [:taker_order, :reason]
    defstruct [:taker_order, :reason, :details]

    @type t :: %__MODULE__{
            taker_order: Bookie.Futures.Order.t(),
            reason: atom(),
            details: map() | nil
          }
  end

  defmodule OrderExpired do
    @moduledoc """
    Resting order expired (GTD time-in-force past expiry).
    """
    @enforce_keys [:order]
    defstruct [:order]

    @type t :: %__MODULE__{
            order: Bookie.Futures.Order.t()
          }
  end

  defmodule OrderRejected do
    @moduledoc """
    Order rejected (FOK insufficient liquidity, post-only would match, etc.).
    """
    @enforce_keys [:order, :reason]
    defstruct [:order, :reason]

    @type t :: %__MODULE__{
            order: Bookie.Futures.Order.t(),
            reason: atom()
          }
  end

  defmodule OrderAmended do
    @moduledoc """
    Resting order was amended (price/size changed).
    """
    @enforce_keys [:old_order, :new_order]
    defstruct [:old_order, :new_order]

    @type t :: %__MODULE__{
            old_order: Bookie.Futures.Order.t(),
            new_order: Bookie.Futures.Order.t()
          }
  end
end
