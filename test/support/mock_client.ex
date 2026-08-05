defmodule Darks.MockClient do
  @moduledoc """
  Mock Monero wallet RPC client for testing.

  Returns configurable responses stored in a shared ETS table so mock
  responses set in the test process are visible to GenServer processes.
  Falls back to sensible defaults when no override is set.
  """

  @mock_table Darks.MockClient

  # --- Setup ---

  @doc "Ensure the mock ETS table exists. Called automatically on first use."
  @spec ensure_table() :: :ok
  def ensure_table do
    if :ets.whereis(@mock_table) == :undefined do
      :ets.new(@mock_table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  # --- Mock Configuration ---

  @doc "Set a mock response for a given RPC method."
  @spec set_response(atom() | tuple(), term()) :: :ok
  def set_response(method, response) do
    ensure_table()
    :ets.insert(@mock_table, {method, response})
    :ok
  end

  @doc "Clear all mock responses."
  @spec clear_responses() :: :ok
  def clear_responses do
    ensure_table()
    :ets.delete_all_objects(@mock_table)
    :ok
  end

  # --- Public API ---

  @doc false
  @spec get_version() :: {:ok, %{version: integer()}} | {:error, term()}
  def get_version do
    get_response(:get_version, {:ok, %{version: 65_559}})
  end

  @doc false
  @spec get_balance(non_neg_integer()) ::
          {:ok, %{balance: integer(), unlocked_balance: integer()}} | {:error, term()}
  def get_balance(_ \\ 0) do
    get_response(
      :get_balance,
      {:ok, %{balance: 5_000_000_000_000, unlocked_balance: 4_500_000_000_000}}
    )
  end

  @doc false
  @spec get_transfers(map()) :: {:ok, map()} | {:error, term()}
  def get_transfers(_ \\ %{}) do
    get_response(:get_transfers, {:ok, default_transfers()})
  end

  @doc false
  @spec get_transfer_by_txid(String.t()) :: {:ok, map()} | {:error, term()}
  def get_transfer_by_txid(txid) do
    case get_response({:get_transfer_by_txid, txid}, :no_override) do
      :no_override -> get_response(:get_transfer_by_txid, {:ok, default_transfer(txid)})
      result -> result
    end
  end

  @doc false
  @spec create_address(non_neg_integer()) ::
          {:ok, %{address: String.t(), address_index: non_neg_integer()}} | {:error, term()}
  def create_address(_ \\ 0) do
    index = increment_counter(:address_index)

    get_response(
      :create_address,
      {:ok, %{address: "8mock_xmr_subaddress_#{index}", address_index: index}}
    )
  end

  @doc false
  @spec get_address(non_neg_integer()) :: {:ok, map()} | {:error, term()}
  def get_address(_ \\ 0) do
    get_response(:get_address, {:ok, %{"address" => "4mock_xmr_main_address"}})
  end

  @doc false
  @spec get_height() :: {:ok, non_neg_integer()} | {:error, term()}
  def get_height do
    get_response(:get_height, {:ok, 3_000_000})
  end

  @doc false
  @spec transfer(map()) ::
          {:ok,
           %{
             tx_hash: String.t(),
             tx_key: String.t(),
             fee: integer(),
             multisig_txset: String.t() | nil
           }}
          | {:error, term()}
  def transfer(_) do
    get_response(
      :transfer,
      {:ok,
       %{
         tx_hash: "mock_tx_hash",
         tx_key: "mock_tx_key",
         fee: 30_000_000,
         multisig_txset: "mock_multisig_txset"
       }}
    )
  end

  @doc false
  @spec health_check() :: :ok | {:error, term()}
  def health_check do
    get_response(:health_check, :ok)
  end

  @doc false
  @spec prepare_multisig(boolean()) :: {:ok, %{multisig_info: String.t()}} | {:error, term()}
  def prepare_multisig(_ \\ false) do
    get_response(:prepare_multisig, {:ok, %{multisig_info: "mock_multisig_info"}})
  end

  @doc false
  @spec make_multisig(integer(), [String.t()]) ::
          {:ok, %{address: String.t(), multisig_info: String.t()}} | {:error, term()}
  def make_multisig(_, _) do
    get_response(
      :make_multisig,
      {:ok, %{address: "mock_ms_addr", multisig_info: "mock_ms_info"}}
    )
  end

  @doc false
  @spec exchange_multisig_keys([String.t()]) :: {:ok, %{address: String.t()}} | {:error, term()}
  def exchange_multisig_keys(_) do
    get_response(:exchange_multisig_keys, {:ok, %{address: "mock_finalized_addr"}})
  end

  @doc false
  @spec describe_transfer(String.t()) :: {:ok, [map()]} | {:error, term()}
  def describe_transfer(_) do
    get_response(
      :describe_transfer,
      {:ok,
       [
         %{
           recipients: [%{address: "mock_recipient", amount: 1_000_000_000_000}],
           fee: 10_000_000,
           amount_in: 1_010_000_000,
           amount_out: 1_000_000_000_000,
           change_amount: 0,
           change_address: nil,
           unlock_time: 0
         }
       ]}
    )
  end

  @doc false
  @spec export_multisig_info() :: {:ok, %{info: String.t()}} | {:error, term()}
  def export_multisig_info do
    get_response(:export_multisig_info, {:ok, %{info: "mock_export_info"}})
  end

  @doc false
  @spec import_multisig_info([String.t()]) :: {:ok, %{n_outputs: integer()}} | {:error, term()}
  def import_multisig_info(_) do
    get_response(:import_multisig_info, {:ok, %{n_outputs: 5}})
  end

  @doc false
  @spec sign_multisig(String.t()) ::
          {:ok, %{tx_data_hex: String.t(), tx_hash_list: [String.t()]}} | {:error, term()}
  def sign_multisig(_) do
    get_response(
      :sign_multisig,
      {:ok, %{tx_data_hex: "signed_hex", tx_hash_list: ["hash1"]}}
    )
  end

  @doc false
  @spec submit_multisig(String.t()) :: {:ok, %{tx_hash_list: [String.t()]}} | {:error, term()}
  def submit_multisig(_) do
    get_response(:submit_multisig, {:ok, %{tx_hash_list: ["submitted_hash1"]}})
  end

  # --- Private Helpers ---

  defp get_response(method, default) do
    ensure_table()

    case :ets.lookup(@mock_table, method) do
      [{^method, response}] -> response
      [] -> default
    end
  end

  defp increment_counter(key) do
    ensure_table()

    case :ets.lookup(@mock_table, {:counter, key}) do
      [{{:counter, ^key}, val}] ->
        next = val + 1
        :ets.insert(@mock_table, {{:counter, key}, next})
        next

      [] ->
        :ets.insert(@mock_table, {{:counter, key}, 1})
        1
    end
  end

  defp default_transfers do
    %{
      "in" => [],
      "pending" => [],
      "pool" => []
    }
  end

  defp default_transfer(txid) do
    %{
      "txid" => txid,
      "address" => "8mock_xmr_addr",
      "amount" => 1_000_000_000_000,
      "confirmations" => 5,
      "subaddr_index" => %{"major" => 0, "minor" => 0},
      "type" => "in"
    }
  end
end
