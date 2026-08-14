defmodule Darks.TxBuilder do
  @moduledoc """
  Constructs XMR transfer parameters for payout and refund transactions.

  Returns parameter maps suitable for passing to the Monero `transfer` RPC.
  Does NOT call the RPC directly. Monero handles coin selection internally,
  so the builder only needs address and amount.

  Amounts are in piconero (1 XMR = 1_000_000_000_000 piconero).

  ## Fee policy

  Every transfer sets `subtract_fee_from_outputs: [0]` so the tx fee
  is deducted from the destination amount, not from the sender's
  reserves. Recipient receives `amount_piconero - fee`; the sending
  wallet's outflow equals exactly `amount_piconero`. Keeps reserves
  accounting in lockstep with payouts — no accumulating fee debt
  against the sender. Matches the Bitcoin/Lightning convention
  where the claimant pays the network fee on outbound funds.
  """

  @default_priority 1
  @default_ring_size 16

  # Monero addresses are Base58-encoded: 95 characters for standard
  # and subaddresses, 106 for integrated addresses. The leading
  # character encodes the network (mainnet/stagenet/testnet) and is
  # deliberately NOT pinned — a wrong-network address is rejected by
  # the wallet RPC at transfer time. This check exists to fail fast
  # on typos and non-address input before params reach the wallet.
  @address_pattern ~r/\A[1-9A-HJ-NP-Za-km-z]{95}([1-9A-HJ-NP-Za-km-z]{11})?\z/

  # --- Public API ---

  @doc "Build transfer params for a payout."
  @spec build_payout(address :: String.t(), amount_piconero :: non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def build_payout(address, amount_piconero) do
    build_transfer(address, amount_piconero)
  end

  @doc "Build transfer params for a refund."
  @spec build_refund(address :: String.t(), amount_piconero :: non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def build_refund(address, amount_piconero) do
    build_transfer(address, amount_piconero)
  end

  # --- Private Helpers ---

  defp build_transfer(address, amount_piconero)
       when is_binary(address) and is_integer(amount_piconero) and amount_piconero > 0 do
    if address =~ @address_pattern do
      params = %{
        destinations: [%{address: address, amount: amount_piconero}],
        priority: @default_priority,
        ring_size: @default_ring_size,
        subtract_fee_from_outputs: [0],
        do_not_relay: true,
        get_tx_hex: true
      }

      {:ok, params}
    else
      {:error, :invalid_address}
    end
  end

  defp build_transfer(_, _) do
    {:error, :invalid_params}
  end
end
