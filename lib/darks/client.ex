defmodule Darks.Client do
  @moduledoc """
  Anti-corruption layer over Monero wallet RPC.

  All Monero daemon interaction MUST go through this module. Uses Finch for
  HTTP transport. Posts to `/json_rpc`. Normalises JSON-RPC responses into
  clean `{:ok, result}` / `{:error, reason}` tuples.

  Amounts are in piconero (1 XMR = 1_000_000_000_000 piconero).

  The wallet RPC endpoint MUST be on a trusted network (localhost or
  encrypted tunnel). It has full control over wallet funds; never
  expose it to untrusted networks.

  ## Configuration

      config :darks,
        wallet_rpc_url: "http://127.0.0.1:18082",
        finch_name: Darks.Finch
  """

  require Logger

  @default_timeout_ms 10_000

  # --- Public API ---

  @doc "Return the wallet RPC version."
  @spec get_version() :: {:ok, %{version: integer()}} | {:error, term()}
  def get_version do
    case rpc_call("get_version") do
      {:ok, %{"version" => version}} when is_integer(version) -> {:ok, %{version: version}}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Return the wallet balance for a given account."
  @spec get_balance(account_index :: non_neg_integer()) ::
          {:ok, %{balance: integer(), unlocked_balance: integer()}} | {:error, term()}
  def get_balance(account_index \\ 0) do
    case rpc_call("get_balance", %{account_index: account_index}) do
      {:ok, %{"balance" => balance, "unlocked_balance" => unlocked}}
      when is_integer(balance) and is_integer(unlocked) ->
        {:ok, %{balance: balance, unlocked_balance: unlocked}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Return transfers matching the given filters."
  @spec get_transfers(opts :: map()) :: {:ok, map()} | {:error, term()}
  def get_transfers(opts \\ %{in: true, pending: true, pool: true}) do
    case rpc_call("get_transfers", opts) do
      {:ok, result} when is_map(result) ->
        {:ok, normalise_transfers(result)}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Return a single transfer by transaction ID."
  @spec get_transfer_by_txid(txid :: String.t()) :: {:ok, map()} | {:error, term()}
  def get_transfer_by_txid(txid) do
    case rpc_call("get_transfer_by_txid", %{txid: txid}) do
      {:ok, %{"transfer" => transfer}} when is_map(transfer) -> {:ok, transfer}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Create a new subaddress in the given account."
  @spec create_address(account_index :: non_neg_integer()) ::
          {:ok, %{address: String.t(), address_index: non_neg_integer()}} | {:error, term()}
  def create_address(account_index \\ 0) do
    case rpc_call("create_address", %{account_index: account_index}) do
      {:ok, %{"address" => address, "address_index" => index}}
      when is_binary(address) and is_integer(index) ->
        {:ok, %{address: address, address_index: index}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Return the address for the given account index."
  @spec get_address(account_index :: non_neg_integer()) :: {:ok, map()} | {:error, term()}
  def get_address(account_index \\ 0) do
    case rpc_call("get_address", %{account_index: account_index}) do
      {:ok, result} when is_map(result) -> {:ok, result}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Return the current block height of the wallet."
  @spec get_height() :: {:ok, non_neg_integer()} | {:error, term()}
  def get_height do
    case rpc_call("get_height") do
      {:ok, %{"height" => height}} when is_integer(height) -> {:ok, height}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc """
  Send XMR to one or more destinations.

  The `params` map is passed directly to the Monero `transfer` RPC.
  Required fields: `:destinations` (list of `%{address, amount}`),
  `:priority`, `:ring_size`. See Monero RPC docs for full parameter list.
  """
  @spec transfer(params :: map()) ::
          {:ok,
           %{
             tx_hash: String.t(),
             tx_key: String.t(),
             fee: integer(),
             multisig_txset: String.t() | nil
           }}
          | {:error, term()}
  def transfer(params) do
    case rpc_call("transfer", params) do
      {:ok, %{"tx_hash" => hash, "tx_key" => key, "fee" => fee} = result} ->
        {:ok,
         %{
           tx_hash: hash,
           tx_key: key,
           fee: fee,
           multisig_txset: Map.get(result, "multisig_txset")
         }}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc """
  Describes every transaction in an unsigned multisig txset. Returns
  a list — monero-wallet-rpc's `describe_transfer` returns one `desc`
  entry per transaction, and `transfer_split` can produce many.

  Callers signing multisig sets MUST inspect every element; earlier
  revisions parsed only `desc[0]` which let a compromised builder
  smuggle unbounded outflows past a per-transaction policy check by
  building a `transfer_split` with a decoy first tx.

  Each element carries `unlock_time` so the caller can reject
  time-locked spends the wallet would otherwise accept.

  Used by signing peers to inspect what they are being asked to sign
  before committing a signature: defense in depth against a
  compromised leader sending an arbitrary unsigned tx for blind
  co-signature.
  """
  @spec describe_transfer(multisig_txset :: String.t()) ::
          {:ok,
           [
             %{
               recipients: [%{address: String.t(), amount: non_neg_integer()}],
               fee: non_neg_integer(),
               amount_in: non_neg_integer(),
               amount_out: non_neg_integer(),
               change_amount: non_neg_integer(),
               change_address: String.t() | nil,
               unlock_time: non_neg_integer()
             }
           ]}
          | {:error, term()}
  def describe_transfer(multisig_txset) when is_binary(multisig_txset) do
    case rpc_call("describe_transfer", %{multisig_txset: multisig_txset}) do
      {:ok, %{"desc" => descs}} when is_list(descs) and descs != [] ->
        parsed = Enum.map(descs, &parse_desc/1)
        {:ok, parsed}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  defp parse_desc(desc) when is_map(desc) do
    %{
      recipients: parse_recipients(Map.get(desc, "recipients", [])),
      fee: Map.get(desc, "fee", 0),
      amount_in: Map.get(desc, "amount_in", 0),
      amount_out: Map.get(desc, "amount_out", 0),
      change_amount: Map.get(desc, "change_amount", 0),
      change_address: Map.get(desc, "change_address"),
      unlock_time: Map.get(desc, "unlock_time", 0)
    }
  end

  defp parse_recipients(list) when is_list(list) do
    Enum.map(list, fn r ->
      %{address: Map.get(r, "address", ""), amount: Map.get(r, "amount", 0)}
    end)
  end

  @doc "Check Monero daemon health by verifying block height."
  @spec health_check() :: :ok | {:error, term()}
  def health_check do
    case get_height() do
      {:ok, height} when is_integer(height) and height > 0 -> :ok
      {:ok, _} -> {:error, :invalid_height}
      {:error, reason} -> {:error, reason}
    end
  end

  # --- Wallet management RPCs ---

  @doc """
  Create a new empty wallet on the wallet RPC.

  The wallet is created in the RPC's `--wallet-dir` and immediately
  becomes the currently-open wallet on this RPC instance. Pass an
  empty password for an unprotected wallet; the wallet RPC binds
  to localhost and authenticates over loopback, so password-on-disk
  buys little.

  Idempotent at the protocol level: a second `create_wallet` with
  the same filename returns `-21 Wallet already exists`.
  """
  @spec create_wallet(filename :: String.t(), password :: String.t(), language :: String.t()) ::
          :ok | {:error, term()}
  def create_wallet(filename, password \\ "", language \\ "English")
      when is_binary(filename) and is_binary(password) and is_binary(language) do
    params = %{filename: filename, password: password, language: language}

    case rpc_call("create_wallet", params) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Open an existing wallet file on the wallet RPC.

  Switches the RPC's current wallet to the named file. If another
  wallet is already open it is closed first by the RPC.
  """
  @spec open_wallet(filename :: String.t(), password :: String.t()) :: :ok | {:error, term()}
  def open_wallet(filename, password \\ "") when is_binary(filename) and is_binary(password) do
    case rpc_call("open_wallet", %{filename: filename, password: password}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc "Close the currently open wallet. Persists state to disk first."
  @spec close_wallet() :: :ok | {:error, term()}
  def close_wallet do
    case rpc_call("close_wallet") do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc """
  Set a per-wallet attribute. Mirrors the `set` command in
  monero-wallet-cli; attributes are stored in the wallet's keys
  file and persist across opens. Used to flip toggles like
  `enable-multisig-experimental`.
  """
  @spec set_attribute(key :: String.t(), value :: String.t()) :: :ok | {:error, term()}
  def set_attribute(key, value) when is_binary(key) and is_binary(value) do
    case rpc_call("set_attribute", %{key: key, value: value}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc "Read a per-wallet attribute previously set via set_attribute/2."
  @spec get_attribute(key :: String.t()) :: {:ok, String.t()} | {:error, term()}
  def get_attribute(key) when is_binary(key) do
    case rpc_call("get_attribute", %{key: key}) do
      {:ok, %{"value" => value}} when is_binary(value) -> {:ok, value}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  # --- Multisig RPCs ---

  @doc """
  Prepare this wallet for multisig by returning the multisig info string.

  `enable_multisig_experimental` flips the wallet's in-memory
  multisig gate that monero v0.18 requires for finalize. The flag
  persists to the keys file on the next save (e.g. make_multisig),
  so once set here every later open_wallet reloads it
  transparently. See upstream `wallet_rpc_server.cpp on_prepare_multisig`.
  """
  @spec prepare_multisig(enable_experimental :: boolean()) ::
          {:ok, %{multisig_info: String.t()}} | {:error, term()}
  def prepare_multisig(enable_experimental \\ false) when is_boolean(enable_experimental) do
    params = %{enable_multisig_experimental: enable_experimental}

    case rpc_call("prepare_multisig", params) do
      {:ok, %{"multisig_info" => info}} when is_binary(info) -> {:ok, %{multisig_info: info}}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Make a multisig wallet from peer info strings."
  @spec make_multisig(threshold :: pos_integer(), multisig_info :: [String.t()]) ::
          {:ok, %{address: String.t(), multisig_info: String.t()}} | {:error, term()}
  def make_multisig(threshold, multisig_info)
      when is_integer(threshold) and threshold > 0 and is_list(multisig_info) do
    # monero-wallet-rpc's make_multisig expects `threshold`. The
    # earlier `multisig_required` key was silently ignored and the
    # RPC raised "tried to set invalid threshold" because the actual
    # field defaulted to zero.
    params = %{threshold: threshold, multisig_info: multisig_info}

    case rpc_call("make_multisig", params) do
      {:ok, %{"address" => address, "multisig_info" => info}} ->
        {:ok, %{address: address, multisig_info: info}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  def make_multisig(_, _), do: {:error, :invalid_params}

  @doc """
  Exchange keys with peers to advance the multisig setup.

  Each round consumes peer info from the previous round and produces
  either the final shared address (when this round finalizes the
  wallet) or a fresh `multisig_info` string for the next round.
  M-of-N where M < N requires `N - M` exchange rounds after make.
  """
  @spec exchange_multisig_keys(multisig_info :: [String.t()]) ::
          {:ok, %{address: String.t(), multisig_info: String.t()}} | {:error, term()}
  def exchange_multisig_keys(multisig_info) do
    case rpc_call("exchange_multisig_keys", %{multisig_info: multisig_info}) do
      {:ok, %{"address" => address, "multisig_info" => info}}
      when is_binary(address) and is_binary(info) ->
        {:ok, %{address: address, multisig_info: info}}

      {:ok, %{"address" => address}} when is_binary(address) ->
        {:ok, %{address: address, multisig_info: ""}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Export multisig info for syncing with peers."
  @spec export_multisig_info() :: {:ok, %{info: String.t()}} | {:error, term()}
  def export_multisig_info do
    case rpc_call("export_multisig_info") do
      {:ok, %{"info" => info}} when is_binary(info) -> {:ok, %{info: info}}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Import multisig info from peers."
  @spec import_multisig_info(info :: [String.t()]) ::
          {:ok, %{n_outputs: integer()}} | {:error, term()}
  def import_multisig_info(info) do
    case rpc_call("import_multisig_info", %{info: info}) do
      {:ok, %{"n_outputs" => n}} when is_integer(n) -> {:ok, %{n_outputs: n}}
      {:ok, _} -> {:error, :unexpected_response}
      error -> error
    end
  end

  @doc "Sign a multisig transaction."
  @spec sign_multisig(tx_data_hex :: String.t()) ::
          {:ok, %{tx_data_hex: String.t(), tx_hash_list: [String.t()]}} | {:error, term()}
  def sign_multisig(tx_data_hex) do
    case rpc_call("sign_multisig", %{tx_data_hex: tx_data_hex}) do
      {:ok, %{"tx_data_hex" => hex, "tx_hash_list" => hashes}}
      when is_binary(hex) and is_list(hashes) ->
        {:ok, %{tx_data_hex: hex, tx_hash_list: hashes}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  @doc "Submit a fully signed multisig transaction."
  @spec submit_multisig(tx_data_hex :: String.t()) ::
          {:ok, %{tx_hash_list: [String.t()]}} | {:error, term()}
  def submit_multisig(tx_data_hex) do
    case rpc_call("submit_multisig", %{tx_data_hex: tx_data_hex}) do
      {:ok, %{"tx_hash_list" => hashes}} when is_list(hashes) ->
        {:ok, %{tx_hash_list: hashes}}

      {:ok, _} ->
        {:error, :unexpected_response}

      error ->
        error
    end
  end

  # --- Private Helpers ---

  defp rpc_call(method, params \\ %{}) do
    url = "#{wallet_rpc_url()}/json_rpc"
    timeout = Application.get_env(:darks, :timeout_ms, @default_timeout_ms)

    payload = %{
      jsonrpc: "2.0",
      id: System.unique_integer([:positive]),
      method: method,
      params: params
    }

    case Jason.encode(payload) do
      {:ok, body} ->
        headers = [{"content-type", "application/json"}]
        request = Finch.build(:post, url, headers, body)

        case Finch.request(request, finch_name(), receive_timeout: timeout) do
          {:ok, %{status: 200, body: resp_body}} ->
            parse_rpc_response(resp_body)

          {:ok, %{status: 401}} ->
            {:error, :auth_failed}

          {:ok, %{status: status}} ->
            {:error, {:http_error, status}}

          {:error, reason} ->
            {:error, {:connection_error, reason}}
        end

      {:error, reason} ->
        {:error, {:json_encode, reason}}
    end
  end

  defp parse_rpc_response(resp_body) do
    case Jason.decode(resp_body) do
      {:ok, %{"error" => error}} when error != nil ->
        {:error, {:rpc_error, error}}

      {:ok, %{"result" => result}} when result != nil ->
        {:ok, result}

      {:ok, %{"result" => nil}} ->
        {:error, :null_result}

      {:ok, _} ->
        {:error, :unexpected_response}

      {:error, reason} ->
        {:error, {:json_decode, reason}}
    end
  end

  defp normalise_transfers(result) do
    %{
      "in" => Map.get(result, "in", []),
      "pending" => Map.get(result, "pending", []),
      "pool" => Map.get(result, "pool", [])
    }
  end

  defp wallet_rpc_url do
    Application.get_env(:darks, :wallet_rpc_url, "http://127.0.0.1:18082")
  end

  defp finch_name do
    Application.get_env(:darks, :finch_name, Darks.Finch)
  end
end
