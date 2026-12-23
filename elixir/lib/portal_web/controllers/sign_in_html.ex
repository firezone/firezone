defmodule PortalWeb.SignInHTML do
  use PortalWeb, :html

  def client_redirect(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="scrollbar-gutter-stable">
      <head>
        <meta charset="utf-8" />
        <meta http-equiv="X-UA-Compatible" content="IE=edge" />
        <meta http-equiv="refresh" content={"0; url=#{@redirect_url}"} />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <link rel="icon" href={~p"/favicon.ico"} sizes="any" />
        <link rel="icon" href={~p"/images/favicon.svg"} type="image/svg+xml" />
        <link rel="apple-touch-icon" href={~p"/images/apple-touch-icon.png"} />
        <link rel="manifest" href={~p"/site.webmanifest"} />
        <meta name="theme-color" content="#FF7300" />
        <meta name="csrf-token" content={get_csrf_token()} />
        <.live_title suffix=" · Firezone">
          {assigns[:page_title] || "Firezone"}
        </.live_title>
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/app.css"}
        />
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/main.css"}
        />
      </head>
      <body class="bg-surface min-h-screen flex items-center justify-center">
        <div class="w-full max-w-sm px-4 py-12 text-center">
          <h1 class="text-xl font-semibold text-heading tracking-tight">
            Signed in successfully
          </h1>
          <p class="mt-2 text-sm text-body">
            You're signed in to <span class="font-medium text-heading">{@account.name}</span>.
          </p>
          <p class="mt-4 text-xs text-subtle">
            You can now close this window and return to what you were doing.
          </p>
        </div>
      </body>
    </html>
    """
  end

  def client_callback(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="scrollbar-gutter-stable">
      <head>
        <meta charset="utf-8" />
        <meta http-equiv="X-UA-Compatible" content="IE=edge" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="referrer" content="no-referrer" />
        <link rel="icon" href={~p"/favicon.ico"} sizes="any" />
        <link rel="icon" href={~p"/images/favicon.svg"} type="image/svg+xml" />
        <link rel="apple-touch-icon" href={~p"/images/apple-touch-icon.png"} />
        <link rel="manifest" href={~p"/site.webmanifest"} />
        <meta name="theme-color" content="#FF7300" />
        <.live_title suffix=" · Firezone">
          {assigns[:page_title] || "Firezone"}
        </.live_title>
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/app.css"}
        />
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/main.css"}
        />
      </head>
      <body class="bg-surface min-h-screen flex items-center justify-center">
        <div class="w-full max-w-sm px-4 py-12 text-center">
          <h1 class="text-xl font-semibold text-heading tracking-tight">
            Return to the Firezone app
          </h1>
          <p class="mt-2 text-sm text-body">
            Finish signing in from the Firezone app.
          </p>
          <p class="mt-4 text-xs text-subtle">
            If the app did not open, close this window and start signing in again from the app.
          </p>
        </div>
      </body>
    </html>
    """
  end

  def client_auth_error(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="scrollbar-gutter-stable">
      <head>
        <meta charset="utf-8" />
        <meta http-equiv="X-UA-Compatible" content="IE=edge" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <link rel="icon" href={~p"/favicon.ico"} sizes="any" />
        <link rel="icon" href={~p"/images/favicon.svg"} type="image/svg+xml" />
        <link rel="apple-touch-icon" href={~p"/images/apple-touch-icon.png"} />
        <link rel="manifest" href={~p"/site.webmanifest"} />
        <meta name="theme-color" content="#FF7300" />
        <meta name="csrf-token" content={get_csrf_token()} />
        <.live_title suffix=" · Firezone">
          {assigns[:page_title] || "Firezone"}
        </.live_title>
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/app.css"}
        />
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/main.css"}
        />
      </head>
      <body class="bg-surface min-h-screen flex items-center justify-center">
        <div class="w-full max-w-sm px-6 py-12">
          <img src="/images/logo-text.svg" alt="Firezone" class="h-8 block mx-auto mb-8" />
          <div class="flex items-center gap-3 mb-8">
            <div class="w-11 h-11 rounded bg-danger-light border border-danger/30 flex items-center justify-center shrink-0">
              <svg
                class="w-5 h-5 text-danger"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="1.5"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <circle cx="12" cy="12" r="10" />
                <line x1="12" y1="8" x2="12" y2="12" />
                <line x1="12" y1="16" x2="12.01" y2="16" />
              </svg>
            </div>
            <div>
              <h1 class="text-xl font-bold text-heading tracking-tight">
                Sign in error
              </h1>
              <p class="text-xs text-subtle mt-0.5">{@account.name}</p>
            </div>
          </div>
          <p class="text-sm text-center text-body">{@error}</p>
          <div class="flex justify-center">
            <Navigation.link
              href={@retry_path}
              class="inline-flex items-center justify-center rounded-sm bg-accent px-4 py-2 text-sm font-medium text-white hover:bg-accent-dark focus:outline-hidden focus:ring-2 focus:ring-offset-2 focus:ring-accent-500"
            >
              Return to sign in
            </Navigation.link>
          </div>
        </div>
      </body>
    </html>
    """
  end

  def client_account_disabled(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="scrollbar-gutter-stable">
      <head>
        <meta charset="utf-8" />
        <meta http-equiv="X-UA-Compatible" content="IE=edge" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <link rel="icon" href={~p"/favicon.ico"} sizes="any" />
        <link rel="icon" href={~p"/images/favicon.svg"} type="image/svg+xml" />
        <link rel="apple-touch-icon" href={~p"/images/apple-touch-icon.png"} />
        <link rel="manifest" href={~p"/site.webmanifest"} />
        <meta name="theme-color" content="#FF7300" />
        <meta name="csrf-token" content={get_csrf_token()} />
        <.live_title suffix=" · Firezone">
          {assigns[:page_title] || "Firezone"}
        </.live_title>
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/app.css"}
        />
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/main.css"}
        />
      </head>
      <body class="bg-surface min-h-screen flex items-center justify-center">
        <div class="w-full max-w-sm px-4 py-12 text-center">
          <h1 class="text-xl font-semibold text-heading tracking-tight">
            Account disabled
          </h1>
          <p class="mt-2 text-sm text-body">
            <span class="font-medium text-heading">{@account.name}</span> has been disabled.
          </p>
          <p class="mt-4 text-xs text-subtle">
            Please contact your Firezone administrator to enable this account.
          </p>
        </div>
      </body>
    </html>
    """
  end

  def headless_client_signed_in(assigns) do
    assigns = Map.put(assigns, :api_url, PortalWeb.DeploymentURLs.api_url())

    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="scrollbar-gutter-stable">
      <head>
        <meta charset="utf-8" />
        <meta http-equiv="X-UA-Compatible" content="IE=edge" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <link rel="icon" href={~p"/favicon.ico"} sizes="any" />
        <link rel="icon" href={~p"/images/favicon.svg"} type="image/svg+xml" />
        <link rel="apple-touch-icon" href={~p"/images/apple-touch-icon.png"} />
        <link rel="manifest" href={~p"/site.webmanifest"} />
        <meta name="theme-color" content="#FF7300" />
        <meta name="csrf-token" content={get_csrf_token()} />
        <.live_title suffix=" · Firezone">
          {assigns[:page_title] || "Firezone"}
        </.live_title>
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/app.css"}
        />
        <link
          phx-track-static
          rel="stylesheet"
          nonce={@conn.private[:csp_nonce]}
          href={~p"/assets/main.css"}
        />
        <script
          defer
          phx-track-static
          type="text/javascript"
          nonce={@conn.private[:csp_nonce]}
          src={~p"/assets/app.js"}
        >
        </script>
      </head>
      <body class="bg-surface min-h-screen flex items-center justify-center">
        <div class="w-full max-w-lg px-6 py-12">
          <img src="/images/logo-text.svg" alt="Firezone" class="h-8 block mx-auto mb-8" />
          <div class="flex items-center gap-3 mb-8">
            <div class="w-11 h-11 rounded bg-violet-50 dark:bg-violet-950/30 border border-violet-200 dark:border-violet-800 flex items-center justify-center shrink-0">
              <svg
                class="w-5 h-5 text-link"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                stroke-width="1.5"
                stroke-linecap="round"
                stroke-linejoin="round"
              >
                <path d="M20 6L9 17l-5-5" />
              </svg>
            </div>
            <div>
              <h1 class="text-xl font-bold text-heading tracking-tight">
                Signed in successfully
              </h1>
              <p class="text-xs text-subtle mt-0.5">{@account.name}</p>
            </div>
          </div>

          <div class="rounded border border-border bg-raised p-4 mb-6">
            <p class="text-xs font-semibold text-body uppercase tracking-widest mb-3">
              Session details
            </p>
            <dl class="space-y-2">
              <div class="flex gap-2">
                <dt class="text-xs text-subtle w-24 sm:w-28 shrink-0 pt-0.5">Signed in as</dt>
                <dd class="min-w-0 break-words text-xs text-body font-medium">{@actor_name}</dd>
              </div>
              <div class="flex gap-2">
                <dt class="text-xs text-subtle w-24 sm:w-28 shrink-0 pt-0.5">Account</dt>
                <dd class="min-w-0 break-words text-xs text-body font-medium">{@account.name}</dd>
              </div>
              <div class="flex gap-2">
                <dt class="text-xs text-subtle w-24 sm:w-28 shrink-0 pt-0.5">Slug</dt>
                <dd class="min-w-0 break-all text-xs text-body font-mono font-medium">
                  {@account.slug}
                </dd>
              </div>
              <div class="flex gap-2">
                <dt class="text-xs text-subtle w-24 sm:w-28 shrink-0 pt-0.5">Account ID</dt>
                <dd class="min-w-0 break-all text-xs text-body font-mono font-medium">
                  {@account.id}
                </dd>
              </div>
            </dl>
          </div>

          <div class="space-y-3 mb-6">
            <p class="text-xs font-semibold text-body uppercase tracking-widest">
              Your token
            </p>
            <div class="rounded border border-border bg-raised p-3 font-mono text-xs text-heading break-all select-all">
              <code id="token-value">{@token}</code>
            </div>
            <div class="flex items-center justify-between gap-4">
              <p :if={@expires_at} class="text-xs text-subtle">
                Expires
                <time datetime={DateTime.to_iso8601(@expires_at)}>
                  {Calendar.strftime(@expires_at, "%Y-%m-%d %H:%M:%S UTC")}
                </time>
              </p>
              <button
                id="copy-button"
                type="button"
                data-copy-token-button
                data-copy-target="#token-value"
                class="px-4 py-2 rounded text-xs font-semibold bg-accent text-white hover:bg-accent-dark transition-colors whitespace-nowrap"
              >
                Copy to clipboard
              </button>
            </div>
          </div>

          <div class="pt-5 border-t border-border">
            <p class="text-xs text-subtle leading-relaxed">
              Paste this token in the prompt opened by the Firezone Client, or set it as the <code
                class="px-1 py-0.5 rounded border border-border bg-raised font-mono"
                phx-no-format
              >FIREZONE_TOKEN</code> environment variable.
            </p>
            <p
              :if={@api_url}
              id="api-url-hint"
              class="mt-2 text-xs text-subtle leading-relaxed"
            >
              Also set <code
                class="px-1 py-0.5 rounded border border-border bg-raised font-mono"
                phx-no-format
              >FIREZONE_API_URL={@api_url}</code> so the Client connects to this portal.
            </p>
          </div>
        </div>
      </body>
    </html>
    """
  end
end
