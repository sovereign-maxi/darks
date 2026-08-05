defmodule Darks.Poller do
  @moduledoc """
  Periodically polls Monero wallet RPC to detect new deposits, track
  confirmations, sync balance, and check node health.

  Uses callbacks instead of an event bus: the calling application
  provides functions to handle each lifecycle event.

  ## Options

  * `:lookup_subaddress`: `fn subaddr_index -> {:ok, ref} | :not_found end` (required)
  * `:on_deposit`: callback for new deposits (optional)
  * `:on_confirmation`: callback for confirmation updates (optional)
  * `:on_confirmed`: callback when required confirmations reached (optional)
  * `:on_unconfirmed`: callback when a previously-confirmed deposit drops below threshold.
    Only fires for deposits where `on_confirmed` already fired. Always preceded by `on_reorg`.
  * `:on_reorg`: callback for any confirmation count decrease (optional)
  * `:on_balance`: callback for balance changes (optional)
  * `:on_health`: callback for health status changes (optional)
  * `:confirmations`: required confirmations (default: 10)
  * `:poll_interval_ms`: deposit poll interval (default: 15_000)
  * `:balance_interval_ms`: balance sync interval (default: 30_000)
  * `:health_interval_ms`: health check interval (default: 60_000)
  * `:max_tracked`: maximum tracked deposits before eviction (default: 10_000)
  * `:name`: GenServer name (default: `__MODULE__`)
  """

  use GenServer

  require Logger

  @default_confirmations 10
  @default_poll_ms 15_000
  @default_balance_ms 30_000
  @default_health_ms 60_000
  @default_max_tracked 10_000

  # Confirmed deposits are evicted after this many additional poll
  # cycles. Sized to keep the deposit tracked well past the reorg
  # window callers care about — at the default 15s poll interval,
  # 480 cycles = ~2 hours. Reorg depth in Monero drops sharply after
  # 10 confirmations (~20 minutes) but rare deep reorgs beyond that
  # window have been observed; the extra margin lets `handle_reorg`
  # still fire even when the original deposit is long past its
  # confirmation threshold. Under-sizing this was the root of a
  # class of bugs: a deep reorg after eviction produced no
  # `on_reorg` callback at all, so the credited position stood.
  @confirmed_ttl_cycles 480

  # --- Public API ---

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  # --- GenServer Callbacks ---

  @impl GenServer
  def init(opts) do
    lookup = Keyword.fetch!(opts, :lookup_subaddress)
    poll_ms = Keyword.get(opts, :poll_interval_ms, @default_poll_ms)
    balance_ms = Keyword.get(opts, :balance_interval_ms, @default_balance_ms)
    health_ms = Keyword.get(opts, :health_interval_ms, @default_health_ms)
    max_tracked = Keyword.get(opts, :max_tracked, @default_max_tracked)

    schedule(:poll, poll_ms)
    schedule(:balance, balance_ms)
    schedule(:health, health_ms)

    {:ok,
     %{
       lookup_subaddress: lookup,
       on_deposit: Keyword.get(opts, :on_deposit),
       on_confirmation: Keyword.get(opts, :on_confirmation),
       on_confirmed: Keyword.get(opts, :on_confirmed),
       on_unconfirmed: Keyword.get(opts, :on_unconfirmed),
       on_reorg: Keyword.get(opts, :on_reorg),
       on_balance: Keyword.get(opts, :on_balance),
       on_health: Keyword.get(opts, :on_health),
       confirmations: Keyword.get(opts, :confirmations, @default_confirmations),
       max_tracked: max_tracked,
       seen_txids: MapSet.new(),
       deposits: %{},
       last_balance: nil,
       poll_cycle: 0,
       poll_ms: poll_ms,
       balance_ms: balance_ms,
       health_ms: health_ms
     }}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    polled = do_poll(state)
    evicted = evict_confirmed(polled)
    advanced = %{evicted | poll_cycle: evicted.poll_cycle + 1}
    schedule(:poll, advanced.poll_ms)
    {:noreply, advanced}
  end

  @impl GenServer
  def handle_info(:balance, state) do
    state = sync_balance(state)
    schedule(:balance, state.balance_ms)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:health, state) do
    check_health(state)
    schedule(:health, state.health_ms)
    {:noreply, state}
  end

  # Catch-all for unexpected messages.
  @impl GenServer
  def handle_info(_, state) do
    {:noreply, state}
  end

  # --- Deposit Detection ---

  defp do_poll(state) do
    case client().get_transfers(%{in: true, pending: true, pool: true}) do
      {:ok, transfers} ->
        all_transfers = collect_transfers(transfers)
        processed = process_transfers(all_transfers, state)
        check_confirmations(all_transfers, processed)

      {:error, reason} ->
        Logger.warning("Poller: get_transfers failed: #{inspect(reason)}")
        state
    end
  end

  defp collect_transfers(transfers) do
    ins = Map.get(transfers, "in", [])
    pending = Map.get(transfers, "pending", [])
    pool = Map.get(transfers, "pool", [])
    ins ++ pending ++ pool
  end

  defp process_transfers(transfers, state) do
    Enum.reduce(transfers, state, fn transfer, acc ->
      maybe_record_deposit(transfer, acc)
    end)
  end

  defp maybe_record_deposit(transfer, state) do
    subaddr_index = extract_subaddr_index(transfer)
    txid = transfer["txid"]

    cond do
      MapSet.member?(state.seen_txids, txid) ->
        state

      time_locked?(transfer) ->
        # `unlock_time > 0` means the sender pinned an on-chain lock:
        # the output is unspendable until block-height / timestamp
        # `unlock_time` passes. Legitimate wallet-generated deposits
        # always emit `unlock_time = 0` (the default 10-block
        # confirmations rule is enforced separately). A non-zero
        # value is either an attacker crafting a poisoned deposit
        # (accrues confirmations, gets credited, but the underlying
        # output is unspendable for years while the venue pays
        # winnings from OTHER unlocked outputs) or a coinbase reward
        # (`unlock_time = 60` block-based, which we shouldn't
        # normally see because `get_transfers` is called with
        # `in: true` only, not `coinbase: true`). Either way, skip.
        Logger.warning(
          "Poller: skipping time-locked deposit, txid=#{txid}, unlock_time=#{transfer["unlock_time"]}"
        )

        Map.update!(state, :seen_txids, &MapSet.put(&1, txid))

      map_size(state.deposits) >= state.max_tracked ->
        Logger.warning(
          "Poller: max_tracked (#{state.max_tracked}) reached, dropping deposit #{txid}"
        )

        state

      true ->
        case safe_lookup(state.lookup_subaddress, subaddr_index) do
          {:ok, ref} ->
            record_deposit(transfer, txid, ref, state)

          _ ->
            state
        end
    end
  end

  # Wallet-rpc `get_transfers` returns `unlock_time` per transfer.
  # `nil` and `0` are the honest defaults; anything else is a
  # deposit-time lock we cannot credit as spendable collateral.
  defp time_locked?(transfer) do
    case transfer["unlock_time"] do
      nil -> false
      0 -> false
      n when is_integer(n) and n > 0 -> true
      _ -> false
    end
  end

  defp record_deposit(transfer, txid, ref, state) do
    amount = transfer["amount"] || 0
    confirmations = transfer["confirmations"] || 0
    address = transfer["address"] || ""

    deposit = %{
      ref: ref,
      confirmations: confirmations,
      address: address,
      amount: amount,
      reached: false,
      confirmed_at_cycle: nil
    }

    invoke(state.on_deposit, %{
      ref: ref,
      txid: txid,
      address: address,
      amount: amount,
      confirmations: confirmations
    })

    state
    |> Map.update!(:seen_txids, &MapSet.put(&1, txid))
    |> Map.update!(:deposits, &Map.put(&1, txid, deposit))
  end

  # Wrap the lookup callback so a crash doesn't take down the poller.
  defp safe_lookup(callback, subaddr_index) do
    callback.(subaddr_index)
  catch
    kind, reason ->
      Logger.error("Poller: lookup_subaddress callback failed (#{kind}): #{inspect(reason)}")
      :not_found
  end

  # --- Confirmation Tracking ---

  defp check_confirmations(transfers, state) do
    required = state.confirmations

    Enum.reduce(state.deposits, state, fn {txid, deposit}, acc ->
      case find_transfer(transfers, txid) do
        %{"confirmations" => new_confs} when new_confs > deposit.confirmations ->
          handle_confirmation_increase(acc, txid, deposit, new_confs, required)

        %{"confirmations" => new_confs} when new_confs < deposit.confirmations ->
          handle_reorg(acc, txid, deposit, new_confs, required)

        _ ->
          acc
      end
    end)
  end

  defp handle_confirmation_increase(state, txid, deposit, new_confs, required) do
    updated = %{deposit | confirmations: new_confs}

    invoke(state.on_confirmation, %{
      ref: deposit.ref,
      txid: txid,
      confirmations: new_confs,
      required: required
    })

    if new_confs >= required and not deposit.reached do
      reached = %{updated | reached: true, confirmed_at_cycle: state.poll_cycle}

      invoke(state.on_confirmed, %{
        ref: deposit.ref,
        txid: txid,
        confirmations: new_confs,
        required: required
      })

      put_in(state, [:deposits, txid], reached)
    else
      put_in(state, [:deposits, txid], updated)
    end
  end

  defp handle_reorg(state, txid, deposit, new_confs, _) do
    updated = %{deposit | confirmations: new_confs, reached: false, confirmed_at_cycle: nil}

    invoke(state.on_reorg, %{
      ref: deposit.ref,
      txid: txid,
      previous_confirmations: deposit.confirmations,
      confirmations: new_confs
    })

    if deposit.reached do
      invoke(state.on_unconfirmed, %{
        ref: deposit.ref,
        txid: txid,
        previous_confirmations: deposit.confirmations,
        confirmations: new_confs,
        required: state.confirmations
      })
    end

    put_in(state, [:deposits, txid], updated)
  end

  defp find_transfer(transfers, txid) do
    Enum.find(transfers, fn t -> t["txid"] == txid end)
  end

  # --- Eviction ---

  # Remove confirmed deposits after enough poll cycles to prevent unbounded growth.
  # Also prunes their txids from seen_txids.
  defp evict_confirmed(state) do
    current_cycle = state.poll_cycle

    {evict_entries, keep_deposits} =
      Enum.split_with(state.deposits, fn {_, deposit} ->
        deposit.reached and deposit.confirmed_at_cycle != nil and
          current_cycle - deposit.confirmed_at_cycle > @confirmed_ttl_cycles
      end)

    if evict_entries != [] do
      keys = Enum.map(evict_entries, fn {txid, _} -> txid end)

      pruned_seen =
        Enum.reduce(keys, state.seen_txids, fn txid, acc ->
          MapSet.delete(acc, txid)
        end)

      %{state | deposits: Map.new(keep_deposits), seen_txids: pruned_seen}
    else
      state
    end
  end

  # --- Balance Sync ---

  defp sync_balance(state) do
    case client().get_balance(0) do
      {:ok, %{unlocked_balance: unlocked}} ->
        if unlocked != state.last_balance do
          invoke(state.on_balance, %{
            unlocked_balance: unlocked,
            previous_balance: state.last_balance
          })
        end

        %{state | last_balance: unlocked}

      {:error, reason} ->
        Logger.warning("Poller: balance sync failed: #{inspect(reason)}")
        state
    end
  end

  # --- Health Check ---

  defp check_health(state) do
    case client().get_height() do
      {:ok, height} when is_integer(height) and height > 0 ->
        invoke(state.on_health, %{status: :healthy, block_height: height})

      {:ok, _} ->
        invoke(state.on_health, %{status: :unreachable, reason: :invalid_height})

      {:error, reason} ->
        invoke(state.on_health, %{status: :unreachable, reason: reason})
    end
  end

  # --- Helpers ---

  defp extract_subaddr_index(%{"subaddr_index" => %{"minor" => minor}})
       when is_integer(minor),
       do: minor

  defp extract_subaddr_index(%{"subaddr_index" => index}) when is_integer(index), do: index
  defp extract_subaddr_index(_), do: :unknown

  defp invoke(nil, _), do: :ok

  # Fire-and-forget: runs in an unlinked task for OTP crash reporting.
  defp invoke(callback, payload) do
    Task.start(fn ->
      try do
        callback.(payload)
      catch
        kind, reason -> Logger.error("Poller: callback failed (#{kind}): #{inspect(reason)}")
      end
    end)
  end

  defp client do
    Application.get_env(:darks, :client, Darks.Client)
  end

  defp schedule(msg, ms) do
    Process.send_after(self(), msg, ms)
  end
end
