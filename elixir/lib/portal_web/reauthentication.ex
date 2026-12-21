defmodule PortalWeb.Reauthentication do
  @moduledoc """
  Sends an admin whose portal session signed in more than an hour ago through
  sign-in again before a sensitive change, and brings them back afterwards.

  `Portal.Safe` refuses those changes on its own. This module makes the portal
  ask for the sign-in before the change is attempted: when a form opens, or
  when an event that makes the change arrives.

  Signing in again runs the normal sign-in flow with `as=reauth`. It must be
  the same admin, and it replaces the old session with a new one.
  """
  use PortalWeb, :verified_routes

  alias Portal.Authentication
  alias Portal.Authentication.Subject
  alias PortalWeb.Cookie
  alias PortalWeb.Session.Redirector

  @doc """
  The sign-in page that asks the admin to sign in again, then returns to
  `return_to`.
  """
  @spec sign_in_path(Portal.Account.t(), String.t()) :: String.t()
  def sign_in_path(%Portal.Account{} = account, return_to) when is_binary(return_to) do
    ~p"/#{account}/sign_in?#{%{"as" => "reauth", "redirect_to" => return_to}}"
  end

  @doc "True when the signed-in admin must sign in again before a sensitive change."
  @spec required?(Phoenix.LiveView.Socket.t()) :: boolean()
  def required?(%Phoenix.LiveView.Socket{assigns: %{subject: %Subject{} = subject}}),
    do: Subject.reauthentication_required?(subject)

  @doc """
  Redirects the LiveView to sign in again, then back to `return_to`, which
  defaults to the current page.
  """
  @spec redirect_to_sign_in(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def redirect_to_sign_in(%Phoenix.LiveView.Socket{} = socket, return_to \\ nil) do
    return_to = return_to || socket.assigns[:return_to] || socket.assigns[:current_path]
    account = socket.assigns.subject.account
    Phoenix.LiveView.redirect(socket, to: sign_in_path(account, return_to))
  end

  @doc """
  Asks for a recent sign-in in a LiveView before its sensitive changes.

  Options:

    * `:live_actions` - the live actions that open a form for a sensitive
      change. Opening one sends the admin to sign in first, then back to it.
    * `:events` - the events that make a sensitive change, as a list of names
      or as a function `(event, params, socket) -> boolean`. Such an event
      sends the admin to sign in first, then back to the current page.
  """
  @spec require_recent_sign_in(Phoenix.LiveView.Socket.t(), Keyword.t()) ::
          Phoenix.LiveView.Socket.t()
  def require_recent_sign_in(%Phoenix.LiveView.Socket{} = socket, opts) do
    live_actions = Keyword.get(opts, :live_actions, [])
    events = opts |> Keyword.get(:events, []) |> event_matcher()

    socket
    |> Phoenix.LiveView.attach_hook(:require_recent_sign_in, :handle_params, fn
      _params, uri, socket ->
        if socket.assigns.live_action in live_actions and required?(socket) do
          {:halt, redirect_to_sign_in(socket, local_path(uri))}
        else
          {:cont, socket}
        end
    end)
    |> Phoenix.LiveView.attach_hook(:require_recent_sign_in, :handle_event, fn
      event, params, socket ->
        if events.(event, params, socket) and required?(socket) do
          {:halt, redirect_to_sign_in(socket)}
        else
          {:cont, socket}
        end
    end)
  end

  defp event_matcher(events) when is_list(events),
    do: fn event, _params, _socket -> event in events end

  defp event_matcher(events) when is_function(events, 3), do: events

  defp local_path(uri) do
    case URI.parse(uri) do
      %URI{path: path, query: nil} -> path
      %URI{path: path, query: query} -> "#{path}?#{query}"
    end
  end

  @doc """
  Checks that signing in again is done by the admin who is already signed in.
  Without a live portal session there is nobody to match, so it counts as a
  plain sign-in.
  """
  @spec ensure_same_actor(Plug.Conn.t(), Portal.Actor.t()) ::
          :ok | {:error, :reauthentication_actor_mismatch}
  def ensure_same_actor(%Plug.Conn{} = conn, %Portal.Actor{account_id: account_id, id: actor_id}) do
    with %Cookie.Session{session_id: session_id} <- Cookie.Session.fetch(conn, account_id),
         {:ok, session} <- Authentication.fetch_portal_session(account_id, session_id) do
      if session.actor_id == actor_id,
        do: :ok,
        else: {:error, :reauthentication_actor_mismatch}
    else
      _no_session -> :ok
    end
  end

  @doc """
  Finishes signing in again: the new session replaces the old one, and the
  admin goes back to where they were.
  """
  @spec signed_in(
          Plug.Conn.t(),
          Portal.Account.t(),
          Portal.Actor.t(),
          Portal.PortalSession.t(),
          map()
        ) ::
          Plug.Conn.t()
  def signed_in(%Plug.Conn{} = conn, %Portal.Account{} = account, actor, session, params) do
    :ok = delete_previous_session(conn, account, session)

    conn
    |> Cookie.Session.put(account.id, %Cookie.Session{session_id: session.id})
    |> Redirector.portal_signed_in(account, params, actor)
  end

  defp delete_previous_session(conn, account, session) do
    case Cookie.Session.fetch(conn, account.id) do
      %Cookie.Session{session_id: previous_id} when previous_id != session.id ->
        Authentication.delete_portal_session(%Portal.PortalSession{
          account_id: account.id,
          id: previous_id
        })

      _none_or_same ->
        :ok
    end
  end

  @doc "The message shown when someone else signs in to confirm an admin's change."
  @spec actor_mismatch_message() :: String.t()
  def actor_mismatch_message,
    do: "To continue, sign in with the same account you're already using."
end
