defmodule Darks.Address do
  @moduledoc """
  Monero subaddress generation via wallet RPC.

  Subaddresses are cryptographically unlinkable to the main wallet
  address on-chain, providing privacy for deposit attribution.

  Stateless — GenServer wrapping is the application's responsibility.
  """

  @doc "Create a new subaddress in the given account."
  @spec create(account_index :: non_neg_integer()) ::
          {:ok, %{address: String.t(), index: non_neg_integer()}} | {:error, term()}
  def create(account_index \\ 0)
      when is_integer(account_index) and account_index >= 0 do
    case client().create_address(account_index) do
      {:ok, %{address: address, address_index: index}} ->
        {:ok, %{address: address, index: index}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp client do
    Application.get_env(:darks, :client, Darks.Client)
  end
end
