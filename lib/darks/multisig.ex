defmodule Darks.Multisig do
  @moduledoc """
  Monero multisig wallet operations.

  Provides a clean domain API over the multisig RPCs in `Darks.Client`.
  Each function delegates to the corresponding Client call with a
  simplified interface.
  """

  # --- Public API ---

  @doc "Prepare this wallet for multisig. Returns the multisig info string."
  @spec prepare() :: {:ok, %{multisig_info: String.t()}} | {:error, term()}
  def prepare do
    client().prepare_multisig()
  end

  @doc "Make a multisig wallet from peer info strings."
  @spec make(threshold :: pos_integer(), multisig_info :: [String.t()]) ::
          {:ok, %{address: String.t(), multisig_info: String.t()}} | {:error, term()}
  def make(threshold, multisig_info) do
    client().make_multisig(threshold, multisig_info)
  end

  @doc "Finalize the multisig wallet with peer info from the make step."
  @spec finalize(multisig_info :: [String.t()]) ::
          {:ok, %{address: String.t()}} | {:error, term()}
  def finalize(multisig_info) do
    client().finalize_multisig(multisig_info)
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
