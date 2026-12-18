defmodule PortalWeb.EmailOTPController do
  @moduledoc """
  Controller for handling email OTP authentication.
  """
  use PortalWeb, :controller

  alias Portal.Authentication
  alias __MODULE__.Database
  alias PortalWeb.Session.Redirector

  require Logger

  @constant_execution_time Application.compile_env(:portal, :constant_execution_time, 3000)

  @spec sign_in(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def sign_in(
        conn,
        %{
          "account_id_or_slug" => account_id_or_slug,
          "auth_provider_id" => auth_provider_id,
          "email" => %{"email" => email}
        } = params
      )
      when is_binary(email) do
    context_type = context_type(params)

    with {:ok, account} <- PortalWeb.Accounts.fetch_by_id_or_slug(account_id_or_slug),
         {:ok, _provider} <- Database.fetch_provider_by_id(account, auth_provider_id) do
      conn = maybe_send_email_otp(conn, account, email, params, auth_provider_id, context_type)

      redirect_params = sanitize(params)

      conn
      |> maybe_put_resent_flash(params)
      |> redirect(
        to: ~p"/#{account_id_or_slug}/sign_in/email_otp/#{auth_provider_id}?#{redirect_params}"
      )
    else
      error ->
        handle_error(conn, error, params)
    end
  end

  def sign_in(conn, params) do
    Logger.info("Invalid request parameters", params: params)
    handle_error(conn, :invalid_params, params)
  end

  @spec verify(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def verify(conn, %{"secret" => entered_code} = params) when is_binary(entered_code) do
    result =
      Portal.Timing.execute_with_constant_time(
        fn -> do_verify(conn, params, String.downcase(entered_code)) end,
        @constant_execution_time
      )

    handle_verify_result(conn, result, params)
  end

  def verify(conn, params) do
    Logger.info("Invalid request parameters", params: params)
    handle_error(conn, :invalid_params, params)
  end

  defp do_verify(conn, params, entered_code) do
    %{"account_id_or_slug" => account_id_or_slug, "auth_provider_id" => auth_provider_id} = params
    context_type = context_type(params)

    with {:ok, actor_id, passcode_id, email, initiated_context_type} <- fetch_state(conn),
         :ok <- validate_initiated_context(initiated_context_type, context_type),
         {:ok, account} <- PortalWeb.Accounts.fetch_by_id_or_slug(account_id_or_slug),
         {:ok, provider} <- Database.fetch_provider_by_id(account, auth_provider_id),
         false <- client_sign_in_restricted?(account, context_type),
         false <- client_seat_restricted?(account, actor_id, context_type),
         {:ok, passcode} <-
           Authentication.verify_one_time_passcode(
             account.id,
             actor_id,
             passcode_id,
             entered_code
           ),
         :ok <- check_admin(passcode.actor, context_type),
         :ok <- Portal.AuthProvider.validate_context(provider, context_type),
         {:ok, session_or_token} <-
           create_session_or_token(conn, passcode.actor, provider, params) do
      {:ok,
       %{
         account: account,
         actor: passcode.actor,
         session_or_token: session_or_token,
         email: email
       }}
    end
  end

  defp handle_verify_result(conn, {:ok, result}, params) do
    context_type = context_type(params)

    conn =
      conn
      |> PortalWeb.Cookie.EmailOTP.delete()
      |> PortalWeb.Cookie.LastUsedProvider.put(params["auth_provider_id"])

    :ok = Portal.Mailer.RateLimiter.reset_rate_limit(rate_limit_key(result.email))
    signed_in(conn, context_type, result.account, result.actor, result.session_or_token, params)
  end

  defp handle_verify_result(conn, error, params) do
    handle_error(conn, error, params)
  end

  defp fetch_state(conn) do
    case PortalWeb.Cookie.EmailOTP.fetch(conn) do
      %PortalWeb.Cookie.EmailOTP{
        actor_id: actor_id,
        passcode_id: passcode_id,
        email: email,
        context_type: context_type
      } ->
        {:ok, actor_id, passcode_id, email, context_type}

      nil ->
        :error
    end
  end

  defp maybe_send_email_otp(conn, account, email, params, auth_provider_id, context_type) do
    {actor_id, passcode_id, error} =
      Portal.Timing.execute_with_constant_time(
        fn ->
          # Apply recipient throttling before the actor lookup so its public
          # feedback cannot reveal whether the address belongs to an eligible actor.
          with :ok <- rate_limit_email_otp(email),
               {:ok, actor} <- Database.fetch_actor_by_email(account, email),
               {:ok, otp} <- Authentication.create_one_time_passcode(account, actor),
               {:ok, _} <- send_email_otp(conn, actor, otp.code, auth_provider_id, params) do
            {actor.id, otp.id, nil}
          else
            {:error, :rate_limited} ->
              Logger.info("Email OTP sign-in rate limited",
                account_slug: account.slug,
                auth_provider_id: auth_provider_id
              )

              {Ecto.UUID.generate(), Ecto.UUID.generate(), :rate_limited}

            error ->
              Logger.info("Email OTP sign-in email not sent",
                account_slug: account.slug,
                auth_provider_id: auth_provider_id,
                error: inspect(error)
              )

              # Generate dummy IDs to prevent oracle attacks
              {Ecto.UUID.generate(), Ecto.UUID.generate(), nil}
          end
        end,
        @constant_execution_time
      )

    cookie = %PortalWeb.Cookie.EmailOTP{
      actor_id: actor_id,
      passcode_id: passcode_id,
      email: email,
      context_type: context_type
    }

    conn = PortalWeb.Cookie.EmailOTP.put(conn, cookie)

    case error do
      :rate_limited ->
        put_flash(
          conn,
          :error,
          "You're attempting to do that too quickly. Wait a few minutes and try again."
        )

      _ ->
        conn
    end
  end

  defp rate_limit_email_otp(email) do
    case Portal.Mailer.RateLimiter.rate_limit(
           rate_limit_key(email),
           3,
           :timer.minutes(5),
           fn -> :ok end
         ) do
      {:ok, :ok} -> :ok
      {:error, :rate_limited} -> {:error, :rate_limited}
    end
  end

  defp rate_limit_key(email) do
    {:sign_in_link, email |> String.trim() |> String.downcase()}
  end

  defp send_email_otp(conn, actor, code, auth_provider_id, params) do
    Portal.Mailer.AuthEmail.sign_in_link_email(
      actor,
      DateTime.utc_now(),
      auth_provider_id,
      code,
      conn.assigns[:user_agent],
      conn.remote_ip,
      sanitize(params)
    )
    |> Portal.Mailer.deliver()
  end

  defp check_admin(%Portal.Actor{type: :account_admin_user}, _context_type), do: :ok

  defp check_admin(%Portal.Actor{type: :account_user}, t)
       when t in [:gui_client, :headless_client],
       do: :ok

  defp check_admin(_actor, _context_type), do: {:error, :not_admin}

  defp client_sign_in_restricted?(account, context_type)
       when context_type in [:gui_client, :headless_client] do
    Portal.Billing.client_sign_in_restricted?(account)
  end

  defp client_sign_in_restricted?(_account, _context_type), do: false

  defp client_seat_restricted?(account, actor_id, context_type)
       when context_type in [:gui_client, :headless_client] do
    Portal.Billing.client_seat_restricted?(account, actor_id)
  end

  defp client_seat_restricted?(_account, _actor_id, _context_type), do: false

  defp create_session_or_token(conn, actor, provider, params) do
    user_agent = conn.assigns[:user_agent]
    remote_ip = conn.remote_ip
    type = context_type(params)
    headers = conn.req_headers
    context = Portal.Authentication.Context.build(remote_ip, user_agent, headers, type)

    # Get the provider schema module to access default values
    schema = provider.__struct__

    # Determine session lifetime based on context type
    session_lifetime_secs =
      case type do
        :gui_client ->
          provider.client_session_lifetime_secs || schema.default_client_session_lifetime_secs()

        :headless_client ->
          provider.client_session_lifetime_secs || schema.default_client_session_lifetime_secs()

        t when t in [:portal, :reauth] ->
          provider.portal_session_lifetime_secs || schema.default_portal_session_lifetime_secs()

        :oauth ->
          PortalWeb.Cookie.OAuthSession.lifetime_secs()
      end

    expires_at = DateTime.add(DateTime.utc_now(), session_lifetime_secs, :second)

    case type do
      t when t in [:portal, :oauth] ->
        # Approving an app connection. A short lived session of its own, held in
        # its own cookie, so it neither grants portal access nor is satisfied by
        # portal access.
        Authentication.create_portal_session(
          actor,
          provider.id,
          context,
          expires_at
        )

      :reauth ->
        with :ok <- PortalWeb.Reauthentication.ensure_same_actor(conn, actor) do
          Authentication.create_portal_session(actor, provider.id, context, expires_at)
        end

      :gui_client ->
        attrs = %{
          secret_nonce: params["nonce"],
          nonce_hash: params["nonce_hash"],
          account_id: actor.account_id,
          actor_id: actor.id,
          auth_provider_id: provider.id,
          expires_at: expires_at
        }

        Authentication.create_gui_client_token(attrs)

      :headless_client ->
        attrs = %{
          secret_nonce: "",
          account_id: actor.account_id,
          actor_id: actor.id,
          auth_provider_id: provider.id,
          expires_at: expires_at
        }

        Authentication.create_interactive_client_token(attrs)
    end
  end

  # Context: :portal
  # Store session cookie and redirect to portal or redirect_to parameter
  defp signed_in(conn, :portal, account, actor, session, params) do
    conn
    |> PortalWeb.Cookie.Session.put(account.id, %PortalWeb.Cookie.Session{session_id: session.id})
    |> Redirector.portal_signed_in(account, params, actor)
  end

  # Context: :oauth
  # Store the approval-flow cookie only, and go back to the pending request.
  defp signed_in(conn, :oauth, account, actor, session, params) do
    conn
    |> PortalWeb.Cookie.OAuthSession.put(account.id, %PortalWeb.Cookie.OAuthSession{
      session_id: session.id
    })
    |> Phoenix.Controller.redirect(
      to: Redirector.sanitize_redirect_to(account, params["redirect_to"], actor)
    )
  end

  # Context: :reauth
  # Replace the session with the new one, and go back to the change.
  defp signed_in(conn, :reauth, account, actor, session, params) do
    PortalWeb.Reauthentication.signed_in(conn, account, actor, session, params)
  end

  # Context: :gui_client
  # Store a cookie and redirect to client handler which redirects to the final URL based on platform
  defp signed_in(conn, :gui_client, account, actor, token, params) do
    Redirector.gui_client_signed_in(
      conn,
      account,
      actor.name,
      actor.email,
      token,
      params
    )
  end

  # Context: :headless_client
  # Show the token to the user to copy manually
  defp signed_in(conn, :headless_client, account, actor, token, params) do
    Redirector.headless_client_signed_in(
      conn,
      account,
      actor.name,
      token,
      params["state"]
    )
  end

  defp maybe_put_resent_flash(%Plug.Conn{} = conn, %{"resend" => "true"}),
    do: put_flash(conn, :success_inline, "Email was resent.")

  defp maybe_put_resent_flash(conn, _params),
    do: conn

  defp handle_error(conn, {:error, :not_found}, params) do
    error = "You may not use this method to sign in."
    path = ~p"/#{params["account_id_or_slug"]}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, {:error, :not_admin}, params) do
    error = "This action requires admin privileges."
    path = ~p"/#{params["account_id_or_slug"]}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, {:error, :invalid_context}, params) do
    error = "This authentication method is not available for your sign-in context."
    path = ~p"/#{params["account_id_or_slug"]}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, {:error, :reauthentication_actor_mismatch}, params) do
    error = PortalWeb.Reauthentication.actor_mismatch_message()
    path = ~p"/#{params["account_id_or_slug"]}/sign_in?#{sanitize(params)}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, true, params) do
    error =
      "This account is temporarily suspended from client authentication " <>
        "due to exceeding billing limits. Please contact your administrator to add more seats."

    path = ~p"/#{params["account_id_or_slug"]}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, {:error, :invalid_code}, params) do
    auth_provider_id = params["auth_provider_id"]
    redirect_params = sanitize(params)
    error = "The sign in code is invalid or expired."

    path =
      ~p"/#{params["account_id_or_slug"]}/sign_in/email_otp/#{auth_provider_id}?#{redirect_params}"

    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, :error, params) do
    error = "The sign in code is missing or expired. Please try again."
    path = ~p"/#{params["account_id_or_slug"]}?#{sanitize(params)}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, :invalid_params, params) do
    error = "Invalid request."
    path = ~p"/#{params["account_id_or_slug"]}"
    redirect_for_error(conn, error, path)
  end

  defp handle_error(conn, error, params) do
    Logger.info("Email OTP sign in error", error: error)
    error = "An unexpected error occurred while signing you in. Please try again."
    path = ~p"/#{params["account_id_or_slug"]}?#{sanitize(params)}"
    redirect_for_error(conn, error, path)
  end

  defp redirect_for_error(conn, error, path) do
    conn
    |> put_flash(:error, error)
    |> redirect(to: path)
    |> halt()
  end

  defp sanitize(params) do
    Map.take(params, ["as", "redirect_to", "state", "nonce", "nonce_hash", "callback"])
  end

  defp context_type(%{"as" => "oauth"}), do: :oauth
  defp context_type(%{"as" => "reauth"}), do: :reauth
  defp context_type(%{"as" => "client"}), do: :gui_client
  defp context_type(%{"as" => "gui-client"}), do: :gui_client
  defp context_type(%{"as" => "headless-client"}), do: :headless_client
  defp context_type(_), do: :portal

  defp validate_initiated_context(context_type, context_type), do: :ok

  defp validate_initiated_context(_initiated_context_type, _context_type),
    do: {:error, :invalid_context}

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe
    alias Portal.{Actor, EmailOTP}

    def fetch_provider_by_id(account, id) do
      from(p in EmailOTP.AuthProvider,
        where: p.account_id == ^account.id and p.id == ^id and not p.is_disabled
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> handle_nil()
    end

    def fetch_actor_by_email(account, email) do
      from(a in Actor,
        where:
          a.email == ^email and
            a.account_id == ^account.id and
            a.is_disabled == false and
            a.allow_email_otp_sign_in == true
      )
      |> preload(:account)
      |> Safe.unscoped()
      |> Safe.one()
      |> handle_nil()
    end

    defp handle_nil(nil), do: {:error, :not_found}
    defp handle_nil(result), do: {:ok, result}
  end
end
