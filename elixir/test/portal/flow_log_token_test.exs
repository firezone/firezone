defmodule Portal.FlowLogTokenTest do
  use Portal.DataCase, async: true

  import Portal.AccountFixtures
  import Ecto.Query
  import Portal.FlowLogFixtures
  alias Portal.FlowLogToken

  describe "mint/3 and verify/1" do
    setup do
      %{account: account_fixture()}
    end

    test "round-trips the attribution claims", %{account: account} do
      attrs = flow_log_token_claims()
      expires_at = DateTime.add(DateTime.utc_now(), 3600, :second)

      token = FlowLogToken.mint(account, attrs, expires_at)

      assert {:ok, claims, _account} = FlowLogToken.verify(token)
      assert claims["account_id"] == account.id

      for {k, v} <- attrs do
        assert claims[k] == v
      end
    end

    test "stamps exp as the authorization expiry plus a 30 day grace window", %{account: account} do
      expires_at = DateTime.add(DateTime.utc_now(), 3600, :second)
      token = FlowLogToken.mint(account, flow_log_token_claims(), expires_at)

      assert {:ok, claims, _account} = FlowLogToken.verify(token)
      assert claims["exp"] == DateTime.to_unix(expires_at) + 2_592_000
    end

    test "only the known attribution claims are signed", %{account: account} do
      token =
        FlowLogToken.mint(
          account,
          flow_log_token_claims(%{"injected" => "nope"}),
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {:ok, claims, _account} = FlowLogToken.verify(token)
      refute Map.has_key?(claims, "injected")
    end

    test "rejects an expired token", %{account: account} do
      token =
        FlowLogToken.mint(
          account,
          flow_log_token_claims(),
          DateTime.add(DateTime.utc_now(), -40 * 86_400, :second)
        )

      assert {:error, :expired} = FlowLogToken.verify(token)
    end

    test "rejects a token signed with the wrong key", %{account: account} do
      impostor = %{account | ingest_signing_key: :crypto.strong_rand_bytes(32)}

      token =
        FlowLogToken.mint(
          impostor,
          flow_log_token_claims(),
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {:error, :invalid} = FlowLogToken.verify(token)
    end

    test "rejects a tampered token", %{account: account} do
      token =
        FlowLogToken.mint(
          account,
          flow_log_token_claims(),
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {:error, :invalid} = FlowLogToken.verify(token <> "x")
    end
  end

  describe "verify/1 with a cached account" do
    test "verifies with a changed signing key once the cached key fails" do
      account = account_fixture()
      expires_at = DateTime.add(DateTime.utc_now(), 3600, :second)

      assert {:ok, _claims, _account} =
               account
               |> FlowLogToken.mint(flow_log_token_claims(), expires_at)
               |> FlowLogToken.verify()

      new_key = :crypto.strong_rand_bytes(32)

      {1, _} =
        from(a in Portal.Account, where: a.id == ^account.id)
        |> Portal.Safe.unscoped()
        |> Portal.Safe.update_all(set: [ingest_signing_key: new_key])

      token =
        FlowLogToken.mint(
          %{account | ingest_signing_key: new_key},
          flow_log_token_claims(),
          expires_at
        )

      assert {:ok, _claims, %Portal.Account{ingest_signing_key: ^new_key}} =
               FlowLogToken.verify(token)
    end
  end

  describe "verify/1 edge cases" do
    test "rejects an unknown account" do
      account = %Portal.Account{
        id: Ecto.UUID.generate(),
        ingest_signing_key: :crypto.strong_rand_bytes(32)
      }

      token =
        FlowLogToken.mint(
          account,
          flow_log_token_claims(),
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {:error, :unknown_account} = FlowLogToken.verify(token)
    end

    test "rejects a malformed token" do
      assert {:error, :malformed} = FlowLogToken.verify("not-a-jwt")
      assert {:error, :malformed} = FlowLogToken.verify(nil)
      assert {:error, :malformed} = FlowLogToken.verify(123)
    end

    test "rejects a token presenting a different algorithm" do
      account = account_fixture()

      forged =
        account.ingest_signing_key
        |> JOSE.JWK.from_oct()
        |> JOSE.JWT.sign(%{"alg" => "HS512"}, %{
          "account_id" => account.id,
          "exp" => 9_999_999_999
        })
        |> JOSE.JWS.compact()
        |> elem(1)

      assert {:error, :invalid} = FlowLogToken.verify(forged)
    end
  end

  describe "unverified_account_id/1" do
    test "returns the account_id claim without verifying the token" do
      account = %Portal.Account{
        id: Ecto.UUID.generate(),
        ingest_signing_key: :crypto.strong_rand_bytes(32)
      }

      token =
        FlowLogToken.mint(
          account,
          flow_log_token_claims(),
          DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert FlowLogToken.unverified_account_id(token) == account.id
    end

    test "returns nil for a token without a UUID account_id" do
      token =
        :crypto.strong_rand_bytes(32)
        |> JOSE.JWK.from_oct()
        |> JOSE.JWT.sign(%{"alg" => "HS256"}, %{"account_id" => "not-a-uuid"})
        |> JOSE.JWS.compact()
        |> elem(1)

      assert FlowLogToken.unverified_account_id(token) == nil
      assert FlowLogToken.unverified_account_id("not-a-jwt") == nil
      assert FlowLogToken.unverified_account_id(nil) == nil
    end
  end
end
