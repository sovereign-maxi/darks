defmodule Darks.ClientTest do
  use ExUnit.Case, async: false

  alias Darks.MockClient

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  # --- API Shape ---

  describe "API shape" do
    test "get_version/0 exists" do
      assert {:ok, %{version: _}} = MockClient.get_version()
    end

    test "get_balance/1 exists" do
      assert {:ok, %{balance: _, unlocked_balance: _}} = MockClient.get_balance(0)
    end

    test "get_transfers/1 exists" do
      assert {:ok, %{"in" => _, "pending" => _, "pool" => _}} = MockClient.get_transfers()
    end

    test "get_transfer_by_txid/1 exists" do
      assert {:ok, _} = MockClient.get_transfer_by_txid("abc123")
    end

    test "create_address/1 exists" do
      assert {:ok, %{address: _, address_index: _}} = MockClient.create_address(0)
    end

    test "get_address/1 exists" do
      assert {:ok, _} = MockClient.get_address(0)
    end

    test "get_height/0 exists" do
      assert {:ok, height} = MockClient.get_height()
      assert is_integer(height)
    end

    test "transfer/1 exists" do
      assert {:ok, %{tx_hash: _, tx_key: _, fee: _}} = MockClient.transfer(%{})
    end

    test "health_check/0 exists" do
      assert :ok = MockClient.health_check()
    end

    test "prepare_multisig/0 exists" do
      assert {:ok, %{multisig_info: _}} = MockClient.prepare_multisig()
    end

    test "make_multisig/2 exists" do
      assert {:ok, %{address: _, multisig_info: _}} = MockClient.make_multisig(2, ["info"])
    end

    test "exchange_multisig_keys/1 exists" do
      assert {:ok, %{address: _}} = MockClient.exchange_multisig_keys(["info"])
    end

    test "export_multisig_info/0 exists" do
      assert {:ok, %{info: _}} = MockClient.export_multisig_info()
    end

    test "import_multisig_info/1 exists" do
      assert {:ok, %{n_outputs: _}} = MockClient.import_multisig_info(["info"])
    end

    test "sign_multisig/1 exists" do
      assert {:ok, %{tx_data_hex: _, tx_hash_list: _}} = MockClient.sign_multisig("hex")
    end

    test "submit_multisig/1 exists" do
      assert {:ok, %{tx_hash_list: _}} = MockClient.submit_multisig("hex")
    end
  end

  # --- Configurable Responses ---

  describe "configurable responses" do
    test "set_response overrides default" do
      MockClient.set_response(:get_height, {:ok, 999})
      assert {:ok, 999} = MockClient.get_height()
    end

    test "clear_responses restores defaults" do
      MockClient.set_response(:get_height, {:ok, 999})
      MockClient.clear_responses()
      assert {:ok, 3_000_000} = MockClient.get_height()
    end
  end

  # --- Error Injection ---

  describe "error injection" do
    test "get_height returns injected error" do
      MockClient.set_response(:get_height, {:error, :connection_refused})
      assert {:error, :connection_refused} = MockClient.get_height()
    end

    test "get_balance returns injected error" do
      MockClient.set_response(:get_balance, {:error, :auth_failed})
      assert {:error, :auth_failed} = MockClient.get_balance(0)
    end

    test "transfer returns injected error" do
      MockClient.set_response(:transfer, {:error, {:rpc_error, "insufficient funds"}})
      assert {:error, {:rpc_error, "insufficient funds"}} = MockClient.transfer(%{})
    end

    test "create_address returns injected error" do
      MockClient.set_response(:create_address, {:error, :wallet_locked})
      assert {:error, :wallet_locked} = MockClient.create_address(0)
    end
  end

  # --- Address Index Counter ---

  describe "create_address uniqueness" do
    test "increments address index on each call" do
      {:ok, %{address_index: idx1}} = MockClient.create_address(0)
      {:ok, %{address_index: idx2}} = MockClient.create_address(0)
      assert idx2 > idx1
    end
  end
end
