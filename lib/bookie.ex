defmodule Bookie do
  @moduledoc """
  Stateless matching engine primitives: orders, positions, FIFO matching, depth aggregation, and fee calculation.

  Bookie provides pure functions for P2P perpetual futures trading. No GenServers,
  no ETS, no state management. The parent application manages all persistence
  and process lifecycle.

  ## Modules

  | Module | Purpose |
  |--------|---------|
  | `Bookie.Order` | Order creation, validation, state transitions |
  | `Bookie.Position` | Position lifecycle, PnL, liquidation calculations |
  | `Bookie.Matching` | FIFO P2P order matching |
  | `Bookie.Depth` | Order book depth aggregation |
  | `Bookie.Fee` | Fee calculation |
  | `Bookie.Events` | Input/output event structs |

  ## Event Pattern

  Functions return tagged tuples with event structs that the parent app
  can act on (persist, broadcast, etc.):

      {:matched, %OrderMatched{}, remaining_book}
      {:resting, %OrderResting{}}
      {:error, reason, %MatchingFailed{}, restored_book}
  """
end
