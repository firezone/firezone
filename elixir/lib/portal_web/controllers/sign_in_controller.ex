defmodule PortalWeb.SignInController do
  use PortalWeb, :controller

  @default_client_auth_error "Please close this window and start the sign in process again."

  plug :require_account when action != :client_callback

  def client_redirect(conn, _params) do
    account = conn.assigns.account

    case PortalWeb.Cookie.ClientAuth.fetch(conn) do
      %PortalWeb.Cookie.ClientAuth{} = cookie ->
        params =
          %{
            actor_name: cookie.actor_name,
            fragment: cookie.fragment,
            identity_provider_identifier: cookie.identity_provider_identifier,
            state: cookie.state,
            account_slug: account.slug,
            account_name: account.name
          }
          |> put_region()
          |> URI.encode_query()

        redirect(conn, external: client_callback_url(cookie.callback, params))

      nil ->
        redirect(conn, to: ~p"/#{account}/sign_in/client_auth_error")
    end
  end

  # The sign-in result is in the URL fragment, which browsers never send to the server.
  def client_callback(conn, _params) do
    render(conn, :client_callback, layout: false)
  end

  def client_auth_error(conn, params) do
    account = conn.assigns.account
    retry_params = PortalWeb.Authentication.take_sign_in_params(params)

    error = Phoenix.Flash.get(conn.assigns.flash, :error) || @default_client_auth_error

    render(conn, :client_auth_error,
      layout: false,
      error: error,
      retry_path: retry_path(account, retry_params)
    )
  end

  def client_account_disabled(conn, _params) do
    render(conn, :client_account_disabled, layout: false)
  end

  # Firezone Cloud tells the Client which region the account lives in, so the
  # Client can pick the matching API host. On-prem portals send nothing.
  defp put_region(query) do
    case Portal.Config.fetch_env!(:portal, :data_residency_region) do
      :on_prem -> query
      region -> Map.put(query, :region, Atom.to_string(region))
    end
  end

  defp client_callback_url("https", params),
    do: url(~p"/sign_in/client_callback") <> "#" <> params

  defp client_callback_url(_callback, params) do
    {scheme, url} =
      Portal.Config.fetch_env!(:portal, :client_handler)
      |> format_redirect_url()

    "#{scheme}://#{url}?#{params}"
  end

  defp format_redirect_url(raw_client_handler) do
    uri = URI.parse(raw_client_handler)

    maybe_host = if uri.host == "", do: "", else: "#{uri.host}:#{uri.port}/"

    {uri.scheme, "#{maybe_host}handle_client_sign_in_callback"}
  end

  defp retry_path(account, params) when map_size(params) == 0, do: ~p"/#{account}/sign_in"
  defp retry_path(account, params), do: ~p"/#{account}/sign_in?#{params}"

  # FetchAccount does not halt when the account is missing.
  defp require_account(%{assigns: %{account: %Portal.Account{}}} = conn, _opts), do: conn

  defp require_account(conn, _opts) do
    conn
    |> PortalWeb.Error.handle({:error, :not_found})
    |> halt()
  end
end
