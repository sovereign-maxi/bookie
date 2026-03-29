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
  end

  defmodule SpotOrderResting do
    @moduledoc "Order added to book, waiting for match."
    @enforce_keys [:order]
    defstruct [:order]
  end

  defmodule SpotOrderRejected do
    @moduledoc "Order rejected."
    @enforce_keys [:order, :reason]
    defstruct [:order, :reason]
  end
end
