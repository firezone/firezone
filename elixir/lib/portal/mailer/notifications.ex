defmodule Portal.Mailer.Notifications do
  import Swoosh.Email
  import Portal.Mailer
  import Phoenix.Template, only: [embed_templates: 2]
  alias Portal.{Actor, UnsubscribeToken}

  use Phoenix.VerifiedRoutes,
    endpoint: PortalWeb.Endpoint,
    router: PortalWeb.Router,
    statics: PortalWeb.static_paths()

  embed_templates "notifications/*.html", suffix: "_html"
  embed_templates "notifications/*.text", suffix: "_text"

  def outdated_gateway_email(
        account,
        gateways,
        incompatible_client_count,
        %Actor{type: :account_admin_user} = admin
      ) do
    params = %{devices_order_by: "devices:asc:last_seen_version"}
    outdated_clients_url = url(~p"/#{account}/devices?#{params}")

    default_email()
    |> subject("Firezone Gateway Upgrade Available")
    |> to(admin.email)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :outdated_gateway,
      account: account,
      gateways: gateways,
      outdated_clients_url: outdated_clients_url,
      incompatible_client_count: incompatible_client_count,
      latest_version: Portal.ComponentReleases.gateway_version(),
      unsubscribe_url: unsubscribe_url(admin, :outdated_gateways)
    )
  end

  def limits_exceeded_email(account, warning, recipients) do
    billing_url = url(~p"/#{account}/settings/account")
    plan_type = Portal.Billing.plan_type(account)

    default_email()
    |> subject("Firezone Account Limits Exceeded")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :limits_exceeded,
      account: account,
      warning: warning,
      billing_url: billing_url,
      plan_type: plan_type
    )
  end

  def seats_warning_email(
        account,
        level,
        active_users_count,
        %Actor{type: :account_admin_user} = admin
      ) do
    billing_url = url(~p"/#{account}/settings/account")
    limit = account.limits.monthly_active_users_count

    heading =
      case level do
        :at_limit -> "You have reached your seat limit"
        :approaching -> "You are approaching your seat limit"
      end

    default_email()
    |> subject(heading)
    |> reply_to("support@firezone.dev")
    |> to(admin.email)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :seats_warning,
      account: account,
      level: level,
      heading: heading,
      active_users_count: active_users_count,
      seats_limit: limit,
      seats_remaining: max(limit - active_users_count, 0),
      billing_url: billing_url,
      unsubscribe_url: unsubscribe_url(admin, :seat_limit_warnings)
    )
  end

  @doc """
  The monthly product announcement. The HTML and text bodies are written by
  Firezone staff through `Portal.Ops` and placed inside the usual email layout
  as they are, so the HTML is not escaped.
  """
  def product_announcement_email(
        subject,
        html_body,
        text_body,
        %Actor{type: :account_admin_user} = admin
      ) do
    default_email()
    |> subject(subject)
    |> reply_to("support@firezone.dev")
    |> to(admin.email)
    |> with_account_id(admin.account_id)
    |> render_body(__MODULE__, :product_announcement,
      subject: subject,
      announcement_html: announcement_html(html_body),
      announcement_text: text_body,
      unsubscribe_url: unsubscribe_url(admin, :product_announcements)
    )
  end

  def account_scheduled_for_deletion_email(account, recipients, context) do
    settings_url = url(~p"/#{account}/settings/account")

    default_email()
    |> subject("Firezone Account Scheduled for Deletion")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :account_scheduled_for_deletion,
      account: account,
      settings_url: settings_url,
      remote_ip: redact_ip(context.remote_ip),
      location: format_location(context),
      user_agent: context.user_agent,
      paid_plan: Portal.Billing.paid_plan?(account)
    )
  end

  def account_deletion_aborted_email(account, recipients, context) do
    settings_url = url(~p"/#{account}/settings/account")

    default_email()
    |> subject("Firezone Account Deletion Aborted")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :account_deletion_aborted,
      account: account,
      settings_url: settings_url,
      remote_ip: redact_ip(context.remote_ip),
      location: format_location(context),
      user_agent: context.user_agent
    )
  end

  def account_deletion_reminder_email(account, recipients) do
    settings_url = url(~p"/#{account}/settings/account")

    default_email()
    |> subject("Firezone Account Deletion Reminder")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :account_deletion_reminder,
      account: account,
      settings_url: settings_url,
      paid_plan: Portal.Billing.paid_plan?(account)
    )
  end

  def region_transfer_started_email(account, recipients, destination_region) do
    default_email()
    |> subject("Firezone Account Transfer in Progress")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :region_transfer_started,
      account: account,
      destination_region: destination_region
    )
  end

  def region_transfer_completed_email(account, recipients, region) do
    default_email()
    |> subject("Firezone Account Transfer Complete")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :region_transfer_completed,
      account: account,
      region: region,
      sign_in_url: url(~p"/#{account}"),
      auth_url: String.trim_trailing(url(~p"/"), "/"),
      api_url: Portal.Config.fetch_env!(:portal, :api_external_url)
    )
  end

  def account_deletion_completed_email(account, recipients) do
    default_email()
    |> subject("Firezone Account Deletion Complete")
    |> put_recipients(recipients)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :account_deletion_completed, account: account)
  end

  def sensitive_change_email(
        account,
        notification,
        action,
        count,
        changed_by,
        %DateTime{} = occurred_at,
        %Actor{type: :account_admin_user} = admin
      ) do
    summary = sensitive_change_summary(notification, action, count)

    default_email()
    |> subject(summary)
    |> reply_to("support@firezone.dev")
    |> to(admin.email)
    |> with_account_id(account.id)
    |> render_body(__MODULE__, :sensitive_change,
      account: account,
      summary: summary,
      changed_by: changed_by,
      occurred_at: Calendar.strftime(occurred_at, "%B %-d, %Y at %H:%M UTC"),
      review_url: sensitive_change_url(account, notification),
      unsubscribe_url: unsubscribe_url(admin, notification)
    )
  end

  # Staff-authored HTML only, see Portal.Ops.queue_product_announcement/3.
  # sobelow_skip ["XSS.Raw"]
  defp announcement_html(html_body), do: Phoenix.HTML.raw(html_body)

  defp sensitive_change_summary(:account_slug, _action, _count),
    do: "The account slug was changed"

  defp sensitive_change_summary(:dns_settings, _action, _count),
    do: "The DNS settings were changed"

  defp sensitive_change_summary(:admins, :created, 1), do: "An admin was added"
  defp sensitive_change_summary(:admins, :created, count), do: "#{count} admins were added"
  defp sensitive_change_summary(:admins, _action, 1), do: "A user was made an admin"
  defp sensitive_change_summary(:admins, _action, count), do: "#{count} users were made admins"

  defp sensitive_change_summary(:admin_sign_in, _action, 1),
    do: "An admin's sign-in settings were changed"

  defp sensitive_change_summary(:admin_sign_in, _action, count),
    do: "The sign-in settings of #{count} admins were changed"

  defp sensitive_change_summary(notification, action, 1),
    do: "#{sensitive_change_thing(notification, 1)} was #{action}"

  defp sensitive_change_summary(notification, action, count),
    do: "#{count} #{sensitive_change_thing(notification, count)} were #{action}"

  defp sensitive_change_thing(:trust_anchors, 1), do: "A trust anchor"
  defp sensitive_change_thing(:trust_anchors, _count), do: "trust anchors"
  defp sensitive_change_thing(:auth_providers, 1), do: "An authentication provider"
  defp sensitive_change_thing(:auth_providers, _count), do: "authentication providers"
  defp sensitive_change_thing(:directories, 1), do: "A directory"
  defp sensitive_change_thing(:directories, _count), do: "directories"
  defp sensitive_change_thing(:api_tokens, 1), do: "An API token"
  defp sensitive_change_thing(:api_tokens, _count), do: "API tokens"
  defp sensitive_change_thing(:service_account_tokens, 1), do: "A service account token"
  defp sensitive_change_thing(:service_account_tokens, _count), do: "service account tokens"
  defp sensitive_change_thing(:gateway_tokens, 1), do: "A Gateway token"
  defp sensitive_change_thing(:gateway_tokens, _count), do: "Gateway tokens"
  defp sensitive_change_thing(:policies, 1), do: "A policy"
  defp sensitive_change_thing(:policies, _count), do: "policies"

  defp sensitive_change_url(account, :trust_anchors),
    do: url(~p"/#{account}/settings/trust_anchors")

  defp sensitive_change_url(account, :auth_providers),
    do: url(~p"/#{account}/settings/authentication")

  defp sensitive_change_url(account, :directories),
    do: url(~p"/#{account}/settings/directory_sync")

  defp sensitive_change_url(account, :account_slug), do: url(~p"/#{account}/settings/account")
  defp sensitive_change_url(account, :dns_settings), do: url(~p"/#{account}/settings/dns")
  defp sensitive_change_url(account, :api_tokens), do: url(~p"/#{account}/settings/api_clients")

  defp sensitive_change_url(account, :service_account_tokens),
    do: url(~p"/#{account}/service_accounts")

  defp sensitive_change_url(account, :gateway_tokens), do: url(~p"/#{account}/sites")
  defp sensitive_change_url(account, :policies), do: url(~p"/#{account}/policies")
  defp sensitive_change_url(account, :admins), do: url(~p"/#{account}/actors")
  defp sensitive_change_url(account, :admin_sign_in), do: url(~p"/#{account}/actors")

  defp unsubscribe_url(actor, notification) do
    url(~p"/#{actor.account_id}/unsubscribe/#{UnsubscribeToken.sign(actor, notification)}")
  end

  defp put_recipients(email, recipients) when is_list(recipients),
    do: bcc_recipients(email, recipients)

  defp put_recipients(email, recipient), do: to(email, recipient)

  defp redact_ip({a, b, _, _}), do: "#{a}.#{b}.*.*"

  defp redact_ip({a, b, c, d, _, _, _, _}),
    do: "#{hex(a)}:#{hex(b)}:#{hex(c)}:#{hex(d)}:*:*:*:*"

  defp hex(n), do: Integer.to_string(n, 16)

  defp format_location(%{remote_ip_location_city: city, remote_ip_location_region: region}) do
    case [city, region] |> Enum.reject(&is_nil/1) |> Enum.join(", ") do
      "" -> "Unknown"
      location -> location
    end
  end
end
