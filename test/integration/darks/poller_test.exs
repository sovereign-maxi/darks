defmodule Darks.PollerTest do
  use ExUnit.Case, async: false

  alias Darks.MockClient
  alias Darks.Poller

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  defp start_poller(overrides \\ []) do
    test_pid = self()

    defaults = [
      lookup_subaddress: fn
        1 -> {:ok, "swap_abc"}
        _ -> :not_found
      end,
      on_deposit: fn payload -> send(test_pid, {:deposit, payload}) end,
      on_confirmation: fn payload -> send(test_pid, {:confirmation, payload}) end,
      on_confirmed: fn payload -> send(test_pid, {:confirmed, payload}) end,
      on_balance: fn payload -> send(test_pid, {:balance, payload}) end,
      on_health: fn payload -> send(test_pid, {:health, payload}) end,
      confirmations: 3,
      # Use long intervals; tests trigger poll cycles manually via send.
      poll_interval_ms: 60_000,
      balance_interval_ms: 60_000,
      health_interval_ms: 60_000,
      name: :"poller_#{:erlang.unique_integer([:positive])}"
    ]

    opts = Keyword.merge(defaults, overrides)
    start_supervised!({Poller, opts})
  end

  # Trigger a poll cycle synchronously by sending :poll and waiting for processing.
  defp trigger_poll(pid) do
    send(pid, :poll)
    # Allow GenServer to process the message.
    _ = :sys.get_state(pid)
  end

  defp trigger_balance(pid) do
    send(pid, :balance)
    _ = :sys.get_state(pid)
  end

  defp trigger_health(pid) do
    send(pid, :health)
    _ = :sys.get_state(pid)
  end

  # --- Deposit Detection ---

  describe "deposit detection" do
    test "detects deposit via on_deposit callback" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_001",
               "address" => "8subaddr_1",
               "amount" => 2_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{ref: "swap_abc", txid: "tx_001", amount: 2_000_000_000_000}}
    end

    test "skips deposits with a non-zero unlock_time" do
      # A poisoned deposit crafted by an attacker: on-chain
      # `unlock_time` pins the output as unspendable until block
      # `unlock_time`. Legitimate wallet-generated deposits always
      # emit `unlock_time = 0`. Pre-fix the poller credited this
      # as spendable — the deposit accrued confirmations, filled a
      # quote, opened a position that traded normally, and at
      # settlement the venue paid winnings from OTHER unlocked
      # outputs while the deposit output was unspendable for years.
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_locked",
               "address" => "8subaddr_1",
               "amount" => 2_000_000_000_000,
               "confirmations" => 5,
               "unlock_time" => 3_000_000,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      refute_receive {:deposit, %{txid: "tx_locked"}}, 50

      # AND the (txid, subaddr_index) tuple is now in seen_txids so
      # a subsequent poll doesn't retry — treating it as processed
      # rather than continually rejecting.
      state = :sys.get_state(pid)
      assert MapSet.member?(state.seen_txids, {"tx_locked", 1})
    end

    test "credits deposits with unlock_time = 0 (default honest case)" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_unlocked",
               "address" => "8subaddr_1",
               "amount" => 2_000_000_000_000,
               "confirmations" => 1,
               "unlock_time" => 0,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{ref: "swap_abc", txid: "tx_unlocked"}}
    end

    test "credits deposits with missing unlock_time field (older wallet-rpc responses)" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_no_field",
               "address" => "8subaddr_1",
               "amount" => 2_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{ref: "swap_abc", txid: "tx_no_field"}}
    end

    test "drops explicitly-outgoing transfers regardless of subaddress" do
      # Pre-fix `get_transfers` under `pending: true` returned entries
      # from BOTH directions; the poller concatenated them without
      # a type filter. An outgoing tx whose minor subaddress index
      # happened to match a live quote would credit a WITHDRAWAL as
      # a deposit. Latent today via the downstream index-0 guard;
      # this test pins the primary filter as a permanent defence.
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [],
           "pending" => [
             %{
               "txid" => "tx_outgoing",
               "type" => "out",
               "address" => "8subaddr_1",
               "amount" => 5_000_000_000_000,
               "confirmations" => 0,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      refute_receive {:deposit, %{txid: "tx_outgoing"}}, 50
    end

    test "one tx paying two subaddresses produces two deposits" do
      # Pre-fix `seen_txids` and `deposits` were both keyed on txid
      # alone, so a single tx paying two subaddresses of the same
      # wallet (wallet-rpc reports one entry per (txid, subaddress)
      # tuple) landed only its FIRST entry — the second silently
      # dropped, funds unattributed to the second live quote.
      # Fix: key on the (txid, subaddress_index) tuple.
      test_pid = self()

      # Two subaddresses mapped to different refs.
      lookup = fn
        1 -> {:ok, "swap_first"}
        2 -> {:ok, "swap_second"}
        _ -> :not_found
      end

      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_split",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             },
             %{
               "txid" => "tx_split",
               "address" => "8subaddr_2",
               "amount" => 2_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 2}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid =
        start_poller(
          lookup_subaddress: lookup,
          on_deposit: fn payload -> send(test_pid, {:deposit, payload}) end
        )

      trigger_poll(pid)

      assert_receive {:deposit, %{ref: "swap_first", txid: "tx_split", amount: 1_000_000_000_000}}
      assert_receive {:deposit, %{ref: "swap_second", txid: "tx_split", amount: 2_000_000_000_000}}
    end

    test "drops pending entries with direction: 'out'" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [],
           "pending" => [
             %{
               "txid" => "tx_pending_out",
               "type" => "pending",
               "direction" => "out",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 0,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      refute_receive {:deposit, %{txid: "tx_pending_out"}}, 50
    end

    test "ignores transfers to unknown subaddresses" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_unknown",
               "address" => "8subaddr_99",
               "amount" => 1_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 99}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      refute_receive {:deposit, _}, 50
    end
  end

  # --- Duplicate Detection ---

  describe "duplicate detection" do
    test "same txid is not reported twice" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_dup",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{txid: "tx_dup"}}

      # Second poll; same txid should not fire again.
      trigger_poll(pid)
      refute_receive {:deposit, %{txid: "tx_dup"}}, 50
    end
  end

  # --- Confirmation Tracking ---

  describe "confirmation tracking" do
    test "tracks confirmation increases" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_conf",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{txid: "tx_conf"}}

      # Update to 2 confirmations
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_conf",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 2,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      trigger_poll(pid)
      assert_receive {:confirmation, %{txid: "tx_conf", confirmations: 2}}
    end
  end

  # --- ConfirmationsReached ---

  describe "confirmations reached" do
    test "fires on_confirmed exactly once when threshold met" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_reach",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 1,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      pid = start_poller(confirmations: 3)
      trigger_poll(pid)

      assert_receive {:deposit, %{txid: "tx_reach"}}

      # Jump to 3 confirmations (meets threshold)
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_reach",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 3,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      trigger_poll(pid)
      assert_receive {:confirmed, %{txid: "tx_reach", confirmations: 3}}

      # More confirmations; should NOT fire again
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_reach",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => 5,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      )

      trigger_poll(pid)
      refute_receive {:confirmed, %{txid: "tx_reach"}}, 50
    end
  end

  # --- Balance Sync ---

  describe "balance sync" do
    test "reports unlocked_balance via on_balance callback" do
      MockClient.set_response(
        :get_balance,
        {:ok, %{balance: 5_000_000_000_000, unlocked_balance: 4_500_000_000_000}}
      )

      pid = start_poller()
      trigger_balance(pid)

      assert_receive {:balance, %{unlocked_balance: 4_500_000_000_000}}
    end

    test "includes previous_balance as nil on first sync" do
      MockClient.set_response(
        :get_balance,
        {:ok, %{balance: 5_000_000_000_000, unlocked_balance: 4_000_000_000_000}}
      )

      pid = start_poller()
      trigger_balance(pid)

      assert_receive {:balance, %{unlocked_balance: 4_000_000_000_000, previous_balance: nil}}
    end

    test "includes previous_balance on subsequent syncs" do
      MockClient.set_response(
        :get_balance,
        {:ok, %{balance: 5_000_000_000_000, unlocked_balance: 4_000_000_000_000}}
      )

      pid = start_poller()
      trigger_balance(pid)

      assert_receive {:balance, %{unlocked_balance: 4_000_000_000_000, previous_balance: nil}}

      # Update balance
      MockClient.set_response(
        :get_balance,
        {:ok, %{balance: 6_000_000_000_000, unlocked_balance: 5_500_000_000_000}}
      )

      trigger_balance(pid)

      assert_receive {:balance,
                      %{unlocked_balance: 5_500_000_000_000, previous_balance: 4_000_000_000_000}}
    end
  end

  # --- Health Check ---

  describe "health check" do
    test "reports healthy status" do
      MockClient.set_response(:get_height, {:ok, 3_100_000})

      pid = start_poller()
      trigger_health(pid)

      assert_receive {:health, %{status: :healthy, block_height: 3_100_000}}
    end

    test "reports unreachable status on error" do
      MockClient.set_response(:get_height, {:error, :connection_refused})

      pid = start_poller()
      trigger_health(pid)

      assert_receive {:health, %{status: :unreachable, reason: :connection_refused}}
    end
  end

  # --- Pending/Pool Transfers ---

  describe "pending and pool transfers" do
    test "detects pending transfers" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [],
           "pending" => [
             %{
               "txid" => "tx_pending_001",
               "address" => "8subaddr_1",
               "amount" => 500_000_000_000,
               "confirmations" => 0,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pool" => []
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{ref: "swap_abc", txid: "tx_pending_001", amount: 500_000_000_000}}
    end

    test "detects pool transfers" do
      MockClient.set_response(
        :get_transfers,
        {:ok,
         %{
           "in" => [],
           "pending" => [],
           "pool" => [
             %{
               "txid" => "tx_pool_001",
               "address" => "8subaddr_1",
               "amount" => 750_000_000_000,
               "confirmations" => 0,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ]
         }}
      )

      pid = start_poller()
      trigger_poll(pid)

      assert_receive {:deposit, %{ref: "swap_abc", txid: "tx_pool_001", amount: 750_000_000_000}}
    end
  end

  # --- Handle Info Catch-all ---

  describe "handle_info catch-all" do
    test "poller ignores unexpected messages" do
      pid = start_poller()

      send(pid, :unexpected_message)
      send(pid, {:random, :tuple})

      # Should still be alive after processing unknown messages.
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
    end
  end

  # --- RPC Failure Resilience ---

  describe "RPC failure resilience" do
    test "poller survives get_transfers failure" do
      MockClient.set_response(:get_transfers, {:error, :timeout})

      pid = start_poller()
      trigger_poll(pid)

      assert Process.alive?(pid)
    end

    test "poller survives get_balance failure" do
      MockClient.set_response(:get_balance, {:error, :timeout})

      pid = start_poller()
      trigger_balance(pid)

      assert Process.alive?(pid)
    end
  end

  # --- Confirmed Deposit Eviction ---

  describe "confirmed deposit eviction" do
    test "evicted deposits are never re-reported from wallet history" do
      # Regression: evict_confirmed used to also prune the deposit's
      # key from seen_txids. get_transfers returns the wallet's FULL
      # incoming history on every poll (no height filter), so the
      # evicted deposit was rediscovered as "new" on the next cycle —
      # on_deposit re-fired immediately and on_confirmed re-fired on
      # the next confirmation increase. Non-idempotent callers were
      # double-credited once per TTL window, and the rediscovered
      # zombie entries grew the deposits map until max_tracked
      # started dropping live deposits.
      transfer = fn confs ->
        {:ok,
         %{
           "in" => [
             %{
               "txid" => "tx_evict",
               "address" => "8subaddr_1",
               "amount" => 1_000_000_000_000,
               "confirmations" => confs,
               "subaddr_index" => %{"major" => 0, "minor" => 1}
             }
           ],
           "pending" => [],
           "pool" => []
         }}
      end

      MockClient.set_response(:get_transfers, transfer.(1))

      pid = start_poller(confirmations: 3)
      trigger_poll(pid)
      assert_receive {:deposit, %{txid: "tx_evict"}}

      MockClient.set_response(:get_transfers, transfer.(3))
      trigger_poll(pid)
      assert_receive {:confirmation, %{txid: "tx_evict", confirmations: 3}}
      assert_receive {:confirmed, %{txid: "tx_evict", confirmations: 3}}

      # Drive the poller well past the 480-cycle confirmed-deposit TTL
      # so the entry is evicted from the deposits map.
      Enum.each(1..490, fn _ -> trigger_poll(pid) end)

      state = :sys.get_state(pid)
      assert state.deposits == %{}
      # The dedup key survives eviction: the transfer is still in
      # wallet history, so without permanent dedup it would be
      # rediscovered as "new" on the very next poll.
      assert MapSet.member?(state.seen_txids, {"tx_evict", 1})

      refute_receive {:deposit, %{txid: "tx_evict"}}, 100

      # A confirmation increase must not re-fire anything either.
      MockClient.set_response(:get_transfers, transfer.(4))
      trigger_poll(pid)
      refute_receive {:confirmation, %{txid: "tx_evict"}}, 100
      refute_receive {:confirmed, %{txid: "tx_evict"}}, 100
    end
  end
end
