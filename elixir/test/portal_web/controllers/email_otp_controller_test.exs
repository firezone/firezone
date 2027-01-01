defmodule PortalWeb.EmailOTPControllerTest do
  use PortalWeb.ConnCase, async: true

  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.AuthProviderFixtures

  setup do
    Portal.Config.put_env_override(:outbound_email_adapter_configured?, true)
    account = account_fixture()
    provider = email_otp_provider_fixture(account: account, context: :clients_and_portal)

    {:ok, account: account, provider: provider}
  end

  defp get_cookie(conn) do
    conn
    |> then(&Plug.Test.recycle_cookies(build_conn(), &1))
    |> Map.put(:secret_key_base, PortalWeb.Endpoint.config(:secret_key_base))
    |> PortalWeb.Cookie.EmailOTP.fetch()
  end

  describe "sign_in/2" do
    test "redirects with error when account does not exist", %{conn: conn} do
      conn =
        post(conn, ~p"/nonexistent-account/sign_in/email_otp/#{Ecto.UUID.generate()}", %{
          "email" => %{"email" => "test@example.com"}
        })

      assert redirected_to(conn) == ~p"/nonexistent-account"
      assert flash(conn, :error) =~ "You may not use this method to sign in"
    end

    test "redirects with error when provider does not exist", %{
      conn: conn,
      account: account
    } do
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{Ecto.UUID.generate()}", %{
          "email" => %{"email" => "test@example.com"}
        })

      assert redirected_to(conn) == ~p"/#{account.id}"
      assert flash(conn, :error) =~ "You may not use this method to sign in"
    end

    test "redirects with error when provider is disabled", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      provider
      |> Ecto.Changeset.change(is_disabled: true)
      |> Portal.Repo.update!()

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => "test@example.com"}
        })

      assert redirected_to(conn) == ~p"/#{account.id}"
      assert flash(conn, :error) =~ "You may not use this method to sign in"
    end

    test "sets cookie with dummy passcode_id when email does not exist", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      nonexistent_email = "nonexistent@example.com"

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => nonexistent_email}
        })

      # Should still redirect to verify page (no oracle)
      assert redirected_to(conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      # Cookie should be set with email and dummy passcode_id (no oracle)
      cookie = get_cookie(conn)
      assert cookie.email == nonexistent_email
      assert {:ok, _} = Ecto.UUID.cast(cookie.passcode_id)
    end

    test "sets cookie with real passcode_id when email exists", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Should redirect to verify page
      assert redirected_to(conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      # Verify the cookie contains the email and a real passcode_id
      cookie = get_cookie(conn)
      assert cookie.email == actor.email
      assert {:ok, _} = Ecto.UUID.cast(cookie.passcode_id)

      # Email should have been sent
      assert_received {:email, email}
      assert email.to == [{"", actor.email}]
    end

    test "sends email for account_user with allow_email_otp_sign_in", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      assert redirected_to(conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      # Cookie should be set with real passcode_id
      cookie = get_cookie(conn)
      assert cookie.email == actor.email
      assert {:ok, _} = Ecto.UUID.cast(cookie.passcode_id)

      # Email should have been sent
      assert_received {:email, email}
      assert email.to == [{"", actor.email}]
    end

    test "rate limits eligible and unknown addresses identically", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      unknown_email = "unknown-#{Ecto.UUID.generate()}@example.com"

      on_exit(fn ->
        Portal.Mailer.RateLimiter.reset_rate_limit({:sign_in_link, actor.email})
        Portal.Mailer.RateLimiter.reset_rate_limit({:sign_in_link, unknown_email})
      end)

      for _ <- 1..3 do
        conn =
          post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
            "email" => %{"email" => actor.email}
          })

        assert flash(conn, :error) == nil
        assert_received {:email, email}
        assert email.to == [{"", actor.email}]
      end

      rate_limited_conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      assert flash(rate_limited_conn, :error) ==
               "You're attempting to do that too quickly. Wait a few minutes and try again."

      refute_received {:email, _}

      for _ <- 1..3 do
        conn =
          post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
            "email" => %{"email" => unknown_email}
          })

        assert flash(conn, :error) == nil
      end

      unknown_email_conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => unknown_email}
        })

      assert rate_limited_conn.status == unknown_email_conn.status
      assert flash(rate_limited_conn, :error) == flash(unknown_email_conn, :error)

      assert redirected_to(rate_limited_conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      refute_received {:email, _}
    end

    test "rate limits all letter case and whitespace forms of an address together", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      on_exit(fn ->
        Portal.Mailer.RateLimiter.reset_rate_limit({:sign_in_link, actor.email})
      end)

      [local, domain] = String.split(actor.email, "@")

      for email <- [
            actor.email,
            String.upcase(actor.email),
            local <> "@" <> String.upcase(domain)
          ] do
        conn =
          post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
            "email" => %{"email" => email}
          })

        assert flash(conn, :error) == nil
        assert_received {:email, sent}
        assert sent.to == [{"", actor.email}]
      end

      for email <- [String.capitalize(actor.email), " #{actor.email} "] do
        conn =
          post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
            "email" => %{"email" => email}
          })

        assert flash(conn, :error) ==
                 "You're attempting to do that too quickly. Wait a few minutes and try again."
      end

      refute_received {:email, _}
    end

    test "clears the rate limit for every letter case form after a sign in", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      on_exit(fn ->
        Portal.Mailer.RateLimiter.reset_rate_limit({:sign_in_link, actor.email})
      end)

      sign_in_path = ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"
      upcased_email = String.upcase(actor.email)

      for _ <- 1..2 do
        post(conn, sign_in_path, %{"email" => %{"email" => actor.email}})
        assert_received {:email, _}
      end

      conn = post(conn, sign_in_path, %{"email" => %{"email" => upcased_email}})
      assert_received {:email, email}
      code = extract_code_from_email(email)

      verified_conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{"secret" => code})

      assert redirected_to(verified_conn) =~ "/sites"

      for _ <- 1..3 do
        conn = post(build_conn(), sign_in_path, %{"email" => %{"email" => actor.email}})
        assert flash(conn, :error) == nil
        assert_received {:email, _}
      end
    end

    # Note: This scenario shouldn't be possible in practice because a DB constraint
    # prevents api_client actors from having emails, but we test for defense in depth.
    test "does not send email for api_client actor type", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor = actor_fixture(type: :api_client, account: account)
      email = "api_client_#{actor.id}@example.com"

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => email}
        })

      # Should still redirect to verify page (no oracle)
      assert redirected_to(conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      # Cookie should still be set with dummy passcode_id (no oracle)
      cookie = get_cookie(conn)
      assert cookie.email == email
      assert {:ok, _} = Ecto.UUID.cast(cookie.passcode_id)

      # No email should have been sent
      refute_received {:email, _}
    end

    # Note: This scenario shouldn't be possible in practice because a DB constraint
    # prevents service_account actors from having emails, but we test for defense in depth.
    test "does not send email for service_account actor type", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor = actor_fixture(type: :service_account, account: account)
      email = "service_account_#{actor.id}@example.com"

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => email}
        })

      # Should still redirect to verify page (no oracle)
      assert redirected_to(conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      # Cookie should still be set with dummy passcode_id (no oracle)
      cookie = get_cookie(conn)
      assert cookie.email == email
      assert {:ok, _} = Ecto.UUID.cast(cookie.passcode_id)

      # No email should have been sent
      refute_received {:email, _}
    end

    test "does not send email for actor without allow_email_otp_sign_in", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: false
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Should still redirect to verify page (no oracle)
      assert redirected_to(conn) =~
               ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      # Cookie should still be set with dummy passcode_id (no oracle)
      cookie = get_cookie(conn)
      assert cookie.email == actor.email
      assert {:ok, _} = Ecto.UUID.cast(cookie.passcode_id)

      # No email should have been sent
      refute_received {:email, _}
    end
  end

  describe "verify/2 POST" do
    test "redirects with error when cookie is missing", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => "123456"
        })

      assert redirected_to(conn) == ~p"/#{account.id}"
      assert flash(conn, :error) =~ "missing or expired"
    end

    test "redirects with error when code is invalid", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # First, initiate sign-in to get a valid cookie
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Now try to verify with wrong code
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => "wrong1"
        })

      assert redirected_to(conn) =~ ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"
      assert flash(conn, :error) =~ "invalid or expired"
    end

    test "redirects with error when passcode_id does not exist", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      # Set up cookie with a fake passcode_id and actor_id
      cookie = %PortalWeb.Cookie.EmailOTP{
        actor_id: Ecto.UUID.generate(),
        passcode_id: Ecto.UUID.generate(),
        email: "test@example.com",
        context_type: :portal
      }

      conn =
        conn
        |> PortalWeb.Cookie.EmailOTP.put(cookie)
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => "123456"
        })

      assert redirected_to(conn) =~ ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"
      assert flash(conn, :error) =~ "invalid or expired"
    end

    test "redirects with error when actor is disabled", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in to get a valid cookie and passcode
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Disable the actor
      actor
      |> Ecto.Changeset.change(is_disabled: true)
      |> Portal.Repo.update!()

      # Try to verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      assert redirected_to(conn) =~ ~p"/#{account.id}"
      # Actor no longer has allow_email_otp_sign_in (due to being disabled)
      assert flash(conn, :error) =~ "The sign in code is invalid or expired."
    end

    test "redirects with error when actor no longer has allow_email_otp_sign_in", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in to get a valid cookie and passcode
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Remove allow_email_otp_sign_in
      actor
      |> Ecto.Changeset.change(allow_email_otp_sign_in: false)
      |> Portal.Repo.update!()

      # Try to verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      assert redirected_to(conn) =~ ~p"/#{account.id}"
      # Actor no longer allowed to use email OTP sign-in
      assert flash(conn, :error) =~ "The sign in code is invalid or expired."
    end

    test "redirects with error when provider is disabled", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in to get a valid cookie and passcode
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Disable the provider
      provider
      |> Ecto.Changeset.change(is_disabled: true)
      |> Portal.Repo.update!()

      # Try to verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      assert redirected_to(conn) == ~p"/#{account.id}"
      assert flash(conn, :error) =~ "You may not use this method to sign in"
    end

    test "redirects with error when code is already used", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in to get a valid cookie and passcode
      sign_in_conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      verify = fn ->
        sign_in_conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })
      end

      assert redirected_to(verify.()) =~ "/sites"

      # The same cookie and code again, as an attacker who captured both would send
      conn = verify.()

      assert redirected_to(conn) =~ ~p"/#{account.id}"
      refute redirected_to(conn) =~ "/sites"
      assert flash(conn, :error) =~ "The sign in code is invalid or expired."
    end

    test "rejects portal sign-in when provider context is clients_only", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      provider
      |> Ecto.Changeset.change(context: :clients_only)
      |> Portal.Repo.update!()

      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      assert_received {:email, email}
      code = extract_code_from_email(email)

      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      assert redirected_to(conn) == ~p"/#{account.id}"

      assert flash(conn, :error) ==
               "This authentication method is not available for your sign-in context."
    end

    test "rejects GUI client sign-in when provider context is portal_only", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      provider
      |> Ecto.Changeset.change(context: :portal_only)
      |> Portal.Repo.update!()

      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      assert_received {:email, email}
      code = extract_code_from_email(email)

      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      assert redirected_to(conn) == ~p"/#{account.id}"

      assert flash(conn, :error) ==
               "This authentication method is not available for your sign-in context."
    end

    test "rejects headless client sign-in when provider context is portal_only", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      provider
      |> Ecto.Changeset.change(context: :portal_only)
      |> Portal.Repo.update!()

      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "headless-client",
          "state" => "test-state"
        })

      assert_received {:email, email}
      code = extract_code_from_email(email)

      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "headless-client",
          "state" => "test-state"
        })

      assert redirected_to(conn) == ~p"/#{account.id}"

      assert flash(conn, :error) ==
               "This authentication method is not available for your sign-in context."
    end

    test "rejects verification when its context differs from the initiated sign-in", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      assert_received {:email, email}
      code = extract_code_from_email(email)

      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      assert redirected_to(conn) == ~p"/#{account.id}"

      assert flash(conn, :error) ==
               "This authentication method is not available for your sign-in context."
    end

    test "successfully authenticates admin user in browser context", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      # Should redirect to portal - goes to sites page
      assert redirected_to(conn) =~ "/sites"

      # Cookie should be cleared after successful verification
      assert get_cookie(conn) == nil
    end

    test "accepts a code after another sign in is started for the same email", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      on_exit(fn ->
        Portal.Mailer.RateLimiter.reset_rate_limit({:sign_in_link, actor.email})
      end)

      sign_in_path = ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"

      conn = post(conn, sign_in_path, %{"email" => %{"email" => actor.email}})
      assert_received {:email, email}
      code = extract_code_from_email(email)

      other_conn = post(build_conn(), sign_in_path, %{"email" => %{"email" => actor.email}})
      assert redirected_to(other_conn) =~ sign_in_path
      assert_received {:email, _}

      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      assert redirected_to(conn) =~ "/sites"
    end

    test "successfully authenticates account_user in client context", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in with client context
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify with client context
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Client context renders the client_redirect page (200) with a meta redirect
      assert conn.status == 200
      assert conn.resp_body =~ "client_redirect"

      # Email OTP cookie should be cleared
      assert get_cookie(conn) == nil
    end

    test "a gui-client sign-in with a nonce hash gives a token that needs the nonce", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor = actor_fixture(account: account, allow_email_otp_sign_in: true)
      nonce_hash = Portal.Crypto.hash(:sha256, "test-nonce")
      params = %{"as" => "gui-client", "state" => "test-state", "nonce_hash" => nonce_hash}

      conn =
        post(
          conn,
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}",
          Map.put(params, "email", %{"email" => actor.email})
        )

      assert_received {:email, email}
      code = extract_code_from_email(email)

      conn =
        conn
        |> recycle_with_cookie()
        |> post(
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify",
          Map.put(params, "secret", code)
        )

      fragment = client_auth_fragment(conn)
      context = Portal.SubjectFixtures.build_context(type: :client)

      assert {:ok, _token} = Portal.Authentication.use_token("test-nonce" <> fragment, context)
      assert {:error, :invalid_token} = Portal.Authentication.use_token(fragment, context)
    end

    test "rejects a gui-client sign-in without a nonce", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor = actor_fixture(account: account, allow_email_otp_sign_in: true)
      params = %{"as" => "gui-client", "state" => "test-state"}

      conn =
        post(
          conn,
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}",
          Map.put(params, "email", %{"email" => actor.email})
        )

      assert_received {:email, email}
      code = extract_code_from_email(email)

      conn =
        conn
        |> recycle_with_cookie()
        |> post(
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify",
          Map.put(params, "secret", code)
        )

      refute conn.status == 200 and conn.resp_body =~ "client_redirect"
      refute Repo.exists?(Portal.DeviceToken)
    end

    test "successfully authenticates admin user in gui-client context", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in with gui-client context
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "gui-client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify with gui-client context
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "gui-client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # gui-client context renders the client_redirect page (200)
      assert conn.status == 200
      assert conn.resp_body =~ "client_redirect"

      # Email OTP cookie should be cleared
      assert get_cookie(conn) == nil
    end

    test "successfully authenticates admin user in headless-client context", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in with headless-client context
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "headless-client",
          "state" => "test-state"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify with headless-client context
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "headless-client",
          "state" => "test-state"
        })

      # Headless client context renders the token display page (200)
      assert conn.status == 200
      assert conn.resp_body =~ "token-value"
      assert conn.resp_body =~ "Copy to clipboard"
      assert conn.resp_body =~ actor.name
      assert conn.resp_body =~ "FIREZONE_API_URL=ws://localhost:13001/"

      # Email OTP cookie should be cleared
      assert get_cookie(conn) == nil
    end

    test "successfully authenticates account_user in headless-client context", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in with headless-client context
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "headless-client",
          "state" => "test-state"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify with headless-client context
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "headless-client",
          "state" => "test-state"
        })

      # Headless client context renders the token display page (200)
      assert conn.status == 200
      assert conn.resp_body =~ "Copy to clipboard"

      # Email OTP cookie should be cleared
      assert get_cookie(conn) == nil
    end

    test "rejects account_user in browser context (portal requires admin)", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in in browser context (no as=client)
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify in browser context
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      # Should be rejected - account_user can't access portal
      assert redirected_to(conn) == ~p"/#{account.id}"
      assert flash(conn, :error) =~ "admin privileges"
    end

    test "rejects client sign-in when account has exceeded user limits", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Set limit exceeded flag on the account
      update_account(account, %{users_limit_exceeded: true})

      # Try to verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      assert redirected_to(conn) =~ "/#{account.id}"
      assert flash(conn, :error) =~ "exceeding billing limits"
    end

    test "allows gui-client sign-in when account has exceeded monthly active users limits (soft limit)",
         %{
           conn: conn,
           account: account,
           provider: provider
         } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "gui-client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Set limit exceeded flag on the account (seats_limit_exceeded is used for monthly active users)
      update_account(account, %{seats_limit_exceeded: true})

      # Try to verify - sign-in should still succeed since seats is a soft limit
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "gui-client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      assert conn.status == 200
      assert conn.resp_body =~ "client_redirect"
    end

    test "rejects headless-client sign-in when account has exceeded user limits", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "headless-client",
          "state" => "test-state"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Set multiple limit exceeded flags including users
      update_account(account, %{users_limit_exceeded: true, sites_limit_exceeded: true})

      # Try to verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "headless-client",
          "state" => "test-state"
        })

      assert redirected_to(conn) =~ "/#{account.id}"
      assert flash(conn, :error) =~ "exceeding billing limits"
    end

    test "allows client sign-in when account warning does not include user limits", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email},
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Set a limit flag that doesn't include users or seats
      update_account(account, %{sites_limit_exceeded: true})

      # Try to verify
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code,
          "as" => "client",
          "state" => "test-state",
          "nonce" => "test-nonce"
        })

      # Should be allowed - sites warning doesn't block client auth
      assert conn.status == 200
      assert conn.resp_body =~ "client_redirect"
    end

    test "allows portal sign-in when account has exceeded user limits", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Set limit exceeded flag on the account
      update_account(account, %{users_limit_exceeded: true})

      # Try to verify in portal context
      conn =
        conn
        |> recycle_with_cookie()
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      # Portal sign-in should still be allowed so admins can manage billing
      assert redirected_to(conn) =~ "/sites"
    end
  end

  describe "verify/2 GET" do
    test "redirects with error when cookie is missing", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      conn =
        get(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => "123456"
        })

      assert redirected_to(conn) == ~p"/#{account.id}"
      assert flash(conn, :error) =~ "missing or expired"
    end

    test "successfully authenticates via GET with valid code", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Get the code from the email
      assert_received {:email, email}
      code = extract_code_from_email(email)

      # Verify via GET (as if clicking link in email)
      conn =
        conn
        |> recycle_with_cookie()
        |> get(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => code
        })

      # Should redirect to portal - goes to sites page
      assert redirected_to(conn) =~ "/sites"
    end

    test "redirects with error when code is invalid via GET", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      # Initiate sign-in
      conn =
        post(conn, ~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      # Verify via GET with wrong code
      conn =
        conn
        |> recycle_with_cookie()
        |> get(~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify", %{
          "secret" => "wrong1"
        })

      assert redirected_to(conn) =~ ~p"/#{account.id}/sign_in/email_otp/#{provider.id}"
      assert flash(conn, :error) =~ "invalid or expired"
    end
  end

  describe "verify/2 to confirm a sensitive change" do
    setup %{account: account, provider: provider, conn: conn} do
      actor =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      conn = authorize_conn_with_provider(conn, actor, provider)
      [previous_session] = Portal.Repo.all(Portal.PortalSession)

      %{actor: actor, conn: conn, previous_session: previous_session}
    end

    test "replaces the session and returns to the change", %{
      conn: conn,
      account: account,
      provider: provider,
      actor: actor,
      previous_session: previous_session
    } do
      params = %{"as" => "reauth", "redirect_to" => ~p"/#{account}/settings/dns/edit"}

      conn =
        post(
          conn,
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}",
          Map.put(params, "email", %{"email" => actor.email})
        )

      assert_received {:email, email}

      conn =
        conn
        |> recycle_with_cookie()
        |> post(
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify",
          Map.put(params, "secret", extract_code_from_email(email))
        )

      assert redirected_to(conn) == params["redirect_to"]
      assert [session] = Portal.Repo.all(Portal.PortalSession)
      assert session.id != previous_session.id
      assert session.actor_id == actor.id
    end

    test "refuses another admin", %{
      conn: conn,
      account: account,
      provider: provider,
      previous_session: previous_session
    } do
      other =
        actor_fixture(
          type: :account_admin_user,
          account: account,
          allow_email_otp_sign_in: true
        )

      params = %{"as" => "reauth", "redirect_to" => ~p"/#{account}/settings/dns/edit"}

      conn =
        post(
          conn,
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}",
          Map.put(params, "email", %{"email" => other.email})
        )

      assert_received {:email, email}

      conn =
        conn
        |> recycle_with_cookie()
        |> post(
          ~p"/#{account.id}/sign_in/email_otp/#{provider.id}/verify",
          Map.put(params, "secret", extract_code_from_email(email))
        )

      assert redirected_to(conn) == ~p"/#{account.id}/sign_in?#{params}"
      assert flash(conn, :error) == PortalWeb.Reauthentication.actor_mismatch_message()
      assert Portal.Repo.all(Portal.PortalSession) == [previous_session]
    end
  end

  defp recycle_with_cookie(conn) do
    # Ensure response is sent before recycling cookies
    conn =
      if conn.state == :sent do
        conn
      else
        Plug.Conn.send_resp(conn, 200, "")
      end

    conn
    |> then(&Plug.Test.recycle_cookies(build_conn(), &1))
    |> Map.put(:secret_key_base, PortalWeb.Endpoint.config(:secret_key_base))
    |> Plug.Conn.fetch_cookies(encrypted: ["email_otp"])
  end

  # Helper to extract the OTP code from the email
  defp extract_code_from_email(email) do
    # The code is on its own line after "Copy and paste..."
    # It's 6 characters, URL-friendly (lowercase alphanumeric)
    case Regex.run(~r/\n([a-z0-9]{6})\n/, email.text_body) do
      [_, code] -> code
      _ -> raise "Could not extract code from email: #{email.text_body}"
    end
  end

  describe "malformed input" do
    test "rejects a verification code that is not a string", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      conn = get(conn, "/#{account.id}/sign_in/email_otp/#{provider.id}/verify?secret[]=1")

      assert redirected_to(conn) =~ account.id
    end

    test "sends the code without a User-Agent header", %{
      conn: conn,
      account: account,
      provider: provider
    } do
      actor = actor_fixture(type: :account_admin_user, account: account)

      conn =
        conn
        |> delete_req_header("user-agent")
        |> post(~p"/#{account.id}/sign_in/email_otp/#{provider.id}", %{
          "email" => %{"email" => actor.email}
        })

      assert redirected_to(conn) =~ account.id
    end

    test "ignores sign-in parameters that are not strings", %{conn: conn, account: account} do
      conn = get(conn, "/#{account.id}/sign_in?state[a]=1&redirect_to[]=x")

      html = html_response(conn, 200)
      refute html =~ ~s(name="state")
    end
  end
end
