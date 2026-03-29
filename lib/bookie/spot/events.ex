defmodule Bookie.Spot.Events do
  @moduledoc "Event structs for spot trading."

  defmodule SpotFill do
    @moduledoc "A trade between a taker and maker."
    @enforce_keys [:trade_id, :pair, :taker_id, :maker_id, :side, :price, :quantity]
    defstruct [
      :trade_id,
      :pair,
      :taker_id,
      :taker_owner,
      :maker_id,
      :maker_owner,
      :side,
      :price,
      :quantity,
      :taker_fee,
      :maker_fee,
      :sequence,
      :timestamp
    ]

    @type t :: %__MODULE__{
            trade_id: String.t(),
            pair: atom() | String.t(),
            taker_id: String.t(),
            taker_owner: String.t() | nil,
            maker_id: String.t(),
            maker_owner: String.t() | nil,
            side: :buy | :sell,
            price: pos_integer(),
            quantity: pos_integer(),
            taker_fee: non_neg_integer() | nil,
            maker_fee: non_neg_integer() | nil,
            sequence: non_neg_integer() | nil,
            timestamp: DateTime.t() | nil
          }
  end

  defmodule SpotOrderResting do
    @moduledoc "Order added to book, waiting for match."
    @enforce_keys [:order]
    defstruct [:order]

    @type t :: %__MODULE__{order: Bookie.Spot.Order.t()}
  end

  defmodule SpotOrderRejected do
    @moduledoc "Order rejected."
    @enforce_keys [:order, :reason]
    defstruct [:order, :reason]

    @type t :: %__MODULE__{order: Bookie.Spot.Order.t(), reason: atom()}
  end
end
