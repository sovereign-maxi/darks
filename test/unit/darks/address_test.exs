defmodule Darks.AddressTest do
  use ExUnit.Case, async: false

  alias Darks.Address
  alias Darks.MockClient

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  describe "create/1" do
    test "returns address and index" do
      assert {:ok, %{address: address, index: index}} = Address.create()
      assert is_binary(address)
      assert is_integer(index)
    end

    test "multiple calls return different addresses" do
      {:ok, %{address: addr1, index: idx1}} = Address.create()
      {:ok, %{address: addr2, index: idx2}} = Address.create()

      assert addr1 != addr2
      assert idx2 > idx1
    end

    test "propagates client errors" do
      MockClient.set_response(:create_address, {:error, :wallet_locked})
      assert {:error, :wallet_locked} = Address.create()
    end

    test "accepts account_index parameter" do
      assert {:ok, %{address: _, index: _}} = Address.create(1)
    end
  end
end
