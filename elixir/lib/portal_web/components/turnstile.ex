defmodule PortalWeb.Components.Turnstile do
  @moduledoc """
  The Cloudflare Turnstile widget for public forms. The page must also allow
  Turnstile in `PortalWeb.Plugs.PutSecurityHeaders`.
  """
  use Phoenix.Component

  # Each step needs its own id. A shared id would carry the widget, and its spent token,
  # from one step into the next without running the hook again.
  attr :id, :string, required: true

  def widget(assigns) do
    ~H"""
    <div
      :if={Portal.Turnstile.enabled?()}
      id={@id}
      phx-hook="Turnstile"
      phx-update="ignore"
      data-sitekey={Portal.Turnstile.site_key()}
      class="my-4"
    >
      <%!-- Everything shares one slot, sized for Cloudflare's widget, so the page never moves --%>
      <div
        data-turnstile-status="verifying"
        class="group/turnstile grid min-h-[65px] items-center text-center text-sm *:[grid-area:1/1]"
      >
        <div
          data-turnstile-widget
          class="z-10 flex justify-center group-data-[turnstile-status=verified]/turnstile:invisible group-data-[turnstile-status=error]/turnstile:invisible"
        >
        </div>
        <div
          role="status"
          class="text-subtle group-data-[turnstile-status=interactive]/turnstile:invisible group-data-[turnstile-status=error]/turnstile:invisible"
        >
          <div class="packet-tunnel mb-1.5" aria-hidden="true">
            <div class="packet-tunnel-packets">
              <span class="packet-tunnel-packet"></span>
              <span class="packet-tunnel-packet"></span>
              <span class="packet-tunnel-packet"></span>
            </div>
            <img src="/images/logo.svg" class="packet-tunnel-mark" alt="" />
          </div>
          <span data-turnstile-verifying>Verifying your browser...</span>
          <span data-turnstile-verified hidden>Browser verified</span>
        </div>
        <p data-turnstile-error role="alert" hidden class="text-error">
          We couldn't load the verification check. If a blocker is on, allow challenges.cloudflare.com and reload this page.
        </p>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true

  def token_input(assigns) do
    ~H"""
    <div :if={Portal.Turnstile.enabled?()} id={@id} phx-update="ignore">
      <input type="hidden" name="cf-turnstile-response" data-turnstile-token />
    </div>
    """
  end

  def error_message(:unavailable),
    do: "We couldn't verify your request right now. Please try again in a moment."

  def error_message(_reason),
    do: "Please complete the verification and try again."

  # Submit buttons stay disabled until the widget reports a token.
  def await_token(socket),
    do: assign(socket, turnstile_ready?: not Portal.Turnstile.enabled?())

  def put_ready(socket, %{"ready" => ready?}) when is_boolean(ready?),
    do: assign(socket, turnstile_ready?: ready? or not Portal.Turnstile.enabled?())

  # Tokens are single use, so the widget must issue a new one after every attempt.
  def reset(socket) do
    if Portal.Turnstile.enabled?(),
      do: socket |> await_token() |> Phoenix.LiveView.push_event("turnstile:reset", %{}),
      else: socket
  end
end
