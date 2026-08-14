defmodule Darks.TxBuilderTest do
  use ExUnit.Case, async: true

  alias Darks.TxBuilder

  @valid_address "888tNkZrPN6JsEgekjMnABU4TBzc2Dt29EPAvkRxbANsAnjyPbb3iQ1YBRk1UXcdRsiKc9dhwMVgN5S9cQUiyoogDavup3H"
  @valid_amount 1_500_000_000_000

  # --- build_payout ---

  describe "build_payout/2" do
    test "returns correct shape with valid params" do
      assert {:ok, params} = TxBuilder.build_payout(@valid_address, @valid_amount)

      assert [%{address: @valid_address, amount: @valid_amount}] = params.destinations
      assert params.priority == 1
      assert params.ring_size == 16
      assert params.do_not_relay == true
      assert params.get_tx_hex == true
    end

    test "uses default priority of 1" do
      {:ok, params} = TxBuilder.build_payout(@valid_address, @valid_amount)
      assert params.priority == 1
    end

    test "uses default ring_size of 16" do
      {:ok, params} = TxBuilder.build_payout(@valid_address, @valid_amount)
      assert params.ring_size == 16
    end

    test "sets do_not_relay to true" do
      {:ok, params} = TxBuilder.build_payout(@valid_address, @valid_amount)
      assert params.do_not_relay == true
    end

    test "sets get_tx_hex to true" do
      {:ok, params} = TxBuilder.build_payout(@valid_address, @valid_amount)
      assert params.get_tx_hex == true
    end

    test "deducts tx fee from destination output (recipient bears fee)" do
      {:ok, params} = TxBuilder.build_payout(@valid_address, @valid_amount)
      assert params.subtract_fee_from_outputs == [0]
    end
  end

  # --- build_refund ---

  describe "build_refund/2" do
    test "returns correct shape with valid params" do
      assert {:ok, params} = TxBuilder.build_refund(@valid_address, @valid_amount)

      assert [%{address: @valid_address, amount: @valid_amount}] = params.destinations
      assert params.priority == 1
      assert params.ring_size == 16
    end

    test "has same shape as build_payout" do
      {:ok, payout} = TxBuilder.build_payout(@valid_address, @valid_amount)
      {:ok, refund} = TxBuilder.build_refund(@valid_address, @valid_amount)
      assert payout == refund
    end
  end

  # --- Error Cases ---

  describe "error cases" do
    test "zero amount returns error" do
      assert {:error, :invalid_params} = TxBuilder.build_payout(@valid_address, 0)
    end

    test "negative amount returns error" do
      assert {:error, :invalid_params} = TxBuilder.build_payout(@valid_address, -100)
    end

    test "nil address returns error" do
      assert {:error, :invalid_params} = TxBuilder.build_payout(nil, @valid_amount)
    end

    test "non-binary address returns error" do
      assert {:error, :invalid_params} = TxBuilder.build_payout(12_345, @valid_amount)
    end

    test "nil amount returns error" do
      assert {:error, :invalid_params} = TxBuilder.build_payout(@valid_address, nil)
    end

    test "zero amount refund returns error" do
      assert {:error, :invalid_params} = TxBuilder.build_refund(@valid_address, 0)
    end

    test "short binary address returns :invalid_address" do
      assert {:error, :invalid_address} =
               TxBuilder.build_payout("8some_short_addr", @valid_amount)
    end

    test "address with non-Base58 characters returns :invalid_address" do
      # '0', 'O', 'I' and 'l' are excluded from the Base58 alphabet.
      bad = String.replace(@valid_address, "8", "0", global: false)
      assert {:error, :invalid_address} = TxBuilder.build_payout(bad, @valid_amount)
    end

    test "94-character address returns :invalid_address" do
      assert {:error, :invalid_address} =
               TxBuilder.build_payout(String.slice(@valid_address, 0..93), @valid_amount)
    end

    test "107-character address returns :invalid_address" do
      assert {:error, :invalid_address} =
               TxBuilder.build_payout(@valid_address <> "123456789111", @valid_amount)
    end

    test "106-character integrated address is accepted" do
      integrated = @valid_address <> "12345678911"
      assert {:ok, params} = TxBuilder.build_payout(integrated, @valid_amount)
      assert [%{address: ^integrated, amount: @valid_amount}] = params.destinations
    end
  end
end
