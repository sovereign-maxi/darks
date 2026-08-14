# Darks

Into the dark.

Stateless Monero wallet RPC primitives: JSON-RPC client, subaddress generation, deposit watching, transaction building, and multisig wallet operations. Products depend on Darks for all Monero chain interactions.

Source: [github.com/sovereign-maxi/darks](https://github.com/sovereign-maxi/darks)

## Installation

Add `darks` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:darks, path: "../darks"}
  ]
end
```

## Overview

```
┌─────────────────────────────────────────────────────────────────┐
│                            darks                                │
│                                                                 │
│  ┌───────────────┐  ┌──────────────┐  ┌──────────────────────┐  │
│  │    Client     │  │   Address    │  │      Multisig        │  │
│  │ (wallet RPC)  │  │ (subaddress) │  │  (threshold sign)    │  │
│  └───────┬───────┘  └──────────────┘  └──────────────────────┘  │
│          │                                                      │
│  ┌───────┴───────┐  ┌───────────────┐                           │
│  │    Poller     │  │  TxBuilder    │                           │
│  │(deposit watch)│  │(payout/refund)│                           │
│  └───────────────┘  └───────────────┘                           │
│                                                                 │
│  Stateless. The consuming app manages persistence and           │
│  lifecycle. Poller is the only stateful component (GenServer).  │
└─────────────────────────────────────────────────────────────────┘
```

## Modules

| Module | Purpose |
|--------|---------|
| `Darks.Client` | Monero wallet JSON-RPC client: `get_balance/1`, `get_transfers/1`, `get_transfer_by_txid/1`, `create_address/1`, `get_address/1`, `get_height/0`, `transfer/1`, `health_check/0`, plus multisig RPCs |
| `Darks.Address` | Subaddress generation: `create/1` |
| `Darks.Poller` | GenServer deposit watcher: `start_link/1` with callback-driven lifecycle |
| `Darks.TxBuilder` | Build transfer params: `build_payout/2`, `build_refund/2` |
| `Darks.Multisig` | Multisig wallet operations: `create_wallet/2`, `open_wallet/2`, `prepare/0`, `make/2`, `exchange_keys/1`, `export_info/0`, `import_info/1`, `describe/1`, `sign/1`, `submit/1` |

## Usage

### JSON-RPC Client

```elixir
alias Darks.Client

# Get wallet balance (piconero: 1 XMR = 1_000_000_000_000)
{:ok, %{balance: total, unlocked_balance: unlocked}} = Client.get_balance()

# Get block height
{:ok, height} = Client.get_height()

# Get transfers (in, pending, pool)
{:ok, transfers} = Client.get_transfers(%{in: true, pending: true, pool: true})

# Send XMR
{:ok, %{tx_hash: hash, tx_key: key, fee: fee}} = Client.transfer(%{
  destinations: [%{address: addr, amount: 1_000_000_000_000}],
  priority: 1,
  ring_size: 16
})

# Health check
:ok = Client.health_check()
```

### Subaddress Generation

```elixir
# Create a fresh subaddress for deposit attribution
{:ok, %{address: subaddr, index: idx}} = Darks.Address.create()

# Specify account index
{:ok, %{address: subaddr, index: idx}} = Darks.Address.create(1)
```

### Transaction Building

```elixir
alias Darks.TxBuilder

# Build payout params (does NOT call RPC; Monero handles coin selection)
{:ok, params} = TxBuilder.build_payout(destination_address, amount_piconero)
# => %{destinations: [...], priority: 1, ring_size: 16, do_not_relay: true, get_tx_hex: true}

# Build refund params (identical shape)
{:ok, params} = TxBuilder.build_refund(refund_address, amount_piconero)
```

### Deposit Watching

```elixir
# Start the poller in your supervision tree
{:ok, _pid} = Darks.Poller.start_link(
  lookup_subaddress: fn index -> MyApp.lookup_swap(index) end,
  on_deposit: fn deposit -> MyApp.handle_deposit(deposit) end,
  on_confirmation: fn info -> MyApp.handle_confirmation(info) end,
  on_confirmed: fn info -> MyApp.handle_confirmed(info) end,
  on_balance: fn balance -> MyApp.handle_balance(balance) end,
  on_health: fn health -> MyApp.handle_health(health) end,
  confirmations: 10,
  poll_interval_ms: 15_000,
  balance_interval_ms: 30_000,
  health_interval_ms: 60_000,
  max_tracked: 10_000
)
```

### Multisig Operations

```elixir
alias Darks.Multisig

# Create or open the wallet the multisig ceremony will mutate.
# Idempotent: returns {:ok, %{filename, created: bool}} whether the
# wallet was newly created or already existed.
{:ok, _} = Multisig.create_wallet("federation", password)

# Round 1: each peer prepares and broadcasts its initial multisig info.
{:ok, %{multisig_info: my_info}} = Multisig.prepare()

# Round 2: combine peer infos with `make`. For 2-of-N, this may
# return the final address; for higher thresholds, more rounds follow.
{:ok, %{address: addr, multisig_info: round_info}} =
  Multisig.make(2, [peer1_info, peer2_info])

# Round 3+: when `address == ""`, more rounds are required. Feed
# `multisig_info` back through `exchange_keys` after collecting the
# corresponding round_info from peers.
{:ok, %{address: final_addr, multisig_info: _}} =
  Multisig.exchange_keys([peer1_round_info, peer2_round_info])

# Sync output data with peers between transfers.
{:ok, %{info: my_export}} = Multisig.export_info()
{:ok, %{n_outputs: n}} = Multisig.import_info([peer1_export, peer2_export])

# Signing peers inspect the leader-built transaction before signing.
# describe/1 returns one entry per transaction — a transfer_split can
# produce many, and callers MUST inspect all of them.
{:ok, [%{recipients: dests, fee: fee} | _]} = Multisig.describe(unsigned_tx_hex)

# Sign and submit.
{:ok, %{tx_data_hex: signed, tx_hash_list: hashes}} = Multisig.sign(unsigned_tx_hex)
{:ok, %{tx_hash_list: submitted}} = Multisig.submit(signed)
```

## Callbacks

The Poller accepts callback functions for each lifecycle event. All callbacks are optional except `:lookup_subaddress`.

| Callback | Payload | When |
|----------|---------|------|
| `:lookup_subaddress` | `subaddr_index -> {:ok, ref} \| :not_found` | Every transfer; maps subaddress to app reference |
| `:on_deposit` | `%{ref, txid, address, amount, confirmations}` | New deposit detected at a monitored subaddress |
| `:on_confirmation` | `%{ref, txid, confirmations, required}` | Confirmation count increases |
| `:on_confirmed` | `%{ref, txid, confirmations, required}` | Required confirmations reached (fires once) |
| `:on_balance` | `%{unlocked_balance, previous_balance}` | Balance sync tick |
| `:on_health` | `%{status, block_height}` or `%{status, reason}` | Health check tick |

Callbacks run asynchronously in spawned processes to avoid blocking the poller. The Poller deduplicates deposits by `txid` (MapSet) and fires `:on_confirmed` exactly once per deposit. Confirmed deposits are evicted after a TTL to prevent unbounded memory growth.

## Architecture

Darks is a stateless library: all functions read config from application environment and return results without maintaining connections or state. The single exception is `Darks.Poller`, a GenServer that polls `get_transfers` and tracks pending confirmations in memory. The consuming application owns persistence, lifecycle, and supervision.

Amounts are in **piconero** (1 XMR = 1,000,000,000,000 piconero). The Client posts to `/json_rpc` at the configured wallet RPC URL.

**Error handling** follows `{:ok, result} | {:error, reason}` throughout. The Client normalizes Monero's JSON-RPC responses with type guards on all return values, handling RPC errors, null results, HTTP errors, auth failures, and connection errors. The Poller catches callback exceptions and lookup failures to prevent crashes.

## Configuration

```elixir
# config/config.exs
config :darks,
  wallet_rpc_url: "http://127.0.0.1:18082",  # MUST be trusted network / localhost
  finch_name: Darks.Finch,                    # Finch pool name (must be started by your app)
  timeout_ms: 10_000                          # RPC receive timeout (default: 10s)

# config/test.exs; swap client for mock
config :darks, client: Darks.MockClient
```

## Development

### Pre-commit Hook

```bash
git config core.hooksPath hooks
```

### Testing

```bash
# Run all tests
mix test

# Unit tests (pure functions, no GenServers)
mix test test/unit/

# Integration tests (Poller GenServer with mock client)
mix test test/integration/

# Code style
mix credo --strict

# Formatting
mix format --check-formatted

# Dialyzer
mix dialyzer
```

## Dependencies

```elixir
defp deps do
  [
    {:jason, "~> 1.4"},
    {:finch, "~> 0.18"}
  ]
end
```

## License

MIT. See [LICENSE](LICENSE).
