defmodule Darks.Multisig do
  @moduledoc """
  Monero multisig wallet operations.

  Provides a clean domain API over the multisig RPCs in `Darks.Client`.
  Each function delegates to the corresponding Client call with a
  simplified interface.
  """

  # --- Public API ---

  @doc """
  Create the empty wallet that the multisig ceremony will mutate.

  Idempotent: returns `{:ok, %{filename: filename, created: bool}}`
  whether the wallet was newly created or already existed. Treating
  `wallet_already_exists` (RPC code `-21`) as success keeps the
  federation bootstrap re-runnable without operators inspecting
  per-node RPC errors. If the wallet existed, this also issues an
  `open_wallet` so the RPC is left with that wallet as current,
  matching the end state a fresh `create_wallet` produces.
  """
  @spec create_wallet(filename :: String.t(), password :: String.t()) ::
          {:ok, %{filename: String.t(), created: boolean()}} | {:error, term()}
  def create_wallet(filename, password \\ "") do
    case client().create_wallet(filename, password) do
      :ok ->
        {:ok, %{filename: filename, created: true}}

      {:error, {:rpc_error, %{"code" => -21}}} ->
        case client().open_wallet(filename, password) do
          :ok -> {:ok, %{filename: filename, created: false}}
          error -> error
        end

      error ->
        error
    end
  end

  @doc "Open an existing wallet file. Switches the RPC's current wallet."
  @spec open_wallet(filename :: String.t(), password :: String.t()) ::
          {:ok, %{filename: String.t()}} | {:error, term()}
  def open_wallet(filename, password \\ "") do
    case client().open_wallet(filename, password) do
      :ok -> {:ok, %{filename: filename}}
      error -> error
    end
  end

  @doc """
  Prepare this wallet for multisig. Returns the multisig info string.

  Always passes `enable_multisig_experimental: true`; this module
  exists specifically to drive a multisig ceremony, so the gate
  must be lifted. The flag persists to the keys file on first save,
  so subsequent `open_wallet` calls inherit it.
  """
  @spec prepare() :: {:ok, %{multisig_info: String.t()}} | {:error, term()}
  def prepare do
    client().prepare_multisig(true)
  end

  @doc "Make a multisig wallet from peer info strings."
  @spec make(threshold :: pos_integer(), multisig_info :: [String.t()]) ::
          {:ok, %{address: String.t(), multisig_info: String.t()}} | {:error, term()}
  def make(threshold, multisig_info) do
    client().make_multisig(threshold, multisig_info)
  end

  @doc """
  Exchange keys with peers to advance the multisig setup.

  Returns `{:ok, %{address: address, multisig_info: info}}`. When
  `address` is a non-empty Monero address the wallet is fully
  formed; when `address == ""` more rounds are required and the
  caller must feed `multisig_info` back into another `exchange_keys`
  round (after collecting peers' `multisig_info` strings).
  """
  @spec exchange_keys(multisig_info :: [String.t()]) ::
          {:ok, %{address: String.t(), multisig_info: String.t()}} | {:error, term()}
  def exchange_keys(multisig_info) do
    client().exchange_multisig_keys(multisig_info)
  end

  @doc "Export multisig info for syncing with peers."
  @spec export_info() :: {:ok, %{info: String.t()}} | {:error, term()}
  def export_info do
    client().export_multisig_info()
  end

  @doc "Import multisig info from peers."
  @spec import_info(info :: [String.t()]) :: {:ok, %{n_outputs: integer()}} | {:error, term()}
  def import_info(info) do
    client().import_multisig_info(info)
  end

  @doc """
  Describe a multisig transaction set: recipients, amounts, fee.
  Used by signing peers to inspect a leader-built unsigned tx
  before committing a signature.
  """
  @spec describe(tx_data_hex :: String.t()) ::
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
  def describe(tx_data_hex) do
    client().describe_transfer(tx_data_hex)
  end

  @doc "Sign a multisig transaction."
  @spec sign(tx_data_hex :: String.t()) ::
          {:ok, %{tx_data_hex: String.t(), tx_hash_list: [String.t()]}} | {:error, term()}
  def sign(tx_data_hex) do
    client().sign_multisig(tx_data_hex)
  end

  @doc "Submit a fully signed multisig transaction."
  @spec submit(tx_data_hex :: String.t()) ::
          {:ok, %{tx_hash_list: [String.t()]}} | {:error, term()}
  def submit(tx_data_hex) do
    client().submit_multisig(tx_data_hex)
  end

  defp client do
    Application.get_env(:darks, :client, Darks.Client)
  end
end
