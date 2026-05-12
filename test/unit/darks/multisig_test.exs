defmodule Darks.MultisigTest do
  use ExUnit.Case, async: false

  alias Darks.MockClient
  alias Darks.Multisig

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  # --- Delegation ---

  describe "prepare/0" do
    test "returns multisig info" do
      assert {:ok, %{multisig_info: info}} = Multisig.prepare()
      assert is_binary(info)
    end

    test "propagates errors" do
      MockClient.set_response(:prepare_multisig, {:error, :wallet_not_ready})
      assert {:error, :wallet_not_ready} = Multisig.prepare()
    end
  end

  describe "make/2" do
    test "returns address and multisig info" do
      assert {:ok, %{address: addr, multisig_info: info}} = Multisig.make(2, ["peer_info"])
      assert is_binary(addr)
      assert is_binary(info)
    end

    test "propagates errors" do
      MockClient.set_response(:make_multisig, {:error, :invalid_threshold})
      assert {:error, :invalid_threshold} = Multisig.make(2, ["info"])
    end
  end

  describe "exchange_keys/1" do
    test "returns finalized address" do
      assert {:ok, %{address: addr}} = Multisig.exchange_keys(["peer_info"])
      assert is_binary(addr)
    end

    test "propagates errors" do
      MockClient.set_response(:exchange_multisig_keys, {:error, :already_finalized})
      assert {:error, :already_finalized} = Multisig.exchange_keys(["info"])
    end
  end

  describe "export_info/0" do
    test "returns exported info" do
      assert {:ok, %{info: info}} = Multisig.export_info()
      assert is_binary(info)
    end

    test "propagates errors" do
      MockClient.set_response(:export_multisig_info, {:error, :not_multisig})
      assert {:error, :not_multisig} = Multisig.export_info()
    end
  end

  describe "import_info/1" do
    test "returns output count" do
      assert {:ok, %{n_outputs: n}} = Multisig.import_info(["peer_info"])
      assert is_integer(n)
    end

    test "propagates errors" do
      MockClient.set_response(:import_multisig_info, {:error, :invalid_info})
      assert {:error, :invalid_info} = Multisig.import_info(["bad"])
    end
  end

  describe "sign/1" do
    test "returns signed hex and hash list" do
      assert {:ok, %{tx_data_hex: hex, tx_hash_list: hashes}} = Multisig.sign("tx_hex")
      assert is_binary(hex)
      assert is_list(hashes)
    end

    test "propagates errors" do
      MockClient.set_response(:sign_multisig, {:error, :not_enough_signers})
      assert {:error, :not_enough_signers} = Multisig.sign("hex")
    end
  end

  describe "submit/1" do
    test "returns submitted hash list" do
      assert {:ok, %{tx_hash_list: hashes}} = Multisig.submit("signed_hex")
      assert is_list(hashes)
    end

    test "propagates errors" do
      MockClient.set_response(:submit_multisig, {:error, :double_spend})
      assert {:error, :double_spend} = Multisig.submit("hex")
    end
  end
end
