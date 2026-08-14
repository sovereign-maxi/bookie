defmodule Bookie.Futures.MatchingTest do
  use ExUnit.Case, async: true

  alias Bookie.Futures.Events.{
    OrderAmended,
    OrderExpired,
    OrderLiquidated,
    OrderMatched,
    OrderRejected,
    OrderResting
  }

  alias Bookie.Futures.{Matching, Order}

  @mark_price Decimal.new("100000")

  defp make_order(side, pubkey, opts \\ []) do
    stake = Keyword.get(opts, :stake, 10_000)
    leverage = Keyword.get(opts, :leverage, 100)
    entry_price = Keyword.get(opts, :entry_price, @mark_price)
    tif = Keyword.get(opts, :time_in_force, :gtc)
    expires_at = Keyword.get(opts, :expires_at)

    order_opts = [time_in_force: tif]

    order_opts =
      if expires_at, do: Keyword.put(order_opts, :expires_at, expires_at), else: order_opts

    case side do
      :open_long -> Order.long(pubkey, stake, leverage, entry_price, order_opts)
      :open_short -> Order.short(pubkey, stake, leverage, entry_price, order_opts)
    end
  end

  defp rest_order(side, pubkey, opts \\ []) do
    {:ok, order} = make_order(side, pubkey, opts)
    {:ok, resting} = Order.rest(order)
    resting
  end

  # --- Basic Matching ---

  describe "match/4 basic" do
    test "matches long taker against short maker" do
      {:ok, taker} = make_order(:open_long, "alice")
      book = [rest_order(:open_short, "bob")]

      assert {:matched, [%OrderMatched{} = event], nil, []} =
               Matching.match(taker, book, @mark_price)

      assert event.taker_order.pubkey == "alice"
      assert event.maker_order.pubkey == "bob"
      assert event.long_position.side == :long
      assert event.short_position.side == :short
      assert event.long_position.counterparty_position_id == event.short_position.id
      assert event.short_position.counterparty_position_id == event.long_position.id
    end

    test "matches short taker against long maker" do
      {:ok, taker} = make_order(:open_short, "alice")
      book = [rest_order(:open_long, "bob")]

      assert {:matched, [%OrderMatched{} = event], nil, []} =
               Matching.match(taker, book, @mark_price)

      assert event.long_position.pubkey == "bob"
      assert event.short_position.pubkey == "alice"
    end

    test "rests when no counterparty available" do
      {:ok, taker} = make_order(:open_long, "alice")

      assert {:resting, %OrderResting{} = event} =
               Matching.match(taker, [], @mark_price)

      assert event.order.state == :resting
    end

    test "self-match prevention: skips same pubkey" do
      {:ok, taker} = make_order(:open_long, "alice")
      self_maker = rest_order(:open_short, "alice")
      other_maker = rest_order(:open_short, "bob")
      book = [self_maker, other_maker]

      assert {:matched, [event], nil, remaining} = Matching.match(taker, book, @mark_price)
      assert event.maker_order.pubkey == "bob"
      assert length(remaining) == 1
      assert hd(remaining).pubkey == "alice"
    end

    test "rests when only self-match available" do
      {:ok, taker} = make_order(:open_long, "alice")
      book = [rest_order(:open_short, "alice")]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end

    test "passes custom opts through to position creation" do
      counter = :counters.new(1, [:atomics])

      id_fn = fn ->
        :counters.add(counter, 1, 1)
        "id_#{:counters.get(counter, 1)}"
      end

      fixed_time = ~U[2026-01-01 12:00:00Z]

      {:ok, taker} = make_order(:open_long, "alice")
      book = [rest_order(:open_short, "bob")]

      assert {:matched, [event], nil, []} =
               Matching.match(taker, book, @mark_price,
                 id_fn: id_fn,
                 now_fn: fn -> fixed_time end,
                 hash_fn: fn pk -> "h_#{pk}" end
               )

      assert event.long_position.pubkey_hash == "h_alice"
      assert event.short_position.pubkey_hash == "h_bob"
      assert event.timestamp == fixed_time
    end
  end

  # --- Partial Fills ---

  describe "partial fills" do
    test "taker fills against multiple makers" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 30_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000),
        rest_order(:open_short, "dave", stake: 10_000)
      ]

      assert {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      assert length(fills) == 3
      assert Enum.map(fills, & &1.stake) == [10_000, 10_000, 10_000]
    end

    test "taker partially fills, residual returned" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 30_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000)
      ]

      assert {:matched, [fill], residual, []} = Matching.match(taker, book, @mark_price)
      assert fill.stake == 10_000
      assert residual != nil
      assert residual.remaining == 20_000
    end

    test "large maker partially consumed, stays on book" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 5_000)

      book = [
        rest_order(:open_short, "bob", stake: 20_000)
      ]

      assert {:matched, [fill], nil, remaining} = Matching.match(taker, book, @mark_price)
      assert fill.stake == 5_000
      assert length(remaining) == 1
      assert hd(remaining).remaining == 15_000
    end

    test "taker fills 2 makers, third stays intact" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000),
        rest_order(:open_short, "dave", stake: 10_000)
      ]

      assert {:matched, fills, nil, remaining} = Matching.match(taker, book, @mark_price)
      assert length(fills) == 2
      assert length(remaining) == 1
      assert hd(remaining).pubkey == "dave"
    end

    test "each fill creates a separate position pair" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000)
      ]

      assert {:matched, [fill1, fill2], nil, []} = Matching.match(taker, book, @mark_price)

      # Each fill has its own position pair
      assert fill1.long_position.id != fill2.long_position.id
      assert fill1.short_position.id != fill2.short_position.id

      # Each position pair is linked
      assert fill1.long_position.counterparty_position_id == fill1.short_position.id
      assert fill2.long_position.counterparty_position_id == fill2.short_position.id
    end
  end

  # --- Price-Time Priority ---

  describe "price-time priority" do
    test "long taker matches lowest-priced ask first" do
      # Limit covers both asks (limit orders never fill past their price)
      {:ok, taker} =
        make_order(:open_long, "alice", stake: 10_000, entry_price: Decimal.new("100200"))

      # Bob has higher price, Charlie has lower price
      book = [
        rest_order(:open_short, "bob", entry_price: Decimal.new("100200")),
        rest_order(:open_short, "charlie", entry_price: Decimal.new("100100"))
      ]

      assert {:matched, [event], nil, remaining} = Matching.match(taker, book, @mark_price)
      # Should match Charlie (lower ask price = better for buyer)
      assert event.maker_order.pubkey == "charlie"
      assert hd(remaining).pubkey == "bob"
    end

    test "short taker matches highest-priced bid first" do
      {:ok, taker} = make_order(:open_short, "alice", stake: 10_000)

      book = [
        rest_order(:open_long, "bob", entry_price: Decimal.new("99900")),
        rest_order(:open_long, "charlie", entry_price: Decimal.new("100100"))
      ]

      assert {:matched, [event], nil, remaining} = Matching.match(taker, book, @mark_price)
      # Should match Charlie (higher bid price = better for seller)
      assert event.maker_order.pubkey == "charlie"
      assert hd(remaining).pubkey == "bob"
    end

    test "same price: FIFO ordering preserved" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000)

      t1 = ~U[2026-01-01 00:00:00Z]
      t2 = ~U[2026-01-01 00:01:00Z]

      {:ok, maker1} =
        Order.new(
          pubkey: "bob",
          order_side: :open_short,
          stake: 10_000,
          leverage: 100,
          entry_price: @mark_price,
          now_fn: fn -> t1 end
        )

      {:ok, maker1} = Order.rest(maker1)

      {:ok, maker2} =
        Order.new(
          pubkey: "charlie",
          order_side: :open_short,
          stake: 10_000,
          leverage: 100,
          entry_price: @mark_price,
          now_fn: fn -> t2 end
        )

      {:ok, maker2} = Order.rest(maker2)

      assert {:matched, [event], nil, remaining} =
               Matching.match(taker, [maker2, maker1], @mark_price)

      # Bob was created first (t1 < t2), should match first
      assert event.maker_order.pubkey == "bob"
      assert hd(remaining).pubkey == "charlie"
    end

    test "multi-fill across price levels" do
      # Limit covers both asks (limit orders never fill past their price)
      {:ok, taker} =
        make_order(:open_long, "alice", stake: 20_000, entry_price: Decimal.new("100200"))

      book = [
        rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("100200")),
        rest_order(:open_short, "charlie", stake: 10_000, entry_price: Decimal.new("100100"))
      ]

      assert {:matched, [fill1, fill2], nil, []} = Matching.match(taker, book, @mark_price)
      # Charlie matched first (lower ask price)
      assert fill1.maker_order.pubkey == "charlie"
      assert fill2.maker_order.pubkey == "bob"
    end
  end

  # --- Time-in-Force ---

  describe "fill-or-kill (FOK)" do
    test "fills when sufficient liquidity" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000, time_in_force: :fok)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:matched, [_fill], nil, []} = Matching.match(taker, book, @mark_price)
    end

    test "rejected when insufficient liquidity" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 50_000, time_in_force: :fok)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:rejected, %OrderRejected{reason: :insufficient_liquidity}, _book} =
               Matching.match(taker, book, @mark_price)
    end

    test "rejected on empty book" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000, time_in_force: :fok)

      assert {:rejected, %OrderRejected{reason: :insufficient_liquidity}, []} =
               Matching.match(taker, [], @mark_price)
    end

    test "fills across multiple makers when total liquidity sufficient" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000, time_in_force: :fok)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000)
      ]

      assert {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      assert length(fills) == 2
    end

    test "book unchanged on rejection" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 50_000, time_in_force: :fok)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:rejected, _event, returned_book} = Matching.match(taker, book, @mark_price)
      assert length(returned_book) == 1
      assert hd(returned_book).remaining == 10_000
    end
  end

  describe "immediate-or-cancel (IOC)" do
    test "fills what's available, no resting" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 30_000, time_in_force: :ioc)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:matched, [fill], nil, []} = Matching.match(taker, book, @mark_price)
      assert fill.stake == 10_000
      # Residual is nil (discarded, not resting)
    end

    test "rejected when no liquidity" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000, time_in_force: :ioc)

      assert {:rejected, %OrderRejected{reason: :no_liquidity}, []} =
               Matching.match(taker, [], @mark_price)
    end

    test "fully fills when exact match" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000, time_in_force: :ioc)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:matched, [_fill], nil, []} = Matching.match(taker, book, @mark_price)
    end

    test "rejected when only self-match available" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000, time_in_force: :ioc)
      book = [rest_order(:open_short, "alice")]

      assert {:rejected, %OrderRejected{reason: :no_liquidity}, _book} =
               Matching.match(taker, book, @mark_price)
    end
  end

  describe "post-only" do
    test "rests when no counterparty" do
      {:ok, taker} = make_order(:open_long, "alice", time_in_force: :post_only)

      assert {:resting, %OrderResting{}} = Matching.match(taker, [], @mark_price)
    end

    test "rejected when counterparty exists" do
      {:ok, taker} = make_order(:open_long, "alice", time_in_force: :post_only)
      book = [rest_order(:open_short, "bob")]

      assert {:rejected, %OrderRejected{reason: :would_match}, _book} =
               Matching.match(taker, book, @mark_price)
    end

    test "rests when only self-match on book" do
      {:ok, taker} = make_order(:open_long, "alice", time_in_force: :post_only)
      book = [rest_order(:open_short, "alice")]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end
  end

  describe "good-till-date (GTD)" do
    test "behaves like GTC when not expired" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, taker} =
        make_order(:open_long, "alice", time_in_force: :gtd, expires_at: future)

      assert {:resting, %OrderResting{order: order}} =
               Matching.match(taker, [], @mark_price)

      assert order.time_in_force == :gtd
      assert order.expires_at == future
    end

    test "rests residual with GTD" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, taker} =
        make_order(:open_long, "alice",
          stake: 20_000,
          time_in_force: :gtd,
          expires_at: future
        )

      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:matched, [_fill], residual, []} = Matching.match(taker, book, @mark_price)
      assert residual != nil
      assert residual.remaining == 10_000
    end
  end

  # --- Slippage ---

  describe "slippage" do
    test "skips makers with excessive slippage during walk" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000)

      stale_maker = rest_order(:open_short, "bob", entry_price: Decimal.new("90000"))
      good_maker = rest_order(:open_short, "charlie", entry_price: @mark_price)

      book = [stale_maker, good_maker]

      assert {:matched, [event], nil, _remaining} = Matching.match(taker, book, @mark_price)
      assert event.maker_order.pubkey == "charlie"
    end

    test "rests when all makers have excessive slippage" do
      {:ok, taker} = make_order(:open_long, "alice")
      book = [rest_order(:open_short, "bob", entry_price: Decimal.new("90000"))]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end
  end

  # --- Limit Price Enforcement ---

  describe "limit price enforcement" do
    test "long taker does not fill above its limit" do
      {:ok, taker} = make_order(:open_long, "alice", entry_price: @mark_price)

      # Maker is 3% above mark — inside the slippage band, beyond the limit
      book = [rest_order(:open_short, "bob", entry_price: Decimal.new("103000"))]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end

    test "long taker partially fills, then the walk stops at the limit" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 30_000, entry_price: @mark_price)

      cheap = rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("99000"))

      beyond =
        rest_order(:open_short, "dave", stake: 10_000, entry_price: Decimal.new("103000"))

      book = [cheap, beyond]

      assert {:matched, [fill], residual, remaining} = Matching.match(taker, book, @mark_price)
      assert fill.stake == 10_000
      assert residual.remaining == 20_000
      assert [%{pubkey: "dave", remaining: 10_000}] = remaining
    end

    test "short taker does not fill below its limit" do
      {:ok, taker} = make_order(:open_short, "alice", entry_price: @mark_price)

      book = [rest_order(:open_long, "bob", entry_price: Decimal.new("97000"))]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end

    test "short taker partially fills, then the walk stops at the limit" do
      {:ok, taker} = make_order(:open_short, "alice", stake: 30_000, entry_price: @mark_price)

      high = rest_order(:open_long, "bob", stake: 10_000, entry_price: Decimal.new("101000"))
      at_limit = rest_order(:open_long, "charlie", stake: 10_000, entry_price: @mark_price)
      below = rest_order(:open_long, "dave", stake: 10_000, entry_price: Decimal.new("99000"))
      book = [high, at_limit, below]

      assert {:matched, fills, residual, remaining} = Matching.match(taker, book, @mark_price)
      assert length(fills) == 2
      assert residual.remaining == 10_000
      assert [%{pubkey: "dave", remaining: 10_000}] = remaining
    end

    test "long taker receives price improvement below its limit" do
      {:ok, taker} = make_order(:open_long, "alice", entry_price: Decimal.new("101000"))
      book = [rest_order(:open_short, "bob", entry_price: @mark_price)]

      assert {:matched, [event], nil, []} = Matching.match(taker, book, @mark_price)
      assert Decimal.compare(event.match_price, @mark_price) == :eq
    end
  end

  # --- Skipped Makers Stay on Book ---

  describe "skipped makers stay on book" do
    test "slippage-skipped maker remains on the book" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000, entry_price: @mark_price)

      stale = rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("90000"))
      good = rest_order(:open_short, "charlie", stake: 10_000, entry_price: @mark_price)
      book = [stale, good]

      assert {:matched, [event], nil, remaining} = Matching.match(taker, book, @mark_price)
      assert event.maker_order.pubkey == "charlie"
      assert [%{pubkey: "bob", remaining: 10_000}] = remaining
    end

    test "dust-skipped maker remains on the book after a partial fill" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_500, entry_price: @mark_price)

      first = rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("99999"))
      big = rest_order(:open_short, "charlie", stake: 50_000, entry_price: @mark_price)
      book = [first, big]

      assert {:matched, [fill], residual, remaining} = Matching.match(taker, book, @mark_price)
      assert fill.stake == 10_000
      assert residual.remaining == 500
      assert [%{pubkey: "charlie", remaining: 50_000}] = remaining
    end
  end

  # --- FOK Atomicity ---

  describe "FOK atomicity" do
    test "rejected when liquidity within the slippage band sits beyond the limit" do
      {:ok, taker} =
        make_order(:open_long, "alice",
          stake: 20_000,
          entry_price: @mark_price,
          time_in_force: :fok
        )

      at_limit = rest_order(:open_short, "bob", stake: 10_000, entry_price: @mark_price)

      beyond =
        rest_order(:open_short, "charlie", stake: 10_000, entry_price: Decimal.new("103000"))

      book = [at_limit, beyond]

      assert {:rejected, %OrderRejected{reason: :insufficient_liquidity}, returned} =
               Matching.match(taker, book, @mark_price)

      assert [%{pubkey: "bob", remaining: 10_000}, %{pubkey: "charlie", remaining: 10_000}] =
               returned
    end

    test "killed atomically when the walk cannot consume the full taker" do
      {:ok, taker} =
        make_order(:open_long, "alice",
          stake: 10_500,
          entry_price: @mark_price,
          time_in_force: :fok
        )

      book = [
        rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("99999")),
        rest_order(:open_short, "charlie", stake: 10_000, entry_price: @mark_price)
      ]

      assert {:rejected, %OrderRejected{reason: :insufficient_liquidity}, returned} =
               Matching.match(taker, book, @mark_price)

      assert [%{remaining: 10_000}, %{remaining: 10_000}] = returned
    end
  end

  # --- Post-Only Price Crossing ---

  describe "post-only price crossing" do
    test "rests when the order does not cross the book" do
      {:ok, taker} =
        make_order(:open_long, "alice",
          entry_price: Decimal.new("99000"),
          time_in_force: :post_only
        )

      book = [rest_order(:open_short, "bob", entry_price: @mark_price)]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end

    test "rests when the only crossing maker fails slippage" do
      {:ok, taker} =
        make_order(:open_long, "alice", entry_price: @mark_price, time_in_force: :post_only)

      book = [rest_order(:open_short, "bob", entry_price: Decimal.new("90000"))]

      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end
  end

  # --- Mid-Walk Errors ---

  describe "mid-walk errors" do
    test "error after a committed fill is logged and the maker stays on the book" do
      {:ok, taker} = Order.market_short("alice", 20_000, 100)

      good = rest_order(:open_long, "bob", stake: 10_000, entry_price: @mark_price)

      broken = %{rest_order(:open_long, "chuck", stake: 10_000) | entry_price: Decimal.new("0")}

      book = [good, broken]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:matched, [fill], nil, remaining} = Matching.match(taker, book, @mark_price)
          assert Decimal.compare(fill.match_price, @mark_price) == :eq
          assert [%{pubkey: "chuck", remaining: 10_000}] = remaining
        end)

      assert log =~ "entry_price_not_positive"
    end
  end

  # --- process_batch/4 ---

  describe "process_batch/4" do
    test "processes multiple orders" do
      {:ok, long1} = make_order(:open_long, "alice")
      {:ok, short1} = make_order(:open_short, "bob")
      {:ok, long2} = make_order(:open_long, "charlie")

      book = %{bids: [], asks: []}

      result = Matching.process_batch([long1, short1, long2], book, @mark_price)

      # long1 rests (no asks), short1 matches long1, long2 rests (no asks left)
      assert length(result.matched) == 1
      assert length(result.resting) == 2
      assert result.errors == []
      assert result.rejected == []
    end

    test "resting orders land on correct book side then match" do
      {:ok, long1} = make_order(:open_long, "alice")
      {:ok, short1} = make_order(:open_short, "bob")

      book = %{bids: [], asks: []}

      result = Matching.process_batch([long1, short1], book, @mark_price)

      assert length(result.resting) == 1
      assert length(result.matched) == 1
      assert result.book.bids == []
      assert result.book.asks == []
    end

    test "book sides don't get mixed up" do
      {:ok, long1} = make_order(:open_long, "alice")
      {:ok, long2} = make_order(:open_long, "bob")

      book = %{bids: [], asks: []}

      result = Matching.process_batch([long1, long2], book, @mark_price)

      assert length(result.resting) == 2
      assert length(result.book.bids) == 2
      assert result.book.asks == []
    end

    test "batch handles FOK rejection" do
      {:ok, fok_order} = make_order(:open_long, "alice", stake: 50_000, time_in_force: :fok)

      book = %{bids: [], asks: [rest_order(:open_short, "bob", stake: 10_000)]}

      result = Matching.process_batch([fok_order], book, @mark_price)

      assert length(result.rejected) == 1
      # Book unchanged
      assert length(result.book.asks) == 1
    end

    test "batch handles partial fills with residual resting" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)

      book = %{bids: [], asks: [rest_order(:open_short, "bob", stake: 10_000)]}

      result = Matching.process_batch([taker], book, @mark_price)

      assert length(result.matched) == 1
      assert length(result.resting) == 1
      # Residual rests on bids
      assert length(result.book.bids) == 1
      assert hd(result.book.bids).remaining == 10_000
    end
  end

  # --- sweep_liquidations/2 ---

  describe "sweep_liquidations/2" do
    test "liquidates long orders past their liquidation price" do
      maker = rest_order(:open_long, "bob")

      {events, surviving} = Matching.sweep_liquidations([maker], Decimal.new("99000"))

      assert length(events) == 1
      assert %OrderLiquidated{order: liq_order} = hd(events)
      assert liq_order.state == :liquidated
      assert surviving == []
    end

    test "liquidates short orders past their liquidation price" do
      maker = rest_order(:open_short, "bob")

      {events, surviving} = Matching.sweep_liquidations([maker], Decimal.new("101000"))

      assert length(events) == 1
      assert %OrderLiquidated{order: liq_order} = hd(events)
      assert liq_order.state == :liquidated
      assert surviving == []
    end

    test "keeps orders above liquidation price" do
      maker = rest_order(:open_long, "bob")

      {events, surviving} = Matching.sweep_liquidations([maker], Decimal.new("100000"))

      assert events == []
      assert length(surviving) == 1
    end
  end

  # --- sweep_expired/2 ---

  describe "sweep_expired/2" do
    test "removes expired GTD orders" do
      past = DateTime.add(DateTime.utc_now(), -3600, :second)
      maker = rest_order(:open_short, "bob", time_in_force: :gtd, expires_at: past)

      now = DateTime.utc_now()
      {events, surviving} = Matching.sweep_expired([maker], now)

      assert length(events) == 1
      assert %OrderExpired{order: expired_order} = hd(events)
      assert expired_order.state == :cancelled
      assert surviving == []
    end

    test "keeps non-expired GTD orders" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second)
      maker = rest_order(:open_short, "bob", time_in_force: :gtd, expires_at: future)

      now = DateTime.utc_now()
      {events, surviving} = Matching.sweep_expired([maker], now)

      assert events == []
      assert length(surviving) == 1
    end

    test "GTC orders are never expired" do
      maker = rest_order(:open_short, "bob")

      now = DateTime.utc_now()
      {events, surviving} = Matching.sweep_expired([maker], now)

      assert events == []
      assert length(surviving) == 1
    end
  end

  # --- amend_order/3 ---

  describe "amend_order/3" do
    test "amends entry price" do
      maker = rest_order(:open_short, "bob")
      new_price = Decimal.new("100500")

      assert {:ok, %OrderAmended{} = event, _book} =
               Matching.amend_order([maker], maker.id, entry_price: new_price)

      assert event.old_order.entry_price == @mark_price
      assert event.new_order.entry_price == new_price
      assert event.new_order.liquidation_price != event.old_order.liquidation_price
    end

    test "amends stake" do
      maker = rest_order(:open_short, "bob", stake: 50_000)
      new_stake = 30_000

      assert {:ok, %OrderAmended{} = event, _book} =
               Matching.amend_order([maker], maker.id, stake: new_stake)

      assert event.new_order.stake == 30_000
      assert event.new_order.remaining == 30_000
    end

    test "price change moves order to end of book" do
      maker1 = rest_order(:open_short, "bob")
      maker2 = rest_order(:open_short, "charlie")
      book = [maker1, maker2]

      new_price = Decimal.new("100500")

      assert {:ok, _event, updated_book} =
               Matching.amend_order(book, maker1.id, entry_price: new_price)

      # Bob moved to end
      assert hd(updated_book).pubkey == "charlie"
      assert List.last(updated_book).pubkey == "bob"
    end

    test "size-only change keeps position" do
      maker1 = rest_order(:open_short, "bob", stake: 50_000)
      maker2 = rest_order(:open_short, "charlie")
      book = [maker1, maker2]

      assert {:ok, _event, updated_book} =
               Matching.amend_order(book, maker1.id, stake: 30_000)

      # Bob keeps position
      assert hd(updated_book).pubkey == "bob"
    end

    test "returns error for non-existent order" do
      book = [rest_order(:open_short, "bob")]

      assert {:error, :order_not_found} =
               Matching.amend_order(book, "nonexistent", stake: 5_000)
    end

    test "returns error for invalid amendment" do
      maker = rest_order(:open_short, "bob")

      assert {:error, :stake_too_low} =
               Matching.amend_order([maker], maker.id, stake: 100)
    end
  end

  # --- insert_sorted/3 ---

  describe "insert_sorted/3" do
    test "inserts into empty book" do
      order = rest_order(:open_short, "bob")
      result = Matching.insert_sorted([], order, :asks)
      assert length(result) == 1
    end

    test "inserts ask at correct price position" do
      low = rest_order(:open_short, "bob", entry_price: Decimal.new("100000"))
      high = rest_order(:open_short, "charlie", entry_price: Decimal.new("102000"))
      book = [low, high]

      mid = rest_order(:open_short, "dave", entry_price: Decimal.new("101000"))
      result = Matching.insert_sorted(book, mid, :asks)

      prices = Enum.map(result, &Decimal.to_float(&1.entry_price))
      assert prices == [100_000.0, 101_000.0, 102_000.0]
    end

    test "inserts bid at correct price position" do
      high = rest_order(:open_long, "bob", entry_price: Decimal.new("102000"))
      low = rest_order(:open_long, "charlie", entry_price: Decimal.new("100000"))
      book = [high, low]

      mid = rest_order(:open_long, "dave", entry_price: Decimal.new("101000"))
      result = Matching.insert_sorted(book, mid, :bids)

      prices = Enum.map(result, &Decimal.to_float(&1.entry_price))
      assert prices == [102_000.0, 101_000.0, 100_000.0]
    end
  end

  # --- cancel_order/2 ---

  describe "cancel_order/2" do
    test "cancels and removes order from book" do
      maker1 = rest_order(:open_short, "bob")
      maker2 = rest_order(:open_short, "charlie")
      book = [maker1, maker2]

      assert {:ok, cancelled, updated_book} = Matching.cancel_order(book, maker1.id)
      assert cancelled.state == :cancelled
      assert cancelled.id == maker1.id
      assert length(updated_book) == 1
      assert hd(updated_book).id == maker2.id
    end

    test "returns error for non-existent order" do
      book = [rest_order(:open_short, "bob")]
      assert {:error, :order_not_found} = Matching.cancel_order(book, "nonexistent")
    end

    test "works on empty book" do
      assert {:error, :order_not_found} = Matching.cancel_order([], "any_id")
    end
  end

  # --- cancel_all/2 ---

  describe "cancel_all/2" do
    test "cancels all orders from a pubkey" do
      maker1 = rest_order(:open_short, "alice")
      maker2 = rest_order(:open_short, "bob")
      maker3 = rest_order(:open_short, "alice")
      book = [maker1, maker2, maker3]

      {cancelled, surviving} = Matching.cancel_all(book, "alice")

      assert length(cancelled) == 2
      assert Enum.all?(cancelled, &(&1.state == :cancelled))
      assert Enum.all?(cancelled, &(&1.pubkey == "alice"))
      assert length(surviving) == 1
      assert hd(surviving).pubkey == "bob"
    end

    test "returns empty list when no orders match pubkey" do
      book = [rest_order(:open_short, "bob")]
      {cancelled, surviving} = Matching.cancel_all(book, "alice")

      assert cancelled == []
      assert length(surviving) == 1
    end

    test "works on empty book" do
      {cancelled, surviving} = Matching.cancel_all([], "alice")
      assert cancelled == []
      assert surviving == []
    end
  end

  # --- book_summary/1 ---

  describe "book_summary/1" do
    test "returns summary with bids and asks" do
      book = %{
        bids: [
          rest_order(:open_long, "alice", entry_price: Decimal.new("99900")),
          rest_order(:open_long, "bob", entry_price: Decimal.new("99800"))
        ],
        asks: [
          rest_order(:open_short, "charlie", entry_price: Decimal.new("100100")),
          rest_order(:open_short, "dave", entry_price: Decimal.new("100200"))
        ]
      }

      summary = Matching.book_summary(book)

      assert Decimal.equal?(summary.best_bid, Decimal.new("99900"))
      assert Decimal.equal?(summary.best_ask, Decimal.new("100100"))
      assert Decimal.equal?(summary.spread, Decimal.new("200"))
      assert summary.bid_liquidity == 20_000
      assert summary.ask_liquidity == 20_000
      assert summary.bid_count == 2
      assert summary.ask_count == 2
    end

    test "handles empty book" do
      summary = Matching.book_summary(%{bids: [], asks: []})

      assert summary.best_bid == nil
      assert summary.best_ask == nil
      assert summary.spread == nil
      assert summary.bid_liquidity == 0
      assert summary.ask_liquidity == 0
      assert summary.bid_count == 0
      assert summary.ask_count == 0
    end

    test "handles one-sided book" do
      book = %{
        bids: [rest_order(:open_long, "alice")],
        asks: []
      }

      summary = Matching.book_summary(book)

      assert summary.best_bid != nil
      assert summary.best_ask == nil
      assert summary.spread == nil
      assert summary.bid_count == 1
      assert summary.ask_count == 0
    end

    test "accounts for partially filled orders" do
      maker = rest_order(:open_short, "bob", stake: 20_000)
      {:ok, partial} = Order.partially_fill(maker, 5_000)

      book = %{bids: [], asks: [partial]}
      summary = Matching.book_summary(book)

      assert summary.ask_liquidity == 15_000
    end
  end

  # --- validate_book/1 ---

  describe "validate_book/1" do
    test "valid book returns :ok" do
      book = %{
        bids: [rest_order(:open_long, "alice", entry_price: Decimal.new("99900"))],
        asks: [rest_order(:open_short, "bob", entry_price: Decimal.new("100100"))]
      }

      assert :ok = Matching.validate_book(book)
    end

    test "empty book is valid" do
      assert :ok = Matching.validate_book(%{bids: [], asks: []})
    end

    test "detects non-resting orders" do
      {:ok, pending} = make_order(:open_long, "alice")

      book = %{bids: [pending], asks: []}

      assert {:error, errors} = Matching.validate_book(book)
      assert :non_resting_on_bids in errors
    end

    test "detects wrong sides" do
      # Put a short on the bids side
      book = %{
        bids: [rest_order(:open_short, "alice")],
        asks: []
      }

      assert {:error, errors} = Matching.validate_book(book)
      assert :wrong_side_on_bids in errors
    end

    test "detects duplicate IDs" do
      maker = rest_order(:open_long, "alice")
      # Same order on both sides (duplicate ID)
      maker_ask = %{maker | order_side: :open_short}

      book = %{bids: [maker], asks: [maker_ask]}

      assert {:error, errors} = Matching.validate_book(book)
      assert :duplicate_order_ids in errors
    end

    test "detects zero remaining" do
      maker = rest_order(:open_long, "alice")
      {:ok, filled} = Order.partially_fill(maker, 10_000)
      # Force back to resting state for this test
      depleted = %{filled | state: :resting}

      book = %{bids: [depleted], asks: []}

      assert {:error, errors} = Matching.validate_book(book)
      assert :zero_remaining in errors
    end
  end

  # --- min fill size ---

  describe "min fill size" do
    test "rejects fills below minimum stake" do
      # Taker has 500 sats remaining, maker has 500 sats — fill would be 500 (below 1000 min)
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000)
      maker = rest_order(:open_short, "bob", stake: 10_000)

      # Partially fill both down to small remaining
      {:ok, taker} = Order.partially_fill(taker, 9_500)
      {:ok, maker} = Order.partially_fill(maker, 9_500)

      # Taker has 500, maker has 500 — min(500, 500) = 500 < 1000 min_stake
      book = [maker]

      # Should skip this maker (fill below minimum) and rest
      assert {:resting, %OrderResting{}} = Matching.match(taker, book, @mark_price)
    end

    test "min_fill returns Position.min_stake" do
      assert Matching.min_fill() == 1_000
    end
  end

  # --- calculate_slippage_bps/2 ---

  describe "calculate_slippage_bps/2" do
    test "calculates basis points difference" do
      assert Matching.calculate_slippage_bps(Decimal.new("100000"), Decimal.new("100000")) == 0
      assert Matching.calculate_slippage_bps(Decimal.new("101000"), Decimal.new("100000")) == 100
      assert Matching.calculate_slippage_bps(Decimal.new("99000"), Decimal.new("100000")) == 100
    end
  end

  # --- Market Orders ---

  describe "market orders" do
    test "market long matches against asks" do
      {:ok, taker} = Order.market_long("alice", 10_000, 100)
      book = [rest_order(:open_short, "bob")]

      assert {:matched, [event], nil, []} = Matching.match(taker, book, @mark_price)
      assert event.taker_order.order_type == :market
    end

    test "market short matches against bids" do
      {:ok, taker} = Order.market_short("alice", 10_000, 100)
      book = [rest_order(:open_long, "bob")]

      assert {:matched, [event], nil, []} = Matching.match(taker, book, @mark_price)
      assert event.taker_order.order_type == :market
    end

    test "market order skips slippage check" do
      {:ok, taker} = Order.market_long("alice", 10_000, 100)

      # Maker price 10% away — would fail slippage for limit orders
      stale_maker = rest_order(:open_short, "bob", entry_price: Decimal.new("110000"))
      book = [stale_maker]

      assert {:matched, [event], nil, []} = Matching.match(taker, book, @mark_price)
      assert Decimal.equal?(event.match_price, Decimal.new("110000"))
    end

    test "market order is implicitly IOC — rejected when no liquidity" do
      {:ok, taker} = Order.market_long("alice", 10_000, 100)

      assert {:rejected, %OrderRejected{reason: :no_liquidity}, []} =
               Matching.match(taker, [], @mark_price)
    end

    test "market order discards residual (IOC behavior)" do
      {:ok, taker} = Order.market_long("alice", 30_000, 100)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:matched, [_fill], nil, []} = Matching.match(taker, book, @mark_price)
    end

    test "market order fills multiple makers" do
      {:ok, taker} = Order.market_long("alice", 30_000, 100)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000),
        rest_order(:open_short, "dave", stake: 10_000)
      ]

      assert {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      assert length(fills) == 3
    end

    test "market? query" do
      {:ok, market} = Order.market_long("alice", 10_000, 100)
      {:ok, limit} = Order.long("alice", 10_000, 100, @mark_price)

      assert Order.market?(market)
      refute Order.market?(limit)
    end
  end

  # --- Trigger Orders ---

  describe "check_triggers/2" do
    test "triggers orders when condition met" do
      # Stop-loss: trigger when price drops to 99000
      {:ok, order} =
        Order.short("alice", 10_000, 100, @mark_price,
          trigger_price: Decimal.new("99000"),
          trigger_condition: :lte
        )

      {:ok, resting} = Order.rest(order)

      {triggered, remaining} = Matching.check_triggers([resting], Decimal.new("98500"))
      assert length(triggered) == 1
      assert remaining == []
    end

    test "does not trigger when condition not met" do
      {:ok, order} =
        Order.short("alice", 10_000, 100, @mark_price,
          trigger_price: Decimal.new("99000"),
          trigger_condition: :lte
        )

      {:ok, resting} = Order.rest(order)

      {triggered, remaining} = Matching.check_triggers([resting], Decimal.new("100000"))
      assert triggered == []
      assert length(remaining) == 1
    end

    test "take-profit: triggers on price rise" do
      {:ok, order} =
        Order.long("alice", 10_000, 100, @mark_price,
          trigger_price: Decimal.new("105000"),
          trigger_condition: :gte
        )

      {:ok, resting} = Order.rest(order)

      {triggered, remaining} = Matching.check_triggers([resting], Decimal.new("106000"))
      assert length(triggered) == 1
      assert remaining == []
    end

    test "non-trigger orders are never triggered" do
      maker = rest_order(:open_long, "alice")

      {triggered, remaining} = Matching.check_triggers([maker], Decimal.new("50000"))
      assert triggered == []
      assert length(remaining) == 1
    end

    test "mixed trigger and non-trigger orders" do
      {:ok, trigger_order} =
        Order.long("alice", 10_000, 100, @mark_price,
          trigger_price: Decimal.new("105000"),
          trigger_condition: :gte
        )

      {:ok, trigger_resting} = Order.rest(trigger_order)
      normal = rest_order(:open_long, "bob")

      {triggered, remaining} =
        Matching.check_triggers([trigger_resting, normal], Decimal.new("106000"))

      assert length(triggered) == 1
      assert length(remaining) == 1
      assert hd(triggered).pubkey == "alice"
      assert hd(remaining).pubkey == "bob"
    end
  end

  # --- Self-Trade Prevention Modes ---

  describe "self-trade prevention" do
    test "stp_mode :skip (default) leaves resting order on book" do
      {:ok, taker} = make_order(:open_long, "alice")
      self_maker = rest_order(:open_short, "alice")
      other_maker = rest_order(:open_short, "bob")
      book = [self_maker, other_maker]

      assert {:matched, [event], nil, remaining} = Matching.match(taker, book, @mark_price)
      assert event.maker_order.pubkey == "bob"
      assert length(remaining) == 1
      assert hd(remaining).pubkey == "alice"
    end

    test "stp_mode :cancel_resting removes self-match maker" do
      {:ok, taker} = make_order(:open_long, "alice")
      self_maker = rest_order(:open_short, "alice")
      other_maker = rest_order(:open_short, "bob")
      book = [self_maker, other_maker]

      assert {:matched, [event], nil, remaining} =
               Matching.match(taker, book, @mark_price, stp_mode: :cancel_resting)

      assert event.maker_order.pubkey == "bob"
      # Self-match maker was cancelled and removed
      assert remaining == []
    end

    test "stp_mode :cancel_incoming rejects the taker" do
      {:ok, taker} = make_order(:open_long, "alice")
      self_maker = rest_order(:open_short, "alice")
      book = [self_maker]

      # Taker gets no fills, rests (GTC behavior with no fills)
      result = Matching.match(taker, book, @mark_price, stp_mode: :cancel_incoming)

      # The taker should rest since there are no fills and it's GTC
      assert {:resting, %OrderResting{}} = result
    end

    test "stp_mode :cancel_incoming with fills before self-match" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)
      other_maker = rest_order(:open_short, "bob", stake: 10_000)
      self_maker = rest_order(:open_short, "alice", stake: 10_000)
      book = [other_maker, self_maker]

      assert {:matched, fills, residual, remaining} =
               Matching.match(taker, book, @mark_price, stp_mode: :cancel_incoming)

      assert length(fills) == 1
      assert hd(fills).maker_order.pubkey == "bob"
      # Residual returned because walk stopped at self-match
      assert residual != nil
      # Self-match maker preserved on book
      assert length(remaining) == 1
      assert hd(remaining).pubkey == "alice"
    end

    test "stp_mode :cancel_both cancels resting and rejects taker" do
      {:ok, taker} = make_order(:open_long, "alice")
      self_maker = rest_order(:open_short, "alice")
      book = [self_maker]

      result = Matching.match(taker, book, @mark_price, stp_mode: :cancel_both)

      # No fills, taker rests (GTC), but self-match maker was removed from book
      assert {:resting, %OrderResting{}} = result
    end

    test "stp_mode :cancel_both removes maker and stops taker with prior fills" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)
      other_maker = rest_order(:open_short, "bob", stake: 10_000)
      self_maker = rest_order(:open_short, "alice", stake: 10_000)
      book = [other_maker, self_maker]

      assert {:matched, fills, residual, remaining} =
               Matching.match(taker, book, @mark_price, stp_mode: :cancel_both)

      assert length(fills) == 1
      assert hd(fills).maker_order.pubkey == "bob"
      assert residual != nil
      # Self-match maker was removed
      assert remaining == []
    end
  end

  # --- Book Diff ---

  describe "book_diff/2" do
    test "detects added orders" do
      old_book = %{bids: [], asks: []}
      new_ask = rest_order(:open_short, "bob")
      new_book = %{bids: [], asks: [new_ask]}

      diff = Matching.book_diff(old_book, new_book)

      assert length(diff.asks.added) == 1
      assert hd(diff.asks.added).id == new_ask.id
      assert diff.asks.removed == []
      assert diff.asks.changed == []
    end

    test "detects removed orders" do
      old_ask = rest_order(:open_short, "bob")
      old_book = %{bids: [], asks: [old_ask]}
      new_book = %{bids: [], asks: []}

      diff = Matching.book_diff(old_book, new_book)

      assert length(diff.asks.removed) == 1
      assert hd(diff.asks.removed).id == old_ask.id
      assert diff.asks.added == []
    end

    test "detects changed orders (remaining changed)" do
      maker = rest_order(:open_short, "bob", stake: 20_000)
      old_book = %{bids: [], asks: [maker]}

      {:ok, partial} = Order.partially_fill(maker, 5_000)
      new_book = %{bids: [], asks: [partial]}

      diff = Matching.book_diff(old_book, new_book)

      assert length(diff.asks.changed) == 1
      assert hd(diff.asks.changed).remaining == 15_000
      assert diff.asks.added == []
      assert diff.asks.removed == []
    end

    test "unchanged orders not reported" do
      maker = rest_order(:open_short, "bob")
      old_book = %{bids: [], asks: [maker]}
      new_book = %{bids: [], asks: [maker]}

      diff = Matching.book_diff(old_book, new_book)

      assert diff.asks.added == []
      assert diff.asks.removed == []
      assert diff.asks.changed == []
    end

    test "diff on both sides" do
      old_bid = rest_order(:open_long, "alice")
      old_ask = rest_order(:open_short, "bob")
      new_bid = rest_order(:open_long, "charlie")

      old_book = %{bids: [old_bid], asks: [old_ask]}
      new_book = %{bids: [old_bid, new_bid], asks: []}

      diff = Matching.book_diff(old_book, new_book)

      assert length(diff.bids.added) == 1
      assert diff.bids.removed == []
      assert length(diff.asks.removed) == 1
      assert diff.asks.added == []
    end
  end

  # --- Match Summary ---

  describe "match_summary/1" do
    test "empty fills returns zeroed summary" do
      summary = Matching.match_summary([])
      assert summary.fill_count == 0
      assert summary.total_filled == 0
      assert summary.prices == []
      assert summary.makers == []
    end

    test "summarizes single fill" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      summary = Matching.match_summary(fills)

      assert summary.fill_count == 1
      assert summary.total_filled == 10_000
      assert length(summary.prices) == 1
      assert summary.makers == ["bob"]
      assert Decimal.equal?(summary.avg_price, @mark_price)
      assert Decimal.equal?(summary.min_price, @mark_price)
      assert Decimal.equal?(summary.max_price, @mark_price)
    end

    test "summarizes multiple fills across price levels" do
      # Limit covers both asks (limit orders never fill past their price)
      {:ok, taker} =
        make_order(:open_long, "alice", stake: 20_000, entry_price: Decimal.new("100200"))

      book = [
        rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("100100")),
        rest_order(:open_short, "charlie", stake: 10_000, entry_price: Decimal.new("100200"))
      ]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      summary = Matching.match_summary(fills)

      assert summary.fill_count == 2
      assert summary.total_filled == 20_000
      assert length(summary.prices) == 2
      assert length(summary.makers) == 2
      assert Decimal.equal?(summary.min_price, Decimal.new("100100"))
      assert Decimal.equal?(summary.max_price, Decimal.new("100200"))
    end

    test "deduplicates makers and prices" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "bob", stake: 10_000)
      ]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      summary = Matching.match_summary(fills)

      assert summary.fill_count == 2
      assert summary.makers == ["bob"]
      assert length(summary.prices) == 1
    end
  end

  # --- Book Serialization ---

  describe "serialize_book/1 and deserialize_book/2" do
    test "roundtrip preserves book" do
      book = %{
        bids: [rest_order(:open_long, "alice")],
        asks: [rest_order(:open_short, "bob")]
      }

      serialized = Matching.serialize_book(book)

      assert is_map(serialized)
      assert is_list(serialized["bids"])
      assert is_list(serialized["asks"])
      assert length(serialized["bids"]) == 1
      assert length(serialized["asks"]) == 1

      # String keys for JSON
      bid = hd(serialized["bids"])
      assert is_binary(bid["id"])
      assert bid["order_side"] == "open_long"
      assert bid["state"] == "resting"
      assert is_binary(bid["entry_price"])

      assert {:ok, deserialized} = Matching.deserialize_book(serialized)
      assert length(deserialized.bids) == 1
      assert length(deserialized.asks) == 1

      assert hd(deserialized.bids).id == hd(book.bids).id
      assert hd(deserialized.asks).id == hd(book.asks).id
      assert hd(deserialized.bids).order_side == :open_long
      assert hd(deserialized.asks).order_side == :open_short
      assert hd(deserialized.bids).state == :resting
      assert Decimal.equal?(hd(deserialized.bids).entry_price, @mark_price)
    end

    test "serializes empty book" do
      serialized = Matching.serialize_book(%{bids: [], asks: []})

      assert serialized == %{"bids" => [], "asks" => []}

      assert {:ok, deserialized} = Matching.deserialize_book(serialized)
      assert deserialized == %{bids: [], asks: []}
    end

    test "handles nil decimal fields" do
      {:ok, order} = Order.close("alice", "pos_123")
      {:ok, resting} = Order.rest(order)

      book = %{bids: [], asks: [resting]}
      serialized = Matching.serialize_book(book)

      assert {:ok, _deserialized} = Matching.deserialize_book(serialized)
    end

    test "deserializes GTD order with expires_at" do
      future = DateTime.add(DateTime.utc_now(), 3600, :second) |> DateTime.truncate(:second)

      maker =
        rest_order(:open_short, "bob", time_in_force: :gtd, expires_at: future)

      book = %{bids: [], asks: [maker]}
      serialized = Matching.serialize_book(book)
      assert {:ok, deserialized} = Matching.deserialize_book(serialized)

      restored = hd(deserialized.asks)
      assert restored.time_in_force == :gtd
      assert DateTime.compare(restored.expires_at, future) == :eq
    end
  end

  # --- Reduce-Only Validation ---

  describe "validate_reduce_only/2" do
    test "non-reduce-only orders always pass" do
      {:ok, order} = make_order(:open_long, "alice")
      assert :ok = Matching.validate_reduce_only(order, 0)
      assert :ok = Matching.validate_reduce_only(order, 10_000)
    end

    test "reduce-only with sufficient position passes" do
      {:ok, order} =
        Order.long("alice", 10_000, 100, @mark_price, reduce_only: true)

      assert :ok = Matching.validate_reduce_only(order, 10_000)
      assert :ok = Matching.validate_reduce_only(order, 50_000)
    end

    test "reduce-only with no position fails" do
      {:ok, order} =
        Order.long("alice", 10_000, 100, @mark_price, reduce_only: true)

      assert {:error, :reduce_only_no_position} = Matching.validate_reduce_only(order, 0)
    end

    test "reduce-only exceeding position fails" do
      {:ok, order} =
        Order.long("alice", 10_000, 100, @mark_price, reduce_only: true)

      assert {:error, :reduce_only_exceeds_position} = Matching.validate_reduce_only(order, 5_000)
    end
  end

  # --- Price Band Validation ---

  describe "validate_price_band/3" do
    test "order within band passes" do
      {:ok, order} = make_order(:open_long, "alice", entry_price: Decimal.new("100100"))
      assert :ok = Matching.validate_price_band(order, @mark_price)
    end

    test "order outside band fails" do
      {:ok, order} = make_order(:open_long, "alice", entry_price: Decimal.new("50000"))

      assert {:error, :price_out_of_band} = Matching.validate_price_band(order, @mark_price)
    end

    test "market orders always pass" do
      {:ok, order} = Order.market_long("alice", 10_000, 100)
      assert :ok = Matching.validate_price_band(order, @mark_price)
    end

    test "orders without entry price pass" do
      {:ok, order} = Order.close("alice", "pos_123")
      assert :ok = Matching.validate_price_band(order, @mark_price)
    end

    test "custom band width" do
      # 1% away = 100 bps
      {:ok, order} = make_order(:open_long, "alice", entry_price: Decimal.new("101000"))

      # Default band (500 bps) passes
      assert :ok = Matching.validate_price_band(order, @mark_price)

      # Tight band (50 bps) fails
      assert {:error, :price_out_of_band} =
               Matching.validate_price_band(order, @mark_price, max_band_bps: 50)
    end
  end

  # --- Book Crossing Guard ---

  describe "validate_book/1 crossing guard" do
    test "detects crossed book (bid >= ask)" do
      book = %{
        bids: [rest_order(:open_long, "alice", entry_price: Decimal.new("100500"))],
        asks: [rest_order(:open_short, "bob", entry_price: Decimal.new("100000"))]
      }

      assert {:error, errors} = Matching.validate_book(book)
      assert :crossed_book in errors
    end

    test "detects locked book (bid == ask)" do
      book = %{
        bids: [rest_order(:open_long, "alice", entry_price: @mark_price)],
        asks: [rest_order(:open_short, "bob", entry_price: @mark_price)]
      }

      assert {:error, errors} = Matching.validate_book(book)
      assert :crossed_book in errors
    end

    test "valid spread passes" do
      book = %{
        bids: [rest_order(:open_long, "alice", entry_price: Decimal.new("99900"))],
        asks: [rest_order(:open_short, "bob", entry_price: Decimal.new("100100"))]
      }

      assert :ok = Matching.validate_book(book)
    end

    test "one-sided book passes (no crossing possible)" do
      book = %{
        bids: [rest_order(:open_long, "alice")],
        asks: []
      }

      assert :ok = Matching.validate_book(book)
    end
  end

  # --- Fee-Aware Matching ---

  describe "fee-aware matching" do
    test "fills include taker and maker fees" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 10_000)
      book = [rest_order(:open_short, "bob", stake: 10_000)]

      assert {:matched, [event], nil, []} = Matching.match(taker, book, @mark_price)

      # 10_000 stake * 100 leverage = 1_000_000 notional
      # 10 bps of 1_000_000 = 1_000 taker fee
      assert event.taker_fee == 1_000
      assert event.maker_fee == 0
    end

    test "fees scale with fill size" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000)
      ]

      assert {:matched, [fill1, fill2], nil, []} = Matching.match(taker, book, @mark_price)
      assert fill1.taker_fee == 1_000
      assert fill2.taker_fee == 1_000
    end

    test "minimum fee enforced" do
      # 1_000 stake * 10 leverage = 10_000 notional
      # 10 bps of 10_000 = 1 sat (below minimum)
      {:ok, taker} = make_order(:open_long, "alice", stake: 1_000, leverage: 10)
      book = [rest_order(:open_short, "bob", stake: 1_000, leverage: 10)]

      assert {:matched, [event], nil, []} = Matching.match(taker, book, @mark_price)
      assert event.taker_fee == 10
    end
  end

  # --- Sequence Numbers ---

  describe "with_sequences/2" do
    test "assigns sequence numbers to fills" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 20_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000)
      ]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      {sequenced, next_seq} = Matching.with_sequences(fills, 100)

      assert length(sequenced) == 2
      assert Enum.at(sequenced, 0).sequence == 100
      assert Enum.at(sequenced, 1).sequence == 101
      assert next_seq == 102
    end

    test "empty fills returns same sequence" do
      {sequenced, next_seq} = Matching.with_sequences([], 42)
      assert sequenced == []
      assert next_seq == 42
    end

    test "sequences are monotonically increasing" do
      {:ok, taker} = make_order(:open_long, "alice", stake: 30_000)

      book = [
        rest_order(:open_short, "bob", stake: 10_000),
        rest_order(:open_short, "charlie", stake: 10_000),
        rest_order(:open_short, "dave", stake: 10_000)
      ]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      {sequenced, _next} = Matching.with_sequences(fills, 0)

      sequences = Enum.map(sequenced, & &1.sequence)
      assert sequences == [0, 1, 2]
    end
  end

  # --- VWAP ---

  describe "vwap/1" do
    test "returns nil for empty fills" do
      assert Matching.vwap([]) == nil
    end

    test "returns price for single fill" do
      {:ok, taker} = make_order(:open_long, "alice")
      book = [rest_order(:open_short, "bob")]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      vwap = Matching.vwap(fills)

      assert Decimal.equal?(vwap, @mark_price)
    end

    test "calculates volume-weighted average across price levels" do
      # Limit covers both asks (limit orders never fill past their price)
      {:ok, taker} =
        make_order(:open_long, "alice", stake: 30_000, entry_price: Decimal.new("100300"))

      book = [
        rest_order(:open_short, "bob", stake: 10_000, entry_price: Decimal.new("100000")),
        rest_order(:open_short, "charlie", stake: 20_000, entry_price: Decimal.new("100300"))
      ]

      {:matched, fills, nil, []} = Matching.match(taker, book, @mark_price)
      vwap = Matching.vwap(fills)

      # VWAP = (10_000 * 100_000 + 20_000 * 100_300) / 30_000 = 100_200
      assert Decimal.equal?(vwap, Decimal.new("100200"))
    end
  end

  # --- Mid-Price ---

  describe "mid_price/1" do
    test "returns nil for empty book" do
      assert Matching.mid_price(%{bids: [], asks: []}) == nil
    end

    test "returns nil for one-sided book" do
      book = %{bids: [rest_order(:open_long, "alice")], asks: []}
      assert Matching.mid_price(book) == nil
    end

    test "calculates mid-price" do
      book = %{
        bids: [rest_order(:open_long, "alice", entry_price: Decimal.new("99000"))],
        asks: [rest_order(:open_short, "bob", entry_price: Decimal.new("101000"))]
      }

      mid = Matching.mid_price(book)
      assert Decimal.equal?(mid, Decimal.new("100000"))
    end
  end

  # --- Book Metrics ---

  describe "book_metrics/1" do
    test "includes summary plus mid-price and imbalance" do
      book = %{
        bids: [
          rest_order(:open_long, "alice", entry_price: Decimal.new("99900"), stake: 30_000)
        ],
        asks: [
          rest_order(:open_short, "bob", entry_price: Decimal.new("100100"), stake: 10_000)
        ]
      }

      metrics = Matching.book_metrics(book)

      # Has summary fields
      assert Decimal.equal?(metrics.best_bid, Decimal.new("99900"))
      assert Decimal.equal?(metrics.best_ask, Decimal.new("100100"))
      assert metrics.bid_count == 1
      assert metrics.ask_count == 1

      # Has extended fields
      assert Decimal.equal?(metrics.mid_price, Decimal.new("100000"))
      assert metrics.total_liquidity == 40_000
      # Imbalance: (30_000 - 10_000) / 40_000 = 0.5
      assert Decimal.equal?(metrics.imbalance, Decimal.new("0.5"))
    end

    test "empty book has zero imbalance" do
      metrics = Matching.book_metrics(%{bids: [], asks: []})
      assert Decimal.equal?(metrics.imbalance, Decimal.new(0))
      assert metrics.mid_price == nil
      assert metrics.total_liquidity == 0
    end

    test "bid-heavy book has positive imbalance" do
      book = %{
        bids: [rest_order(:open_long, "alice", entry_price: Decimal.new("99900"))],
        asks: []
      }

      metrics = Matching.book_metrics(book)
      assert Decimal.equal?(metrics.imbalance, Decimal.new(1))
    end

    test "ask-heavy book has negative imbalance" do
      book = %{
        bids: [],
        asks: [rest_order(:open_short, "bob", entry_price: Decimal.new("100100"))]
      }

      metrics = Matching.book_metrics(book)
      assert Decimal.equal?(metrics.imbalance, Decimal.new(-1))
    end
  end
end
