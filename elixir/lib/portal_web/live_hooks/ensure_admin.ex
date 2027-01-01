defmodule PortalWeb.LiveHooks.EnsureAdmin do
  use PortalWeb, :verified_routes

  import Phoenix.LiveView

  alias Portal.Authentication
  alias Portal.Authentication.Subject
  alias Portal.Actor

  def on_mount(
        :default,
        _params,
        _session,
        %{assigns: %{subject: %Subject{actor: %Actor{type: :account_admin_user}}}} = socket
      ) do
    socket =
      socket
      |> attach_hook(:ensure_admin_params, :handle_params, fn _params, _uri, socket ->
        ensure_admin(socket)
      end)
      |> attach_hook(:ensure_admin_event, :handle_event, fn _event, _params, socket ->
        ensure_admin(socket)
      end)

    {:cont, socket}
  end

  def on_mount(:default, _params, _session, _socket) do
    raise PortalWeb.LiveErrors.NotFoundError
  end

  # The subject is built once per mount, so each later params change and event
  # reads the session and actor again to see a sign-out, disable or demotion.
  defp ensure_admin(%{assigns: %{account: account, subject: subject}} = socket) do
    case Authentication.fetch_portal_session(account.id, subject.credential.id) do
      {:ok, %{actor: %Actor{type: :account_admin_user}}} ->
        {:cont, socket}

      _other ->
        {:halt, redirect(socket, to: ~p"/#{account}/sign_in")}
    end
  end
end
