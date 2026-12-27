defmodule PortalWeb.Settings.Account do
  use PortalWeb, :live_view
  import Ecto.Changeset
  alias Portal.Account
  alias Portal.Account.Metadata.Stripe.BillingAddress
  alias Portal.Accounts.Deletion
  alias Portal.Billing
  alias Portal.Mailer.InternalEmail
  alias PortalWeb.Actors.Components, as: ActorComponents
  alias PortalWeb.Devices.Components, as: DeviceComponents
  alias PortalWeb.Settings.Components, as: SettingsComponents
  alias __MODULE__.Database
  require Logger

  @slug_changes_per_window 3
  @usage_page_size 50
  @usage_items ~w[seats adhoc_service_accounts users service_accounts admins sites]
  @slug_change_window_days 30
  @shirt_sizes [
    "Men's S",
    "Men's M",
    "Men's L",
    "Men's XL",
    "Men's XXL",
    "Men's XXXL",
    "Men's XXXXL"
  ]
  @swag_fields [:name, :address, :city, :state, :zip, :shirt_size]

  # First path segments the router already uses.
  # Top-level routes, static path prefixes, region names, and words that
  # would make a sign-in URL or email look official.
  @reserved_slugs ~w(
    auth browser dev error find_account getting_started oauth sign_in sign_up try verification verify_sign_up
    assets downloads fonts images
    us eu
    firezone admin administrator account accounts api app billing docs email help login logout mail mcp
    official root security settings signin signup staff status support system www
  )

  def mount(_params, session, socket) do
    account = socket.assigns.account
    slug_history = Database.list_account_slugs(socket.assigns.subject)

    socket =
      assign(socket,
        marketing_attribution:
          get_in(PortalWeb.WebsiteAttribution.fetch(session) || %{}, ["marketing"]),
        page_title: "Account",
        billing_provisioned: Billing.account_provisioned?(account),
        billing_plan_type: Billing.plan_type(account),
        data_residency_region: Page.data_residency_region(),
        region_transfer_enabled: region_transfer_enabled?(Page.data_residency_region()),
        region_transfer_open: false,
        error: nil,
        slug_confirmation: "",
        confirm_delete_account: false,
        deletion_feedback_form: nil,
        edit_account_open: false,
        slug_history: slug_history,
        account_form: to_form(account_changeset(account, %{}, slug_history)),
        usage: if(connected?(socket), do: load_usage(account, socket.assigns.subject)),
        usage_panel: nil,
        swag_form: nil,
        billing_address_form: nil,
        billing_email_form: nil,
        continue_to_portal: false
      )
      |> Reauthentication.require_recent_sign_in(events: &sensitive_change?/3)

    {:ok, socket}
  end

  # Changing the slug, deleting the account, or asking to move it to another
  # region needs a recent sign-in.
  defp sensitive_change?(event, _params, _socket)
       when event in ~w[confirm_delete_account delete_account open_region_transfer request_region_transfer],
       do: true

  defp sensitive_change?("submit_account", %{"account" => params}, socket) do
    %{account: account, slug_history: slug_history} = socket.assigns
    changeset = account_changeset(account, params, slug_history)
    Map.has_key?(changeset.changes, :slug)
  end

  defp sensitive_change?(_event, _params, _socket), do: false

  def handle_params(%{"item" => item}, _uri, %{assigns: %{live_action: :usage}} = socket)
      when item in @usage_items do
    {:noreply, assign(socket, usage_panel: load_usage_panel(socket, item, 1, ""))}
  end

  def handle_params(_params, _uri, %{assigns: %{live_action: :usage}}) do
    raise PortalWeb.LiveErrors.NotFoundError
  end

  def handle_params(_params, _uri, %{assigns: %{live_action: :swag}} = socket) do
    if Billing.paid_plan?(socket.assigns.account) do
      form = to_form(swag_changeset(%{"name" => socket.assigns.subject.actor.name}), as: :swag)
      {:noreply, assign(socket, usage_panel: nil, swag_form: form)}
    else
      raise PortalWeb.LiveErrors.NotFoundError
    end
  end

  def handle_params(params, _uri, %{assigns: %{live_action: action}} = socket)
      when action in [:billing_address, :billing_email] do
    %{account: account, billing_provisioned: provisioned, billing_plan_type: plan} =
      socket.assigns

    if provisioned and plan != :enterprise do
      socket = close_panels(socket)
      stripe = account.metadata.stripe

      case action do
        :billing_address ->
          changeset = BillingAddress.changeset(stripe.billing_address || %BillingAddress{}, %{})
          socket = assign(socket, continue_to_portal: params["continue"] == "portal")
          {:noreply, assign_billing_address_form(socket, changeset)}

        :billing_email ->
          changeset = change(stripe)
          {:noreply, assign_billing_email_form(socket, changeset)}
      end
    else
      raise PortalWeb.LiveErrors.NotFoundError
    end
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, close_panels(socket)}
  end

  # The static render shows a skeleton instead, so usage is only counted once,
  # by the connected mount.
  defp load_usage(account, subject) do
    monthly_active_usage = Billing.monthly_active_usage(account)

    %{
      admins_count: Database.count_account_admin_users_for_account(subject),
      service_accounts_count: Database.count_service_accounts_for_account(subject),
      users_count: Database.count_users_for_account(subject),
      active_users_count: monthly_active_usage.seats,
      adhoc_service_accounts_count: monthly_active_usage.adhoc_service_accounts,
      sites_count: Database.count_groups_for_account(subject)
    }
  end

  def render(assigns) do
    ~H"""
    <div id="account-settings" class="flex flex-col h-full relative" phx-hook="OpenURL">
      <Navigation.settings_nav
        account={@account}
        current_path={@current_path}
      >
        <:actions>
          <Form.button phx-click="open_edit_account" size="xs">
            <Core.icon name="ri-pencil-line" class="w-3 h-3" /> Edit
          </Form.button>
        </:actions>
      </Navigation.settings_nav>

      <%!-- Two-column body --%>
      <div class="flex flex-1 bg-surface overflow-hidden">
        <%!-- Left column: plan + features + danger zone --%>
        <div class="w-80 shrink-0 border-r border-border p-6 overflow-y-auto">
          <%!-- Plan card --%>
          <div class="rounded border border-border bg-raised p-4 space-y-3">
            <div class="flex items-center justify-between gap-2">
              <span class="text-xs font-semibold tracking-widest uppercase text-subtle">
                Plan
              </span>
              <span class="text-[10px] font-semibold px-1.5 py-0.5 rounded bg-violet-100 text-violet-700 dark:bg-violet-900/40 dark:text-violet-300">
                {plan_name(@account)}
              </span>
            </div>
            <dl
              :if={@billing_provisioned}
              class="space-y-1.5 pt-2 border-t border-border"
            >
              <.billing_detail
                label="Billing Email"
                edit_path={
                  @billing_plan_type != :enterprise && ~p"/#{@account}/settings/account/billing_email"
                }
              >
                {@account.metadata.stripe.billing_email || "Not set"}
              </.billing_detail>
              <.billing_detail
                label="Billing Address"
                edit_path={
                  @billing_plan_type != :enterprise &&
                    ~p"/#{@account}/settings/account/billing_address"
                }
              >
                <.billing_address address={@account.metadata.stripe.billing_address} />
              </.billing_detail>
              <dt class="text-[10px] text-subtle mt-4">Support Type</dt>
              <dd class="text-xs text-body capitalize font-medium">
                {billing_support_label(@account.metadata.stripe.support_type)}
              </dd>
              <dt :if={@account.metadata.stripe.add_ons != []} class="text-[10px] text-subtle mt-4">
                Add-ons
              </dt>
              <dd
                :for={add_on <- @account.metadata.stripe.add_ons}
                class="text-xs text-body font-medium flex justify-between gap-2"
              >
                <span>{add_on.name}</span>
                <span class="tabular-nums">× {add_on.quantity}</span>
              </dd>
            </dl>
            <p
              :if={not @billing_provisioned}
              class="text-xs text-subtle pt-2 border-t border-border"
            >
              This account has not had billing provisioned.
            </p>
            <div
              :if={@billing_provisioned and @billing_plan_type == :enterprise}
              class="pt-2 border-t border-border"
            >
              <div class="rounded-lg border border-violet-200 bg-violet-50 dark:border-violet-800 dark:bg-violet-950/30 p-3 flex gap-2.5 items-start">
                <Core.icon
                  name="ri-customer-service-2-line"
                  class="w-4 h-4 shrink-0 text-link mt-0.5"
                />
                <div>
                  <p class="text-xs font-medium text-violet-700 dark:text-violet-300">
                    Enterprise Plan
                  </p>
                  <p class="text-xs text-violet-600 dark:text-violet-400 mt-0.5">
                    Contact your account manager for plan changes.
                  </p>
                </div>
              </div>
            </div>
            <Form.button
              :if={@billing_provisioned and @billing_plan_type != :enterprise}
              phx-click="open_billing_portal"
              data-open-url-reserve={Billing.billing_address_complete?(@account)}
              size="xs"
              class="w-full mt-1"
            >
              Manage plan
            </Form.button>
          </div>

          <%!-- Plan features (always shown) --%>
          <div class="mt-6 space-y-1.5">
            <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-2">
              Plan Features
            </h3>
            <.feature_row
              label="Identity Provider Sync"
              enabled={feature_enabled?(@account, :idp_sync)}
            />
            <.feature_row
              label="Internet Resource"
              enabled={feature_enabled?(@account, :internet_resource)}
            />
            <.feature_row
              label="Policy Conditions"
              enabled={feature_enabled?(@account, :policy_conditions)}
            />
            <.feature_row label="Log Sinks" enabled={feature_enabled?(@account, :log_sinks)} />
            <.feature_row
              label="Device Posture"
              enabled={feature_enabled?(@account, :device_posture)}
            />
            <.feature_row
              label="Account Slug Changes"
              enabled={feature_enabled?(@account, :slug_changes)}
            />
          </div>

          <div :if={Billing.paid_plan?(@account)} id="swag" class="mt-6">
            <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-2">
              Swag
            </h3>
            <div class="rounded border border-border bg-raised p-4 space-y-3">
              <div class="flex items-center gap-3">
                <img src={~p"/images/swag-shirt.png"} alt="" class="w-14 h-14 object-contain" />
                <p class="text-xs text-body">
                  Thanks for backing Firezone. Grab a T-shirt and a sticker pack, on us.
                </p>
              </div>
              <Form.button
                id="request-swag"
                patch={~p"/#{@account}/settings/account/swag"}
                size="xs"
                class="w-full"
              >
                Request swag
              </Form.button>
            </div>
          </div>

          <%!-- Actions (pending deletion, self-initiated, not locked) --%>
          <div
            :if={not Account.locked?(@account) and Account.pending_deletion?(@account)}
            class="mt-6"
          >
            <div class="border-t border-border mb-4"></div>
            <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-3">
              Actions
            </h3>
            <p class="text-xs text-body mb-3">
              This account is scheduled for deletion on <strong>{Calendar.strftime(@account.scheduled_deletion_at, "%B %-d, %Y")}</strong>.
            </p>
            <div
              :if={Portal.Billing.paid_plan?(@account)}
              class="mb-3 px-3 py-2 rounded border border-warning/30 bg-warning-light text-xs text-warning"
            >
              You are on a paid plan. Any remaining time left on your subscription will be lost when the account is deleted.
            </div>
            <Form.button type="button" phx-click="cancel_account_deletion" size="xs" class="w-full">
              Cancel deletion
            </Form.button>
            <Core.flash :if={@error} kind={:error} class="mt-2">
              {@error}
            </Core.flash>
          </div>

          <Form.modal
            :if={@deletion_feedback_form}
            id="deletion-feedback-modal"
            on_close="skip_deletion_feedback"
            on_cancel="skip_deletion_feedback"
          >
            <:title>Sorry Firezone didn't work out</:title>
            <:body>
              <p class="mb-4">Anything you'd like to share about your experience?</p>
              <.form
                id="deletion-feedback-form"
                for={@deletion_feedback_form}
                phx-submit="submit_deletion_feedback"
              >
                <Form.input
                  field={@deletion_feedback_form[:feedback]}
                  type="textarea"
                  placeholder="Your feedback (optional)"
                  maxlength={Deletion.feedback_max_length()}
                />
              </.form>
            </:body>
            <:cancel_button>Skip</:cancel_button>
            <:confirm_button form="deletion-feedback-form" type="submit">
              Send feedback
            </:confirm_button>
          </Form.modal>

          <%!-- Danger Zone --%>
          <div
            :if={
              not Account.locked?(@account) and not Account.pending_deletion?(@account) and
                not Account.in_region_transfer?(@account)
            }
            class="mt-6"
          >
            <div class="border-t border-border mb-4"></div>
            <h3 class="text-[10px] font-semibold tracking-widest uppercase text-error mb-3">
              Danger Zone
            </h3>

            <button
              :if={not @confirm_delete_account}
              type="button"
              phx-click="confirm_delete_account"
              class="w-full flex items-center gap-2 px-3 py-2 rounded border border-error/20 text-xs text-error hover:bg-error-light transition-colors"
            >
              <Core.icon name="ri-delete-bin-line" class="w-4 h-4 shrink-0" /> Delete account
            </button>

            <div
              :if={@confirm_delete_account}
              class="px-3 py-2.5 rounded border border-error/20 bg-error-light"
            >
              <p class="text-xs font-medium text-error mb-1">
                Delete this account?
              </p>
              <p class="text-xs text-error/70 mb-3">
                This will <strong>immediately disable</strong>
                your account and <strong>permanently delete</strong> all data after 7 days.
              </p>
              <p class="text-xs text-error/70 mb-1.5">
                Type <strong>{@account.slug}</strong> to confirm:
              </p>
              <form
                id="delete-account-form"
                phx-change="update_slug_confirmation"
                phx-submit="delete_account"
              >
                <input
                  type="text"
                  name="slug_confirmation"
                  value={@slug_confirmation}
                  placeholder={@account.slug}
                  autocomplete="off"
                  class="w-full mb-2.5 rounded border border-error/30 bg-surface px-2 py-1.5 text-xs text-heading placeholder:text-subtle focus:outline-none focus:ring-1 focus:ring-error/40"
                />
                <div class="flex items-center gap-1.5">
                  <Form.button type="button" phx-click="cancel_delete_account" size="xs">
                    Cancel
                  </Form.button>
                  <Form.button
                    type="submit"
                    disabled={@slug_confirmation != @account.slug}
                    style="danger"
                    size="xs"
                  >
                    Delete
                  </Form.button>
                </div>
              </form>
              <Core.flash :if={@error} kind={:error} class="mt-2">
                {@error}
              </Core.flash>
            </div>
          </div>
        </div>

        <%!-- Right column: usage --%>
        <div class="flex-1 overflow-y-auto p-6">
          <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-4">
            Usage
          </h3>
          <SettingsComponents.skeleton
            :if={is_nil(@usage)}
            id="usage-skeleton"
            rows={3}
            class="max-w-2xl"
          />
          <div :if={@usage} id="usage" class="space-y-4 max-w-2xl">
            <.usage_bar
              :if={not is_nil(effective_limit(@account, :monthly_active_users_count))}
              label="Seats"
              patch={~p"/#{@account}/settings/account/usage/seats"}
              description="Users and service accounts with a device active in the last month"
              used={@usage.active_users_count}
              limit={effective_limit(@account, :monthly_active_users_count)}
            />
            <.usage_bar
              :if={(effective_limit(@account, :adhoc_service_accounts_count) || 0) > 0}
              label="Ad hoc Service Accounts"
              patch={~p"/#{@account}/settings/account/usage/adhoc_service_accounts"}
              description="Active service accounts that do not take a seat"
              used={@usage.adhoc_service_accounts_count}
              limit={effective_limit(@account, :adhoc_service_accounts_count)}
            />
            <.usage_unlimited
              :if={is_nil(effective_limit(@account, :users_count))}
              label="Users"
              patch={~p"/#{@account}/settings/account/usage/users"}
              used={@usage.users_count}
            />
            <.usage_bar
              :if={not is_nil(effective_limit(@account, :users_count))}
              label="Users"
              patch={~p"/#{@account}/settings/account/usage/users"}
              used={@usage.users_count}
              limit={effective_limit(@account, :users_count)}
            />
            <.usage_unlimited
              :if={is_nil(effective_limit(@account, :service_accounts_count))}
              label="Service Accounts"
              patch={~p"/#{@account}/settings/account/usage/service_accounts"}
              used={@usage.service_accounts_count}
            />
            <.usage_bar
              :if={not is_nil(effective_limit(@account, :service_accounts_count))}
              label="Service Accounts"
              patch={~p"/#{@account}/settings/account/usage/service_accounts"}
              used={@usage.service_accounts_count}
              limit={effective_limit(@account, :service_accounts_count)}
            />
            <.usage_unlimited
              :if={is_nil(effective_limit(@account, :account_admin_users_count))}
              label="Admins"
              patch={~p"/#{@account}/settings/account/usage/admins"}
              used={@usage.admins_count}
            />
            <.usage_bar
              :if={not is_nil(effective_limit(@account, :account_admin_users_count))}
              label="Admins"
              patch={~p"/#{@account}/settings/account/usage/admins"}
              used={@usage.admins_count}
              limit={effective_limit(@account, :account_admin_users_count)}
            />
            <.usage_unlimited
              :if={is_nil(effective_limit(@account, :sites_count))}
              label="Sites"
              patch={~p"/#{@account}/settings/account/usage/sites"}
              used={@usage.sites_count}
            />
            <.usage_bar
              :if={not is_nil(effective_limit(@account, :sites_count))}
              label="Sites"
              patch={~p"/#{@account}/settings/account/usage/sites"}
              used={@usage.sites_count}
              limit={effective_limit(@account, :sites_count)}
            />
          </div>

          <div :if={@data_residency_region != :on_prem} id="data-residency" class="mt-8 max-w-2xl">
            <h3 class="text-[10px] font-semibold tracking-widest uppercase text-subtle mb-4">
              Data Residency
            </h3>
            <div class="rounded border border-border bg-raised p-4 space-y-3">
              <div class="flex items-center gap-2">
                <Page.residency_flag region={@data_residency_region} />
                <span class="text-sm text-body font-medium">
                  Cloud region: <strong>{Page.data_residency_name(@data_residency_region)}</strong>
                </span>
              </div>
              <p class="text-xs text-subtle">Your account data is stored in:</p>
              <ul class="text-xs text-body space-y-1">
                <li
                  :for={{city, country} <- Page.data_residency_locations(@data_residency_region)}
                  class="flex items-center gap-1.5"
                >
                  <Core.icon name="ri-map-pin-line" class="w-3.5 h-3.5 text-subtle" />
                  {city}, {country}
                </li>
              </ul>
              <p class="text-xs text-subtle">
                <a
                  href="https://www.firezone.dev/kb/architecture/regional-availability"
                  target="_blank"
                  rel="noopener"
                  class={Core.link_style()}
                >
                  Learn more about Firezone Cloud regions.
                </a>
              </p>
              <div :if={@region_transfer_enabled} class="pt-3 border-t border-border">
                <Form.button id="request-region-transfer" phx-click="open_region_transfer" size="xs">
                  Request transfer to the {Page.data_residency_name(
                    Page.other_region(@data_residency_region)
                  )} region
                </Form.button>
              </div>
            </div>
          </div>

          <Form.modal
            :if={@region_transfer_open}
            id="region-transfer-modal"
            on_close="close_region_transfer"
            on_cancel="close_region_transfer"
            on_confirm="request_region_transfer"
          >
            <:title>
              Transfer your account to the {Page.data_residency_name(
                Page.other_region(@data_residency_region)
              )} region?
            </:title>
            <:body>
              <div class="space-y-3 text-sm text-body">
                <p>
                  This opens a support request to move your account, and all of its data, to the {Page.data_residency_name(
                    Page.other_region(@data_residency_region)
                  )} region.
                  Firezone support will contact <strong>{@subject.actor.email}</strong>
                  to schedule the transfer.
                </p>
                <p>
                  The transfer needs a maintenance window of up to 8 hours. During that window
                  your account is disabled: nobody can sign in, Clients cannot connect, and
                  Gateways are offline.
                </p>
                <p>
                  After the transfer, every session, Gateway token, service account token, and
                  API token is invalid. Users sign in again, and a sign-in on the old portal
                  redirects to the new one.
                </p>
                <p>
                  Clients at these versions or later switch to the new region on their own, so
                  they need no configuration change: macOS and iOS 1.5.24, Android 1.5.18,
                  Windows and Linux 1.5.20. Older Clients, headless Clients, and Gateways need
                  the new URLs: set the auth URL to
                  <code>{Page.portal_url(Page.other_region(@data_residency_region))}</code>
                  and the API URL to <code>{Page.api_url(Page.other_region(@data_residency_region))}</code>.
                  Each Gateway also needs a new token, and headless Clients need new service
                  account tokens. Recreate every API token and reconnect your MCP clients.
                </p>
                <p>
                  Before the transfer, add
                  <code>{Page.portal_url(Page.other_region(@data_residency_region))}/auth/oidc/callback</code>
                  as an additional redirect URI in your identity provider for every Okta and
                  custom OIDC authentication provider, so users can sign in after the move.
                </p>
                <p>
                  Logs are not moved. They are deleted from the old region when the transfer
                  completes, and that region's database backups expire 30 days later.
                </p>
                <p :if={Portal.Billing.paid_plan?(@account)}>
                  Your billing moves too. We recreate your subscription under a new billing
                  customer in the {Page.data_residency_name(Page.other_region(@data_residency_region))} region,
                  apply any remaining credit at the exchange rate on the day of the transfer, and
                  bill in {billing_currency(Page.other_region(@data_residency_region))} from then on.
                </p>
              </div>
            </:body>
            <:cancel_button>Cancel</:cancel_button>
            <:confirm_button>Send request</:confirm_button>
          </Form.modal>
        </div>
      </div>

      <.usage_panel account={@account} panel={@usage_panel} />

      <.swag_panel account={@account} form={@swag_form} />

      <.billing_email_panel form={@billing_email_form} />

      <.billing_address_panel
        form={@billing_address_form}
        continue_to_portal={@continue_to_portal}
        address_complete?={Billing.billing_address_complete?(@account)}
      />

      <.edit_account_panel
        form={if(@edit_account_open, do: @account_form)}
        account={@account}
        slug_changes_left={slug_changes_left(@slug_history)}
      />
    </div>
    """
  end

  attr :label, :string, required: true
  attr :edit_path, :any, required: true, doc: "No edit button is shown when this is false"
  slot :inner_block, required: true

  defp billing_detail(assigns) do
    ~H"""
    <dt class="flex items-center justify-between text-[10px] text-subtle not-first:mt-4">
      {@label}
      <Form.icon_button
        :if={@edit_path}
        icon="ri-pencil-line"
        title={"Edit #{String.downcase(@label)}"}
        size="xs"
        class="-my-1 -mr-1"
        phx-click={JS.patch(@edit_path)}
      />
    </dt>
    <dd class="text-xs text-body font-medium break-words">{render_slot(@inner_block)}</dd>
    """
  end

  attr :address, :any, required: true

  defp billing_address(%{address: nil} = assigns) do
    ~H"""
    Not set
    """
  end

  defp billing_address(assigns) do
    %{city: city, state: state, postal_code: postal_code, country: country} = assigns.address
    region = join_present([state, postal_code], " ")

    lines = [
      assigns.address.line1,
      assigns.address.line2,
      join_present([city, region], ", "),
      country && Portal.Geo.country_common_name!(country)
    ]

    assigns = assign(assigns, text: join_present(lines, "\n"))

    ~H"""
    <span class="whitespace-pre-line">{@text}</span>
    """
  end

  defp feature_row(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <Core.icon
        :if={@enabled}
        name="ri-check-line"
        class="w-3.5 h-3.5 shrink-0 text-success"
      />
      <Core.icon
        :if={not @enabled}
        name="ri-subtract-line"
        class="w-3.5 h-3.5 shrink-0 text-subtle"
      />
      <span class={[
        "text-xs",
        @enabled && "text-heading",
        not @enabled && "text-subtle"
      ]}>
        {@label}
      </span>
    </div>
    """
  end

  defp usage_bar(assigns) do
    assigns = assign_new(assigns, :description, fn -> nil end)

    over? =
      is_integer(assigns.used) and is_integer(assigns.limit) and assigns.used > assigns.limit

    assigns = assign(assigns, :over?, over?)

    ~H"""
    <.link
      patch={@patch}
      class="block -mx-2 px-2 py-1.5 rounded hover:bg-raised transition-colors group/usage"
    >
      <div class="flex items-baseline justify-between mb-1.5">
        <div class="flex items-center gap-1.5 min-w-0">
          <span class="text-xs font-medium text-heading">{@label}</span>
          <span :if={@description} class="text-xs text-subtle truncate">
            — {@description}
          </span>
        </div>
        <span class={[
          "text-xs tabular-nums shrink-0 ml-4",
          @over? && "text-danger",
          not @over? && "text-body"
        ]}>
          {@used} / {@limit}
        </span>
      </div>
      <div class="h-1.5 rounded-full bg-raised border border-border overflow-hidden">
        <div
          id={"progress-#{@label |> String.downcase() |> String.replace(" ", "-")}"}
          phx-hook="ProgressBar"
          data-pct={bar_pct(@used, @limit)}
          class={[
            "h-full rounded-full transition-all",
            @over? && "bg-danger",
            not @over? && "bg-brand"
          ]}
        >
        </div>
      </div>
    </.link>
    """
  end

  defp usage_unlimited(assigns) do
    ~H"""
    <.link
      patch={@patch}
      class="block -mx-2 px-2 py-1.5 rounded hover:bg-raised transition-colors group/usage"
    >
      <div class="flex items-baseline justify-between mb-1.5">
        <span class="text-xs font-medium text-heading">{@label}</span>
        <span class="text-xs tabular-nums shrink-0 ml-4 text-body">
          {@used} used · <span class="text-subtle">Unlimited</span>
        </span>
      </div>
      <div class="h-1.5 rounded-full bg-raised border border-border overflow-hidden"></div>
    </.link>
    """
  end

  defp bar_pct(used, limit) when is_integer(used) and is_integer(limit) and limit > 0 do
    min(div(used * 100, limit), 100)
  end

  defp bar_pct(_, _), do: 0

  attr :account, :any, required: true
  attr :panel, :map, default: nil

  defp usage_panel(assigns) do
    ~H"""
    <div
      id="usage-panel"
      class={[
        "absolute inset-y-0 right-0 z-10 flex flex-col w-full lg:w-3/4 xl:w-1/2",
        "bg-elevated border-l border-border-strong",
        "shadow-[-4px_0px_20px_rgba(0,0,0,0.07)]",
        "transition-transform duration-200 ease-in-out",
        if(@panel, do: "translate-x-0", else: "translate-x-full")
      ]}
      phx-window-keydown="handle_keydown"
      phx-key="Escape"
    >
      <div :if={@panel} class="flex flex-col h-full overflow-hidden">
        <Form.panel_header title={@panel.title} close_event="close_usage_panel" />
        <div class="shrink-0 flex items-center gap-4 px-5 py-3 border-b border-border">
          <p class="flex-1 min-w-0 text-xs text-subtle">{@panel.description}</p>
          <form id="usage-filter-form" phx-change="filter_usage" phx-submit="filter_usage">
            <div class="relative">
              <Core.icon
                name="ri-search-line"
                class="absolute left-2 top-1/2 -translate-y-1/2 w-3 h-3 text-subtle"
              />
              <input
                type="text"
                value={@panel.filter}
                placeholder={
                  if @panel.kind == :sites,
                    do: "Filter by name...",
                    else: "Filter by name or email..."
                }
                phx-debounce="300"
                name="filter"
                autocomplete="off"
                data-1p-ignore
                class="pl-6 pr-2 py-1 text-xs rounded border bg-input border-input-border text-heading placeholder:text-subtle outline-none focus:border-border-focus focus:ring-1 focus:ring-border-focus/30 transition-colors w-48"
              />
            </div>
          </form>
        </div>

        <div class="flex-1 overflow-y-auto">
          <SettingsComponents.skeleton
            :if={is_nil(@panel.rows)}
            id="usage-panel-skeleton"
            rows={5}
            class="p-5"
          />
          <p
            :if={@panel.rows == []}
            id="usage-panel-empty"
            class="px-5 py-8 text-center text-sm text-subtle"
          >
            {if @panel.filter == "", do: "Nothing to show.", else: "Nothing matches your filter."}
          </p>
          <table
            :if={@panel.rows not in [nil, []] and @panel.kind == :actors}
            class="w-full text-xs table-fixed"
          >
            <thead class="sticky top-0 bg-surface z-10">
              <tr class="border-b border-border text-subtle">
                <th class="text-left px-5 py-2 font-medium w-2/5">Name</th>
                <th class="text-left px-4 py-2 font-medium w-2/5">Device</th>
                <th class="text-left px-4 py-2 font-medium">Last connected</th>
              </tr>
            </thead>
            <tbody id="usage-panel-rows">
              <tr
                :for={row <- @panel.rows}
                id={"usage-actor-#{row.actor.id}"}
                phx-click={JS.navigate(~p"/#{@account}/actors/#{row.actor}")}
                class="border-b border-border hover:bg-raised cursor-pointer"
              >
                <td class="px-5 py-2">
                  <.link
                    navigate={~p"/#{@account}/actors/#{row.actor}"}
                    class="flex items-center gap-2.5 min-w-0"
                  >
                    <ActorComponents.actor_avatar account={@account} actor={row.actor} />
                    <span class="text-sm font-medium text-heading truncate">{row.actor.name}</span>
                  </.link>
                </td>
                <td class="px-4 py-2">
                  <span
                    :if={row.device}
                    class="inline-flex items-center gap-1 max-w-full px-1.5 py-0.5 rounded border border-border bg-surface text-body"
                    title={DeviceComponents.os_name_and_version(row.device.last_seen_user_agent)}
                  >
                    <Core.icon
                      name={DeviceComponents.os_icon_name(row.device.last_seen_user_agent)}
                      class="w-3.5 h-3.5 shrink-0"
                    />
                    <span class="truncate">{row.device.name}</span>
                  </span>
                  <span :if={is_nil(row.device)} class="text-subtle">None</span>
                </td>
                <td class="px-4 py-2 text-subtle">
                  <Core.relative_datetime datetime={row.actor.last_seen_at} popover={false} />
                </td>
              </tr>
            </tbody>
          </table>
          <table
            :if={@panel.rows not in [nil, []] and @panel.kind == :sites}
            class="w-full text-xs table-fixed"
          >
            <thead class="sticky top-0 bg-surface z-10">
              <tr class="border-b border-border text-subtle">
                <th class="text-left px-5 py-2 font-medium w-4/5">Name</th>
                <th class="text-left px-4 py-2 font-medium">Gateways</th>
              </tr>
            </thead>
            <tbody id="usage-panel-rows">
              <tr
                :for={row <- @panel.rows}
                id={"usage-site-#{row.site.id}"}
                phx-click={JS.navigate(~p"/#{@account}/sites/#{row.site}")}
                class="border-b border-border hover:bg-raised cursor-pointer"
              >
                <td class="px-5 py-2.5">
                  <.link
                    navigate={~p"/#{@account}/sites/#{row.site}"}
                    class="flex items-center gap-2.5 min-w-0"
                  >
                    <Core.icon name="ri-building-line" class="w-4 h-4 text-subtle shrink-0" />
                    <span class="text-sm font-medium text-heading truncate">{row.site.name}</span>
                  </.link>
                </td>
                <td class="px-4 py-2.5 text-body tabular-nums">{row.gateways_count}</td>
              </tr>
            </tbody>
          </table>
        </div>

        <div
          :if={@panel.pages > 1}
          class="shrink-0 flex items-center justify-between px-5 py-2.5 border-t border-border bg-raised"
        >
          <span class="text-xs text-subtle">
            Page {@panel.page} of {@panel.pages}
            <span class="text-subtle">({@panel.total} total)</span>
          </span>
          <div class="flex items-center gap-1">
            <Form.icon_button
              style="outline"
              icon="ri-arrow-left-s-line"
              title="Previous page"
              phx-click="prev_usage_page"
              disabled={@panel.page <= 1}
            />
            <Form.icon_button
              style="outline"
              icon="ri-arrow-right-s-line"
              title="Next page"
              phx-click="next_usage_page"
              disabled={@panel.page >= @panel.pages}
            />
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :account, :any, required: true
  attr :slug_changes_left, :integer, required: true

  defp edit_account_panel(assigns) do
    assigns =
      assign(assigns,
        slug_changes_per_window: @slug_changes_per_window,
        slug_change_window_days: @slug_change_window_days
      )

    ~H"""
    <Form.form_panel
      id="account"
      form={@form}
      title="Edit Account"
      submit_label="Save"
      submit_disabled={@form && not @form.source.valid?}
      close_event="close_edit_account"
      phx-change="change_account"
      phx-submit="submit_account"
    >
      <Form.input
        field={@form[:name]}
        label="Account Name"
        phx-debounce="300"
      />
      <div :if={not Account.slug_changes_enabled?(@account)}>
        <Form.input field={@form[:slug]} type="readonly" label="Account Slug" />
        <p id="slug-help" class="mt-2 text-xs text-subtle">
          The slug is the first part of your portal URL and what users type to sign in.
          Slug changes are available on the Team plan and higher.
        </p>
      </div>
      <div :if={Account.slug_changes_enabled?(@account)}>
        <Form.input
          field={@form[:slug]}
          label="Account Slug"
          phx-debounce="300"
          autocomplete="off"
          spellcheck="false"
        />
        <div id="slug-help" class="mt-2 space-y-1.5 text-xs text-subtle">
          <p>
            The slug is the first part of your portal URL and what users type to sign in.
            Lowercase letters, numbers, and underscores only.
          </p>
          <p>
            Old slugs keep working: links that use them redirect to the new slug,
            and no other account can claim them. Your account ID
            <span class="font-mono text-heading">{@account.id}</span>
            always works in place of the slug.
          </p>
          <p>
            You can pick up to {@slug_changes_per_window} new slugs every {@slug_change_window_days} days.
            Switching back to a slug you used before does not count.
            <span :if={@slug_changes_left > 0} class="text-heading">
              {@slug_changes_left} left.
            </span>
            <span :if={@slug_changes_left == 0} class="text-warning">
              None left right now.
            </span>
          </p>
        </div>
      </div>
    </Form.form_panel>
    """
  end

  attr :account, :any, required: true
  attr :form, :any, default: nil

  defp swag_panel(assigns) do
    assigns = assign(assigns, shirt_sizes: @shirt_sizes)

    ~H"""
    <Form.form_panel
      id="swag"
      form={@form}
      title="Get Firezone swag"
      submit_label="Send request"
      submit_disabled={@form && not @form.source.valid?}
      close_event="close_swag"
      phx-change="change_swag"
      phx-submit="submit_swag"
    >
      <div class="flex items-center justify-center gap-4 rounded border border-border bg-raised p-4">
        <img
          src={~p"/images/swag-shirt.png"}
          alt="Black Firezone T-shirt with the orange Firezone logo"
          class="h-28 object-contain"
        />
        <img
          src={~p"/images/swag-sticker.png"}
          alt="Firezone sticker"
          class="h-24 object-contain"
        />
      </div>
      <p class="text-sm text-body">
        A Firezone T-shirt and a sticker pack, on the house. Tell us your size and where to
        send it. We ship within the continental US only.
      </p>
      <Form.input field={@form[:name]} label="Full name" autocomplete="name" required />
      <Form.input
        field={@form[:address]}
        label="Street address"
        autocomplete="street-address"
        required
      />
      <Form.input field={@form[:city]} label="City" autocomplete="address-level2" required />
      <div class="grid grid-cols-2 gap-3">
        <Form.input field={@form[:state]} label="State" autocomplete="address-level1" required />
        <Form.input field={@form[:zip]} label="Zip code" autocomplete="postal-code" required />
      </div>
      <Form.input
        field={@form[:shirt_size]}
        type="select"
        label="T-shirt size"
        prompt="Select your size"
        options={@shirt_sizes}
        required
      />
    </Form.form_panel>
    """
  end

  attr :form, :any, default: nil

  defp billing_email_panel(assigns) do
    ~H"""
    <Form.form_panel
      id="billing-email"
      form={@form}
      title="Billing email"
      submit_label="Save"
      close_event="close_billing_panel"
      phx-change="change_billing_email"
      phx-submit="submit_billing_email"
    >
      <p class="text-sm text-body">Invoices and receipts are sent to this address.</p>
      <Form.input
        field={@form[:billing_email]}
        type="email"
        label="Billing email"
        autocomplete="email"
        phx-debounce="300"
        required
      />
    </Form.form_panel>
    """
  end

  attr :form, :any, default: nil
  attr :continue_to_portal, :boolean, required: true
  attr :address_complete?, :boolean, required: true

  defp billing_address_panel(assigns) do
    ~H"""
    <Form.form_panel
      id="billing-address"
      form={@form}
      title="Billing address"
      submit_label={if(@continue_to_portal, do: "Save and continue", else: "Save")}
      close_event="close_billing_panel"
      phx-change="change_billing_address"
      phx-submit="submit_billing_address"
      data-open-url-reserve={@continue_to_portal}
    >
      <Core.flash :if={@continue_to_portal and not @address_complete?} kind={:info_inline}>
        Your billing address is required to manage your Firezone plan.
      </Core.flash>
      <Form.input
        field={@form[:country]}
        type="select"
        label="Country"
        prompt="Select your country"
        options={Portal.Geo.all_country_options!()}
        required
      />
      <Form.input
        field={@form[:line1]}
        label="Street address"
        autocomplete="address-line1"
        required
      />
      <Form.input
        field={@form[:line2]}
        label="Suite, unit or floor (optional)"
        autocomplete="address-line2"
      />
      <Form.input field={@form[:city]} label="City" autocomplete="address-level2" required />
      <div class="grid grid-cols-2 gap-3">
        <Form.input
          field={@form[:state]}
          label="State or region"
          autocomplete="address-level1"
        />
        <Form.input field={@form[:postal_code]} label="Postal code" autocomplete="postal-code" />
      </div>
    </Form.form_panel>
    """
  end

  defp feature_enabled?(account, feature) do
    features = account.features || %Portal.Accounts.Features{}
    Map.get(features, feature) == true
  end

  defp plan_name(%{metadata: %{stripe: %{product_name: name}}})
       when is_binary(name) and name != "",
       do: name

  defp plan_name(_), do: "Starter"

  @starter_limits %{
    users_count: 6,
    monthly_active_users_count: nil,
    service_accounts_count: 10,
    sites_count: 10,
    account_admin_users_count: 1
  }

  @spec effective_limit(Portal.Account.t(), atom()) :: integer() | nil
  defp effective_limit(account, field) do
    db_value = account.limits && Map.get(account.limits, field)

    if is_nil(db_value) and plan_name(account) == "Starter" do
      Map.get(@starter_limits, field)
    else
      db_value
    end
  end

  defp billing_support_label("email"), do: "Email"
  defp billing_support_label("email_and_slack"), do: "Email & Slack"
  defp billing_support_label(_), do: "Community"

  def handle_event("close_usage_panel", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/account")}
  end

  def handle_event(
        "handle_keydown",
        %{"key" => "Escape"},
        %{assigns: %{usage_panel: %{}}} = socket
      ) do
    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/account")}
  end

  def handle_event("handle_keydown", _params, socket), do: {:noreply, socket}

  def handle_event(
        "filter_usage",
        %{"filter" => filter},
        %{assigns: %{usage_panel: %{item: item}}} = socket
      )
      when is_binary(filter) do
    {:noreply, assign(socket, usage_panel: load_usage_panel(socket, item, 1, filter))}
  end

  def handle_event(
        "prev_usage_page",
        _params,
        %{assigns: %{usage_panel: %{page: page} = panel}} = socket
      )
      when page > 1 do
    {:noreply,
     assign(socket, usage_panel: load_usage_panel(socket, panel.item, page - 1, panel.filter))}
  end

  def handle_event(
        "next_usage_page",
        _params,
        %{assigns: %{usage_panel: %{page: page, pages: pages} = panel}} = socket
      )
      when page < pages do
    {:noreply,
     assign(socket, usage_panel: load_usage_panel(socket, panel.item, page + 1, panel.filter))}
  end

  def handle_event(event, _params, socket)
      when event in ["filter_usage", "prev_usage_page", "next_usage_page"] do
    {:noreply, socket}
  end

  def handle_event("open_edit_account", _params, socket) do
    account = socket.assigns.account
    slug_history = Database.list_account_slugs(socket.assigns.subject)

    {:noreply,
     assign(socket,
       edit_account_open: true,
       slug_history: slug_history,
       account_form: to_form(account_changeset(account, %{}, slug_history))
     )}
  end

  def handle_event("close_edit_account", _params, socket) do
    {:noreply, assign(socket, edit_account_open: false)}
  end

  def handle_event("change_account", %{"account" => params}, socket) do
    changeset =
      socket.assigns.account
      |> account_changeset(params, socket.assigns.slug_history)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, account_form: to_form(changeset))}
  end

  def handle_event("submit_account", %{"account" => params}, socket) do
    account = socket.assigns.account
    slug_history = Database.list_account_slugs(socket.assigns.subject)
    changeset = account_changeset(account, params, slug_history)

    case Database.update_account(changeset, socket.assigns.subject) do
      {:ok, %{slug: slug} = updated_account} when slug != account.slug ->
        {:noreply, push_navigate(socket, to: ~p"/#{updated_account}/settings/account")}

      {:ok, updated_account} ->
        {:noreply,
         assign(socket,
           account: updated_account,
           edit_account_open: false,
           slug_history: slug_history,
           account_form: to_form(account_changeset(updated_account, %{}, slug_history))
         )}

      {:error, :reauthentication_required} ->
        {:noreply, Reauthentication.redirect_to_sign_in(socket)}

      {:error, changeset} ->
        {:noreply, assign(socket, account_form: to_form(changeset))}
    end
  end

  def handle_event(
        "open_region_transfer",
        _params,
        %{assigns: %{region_transfer_enabled: true}} = socket
      ) do
    {:noreply, assign(socket, region_transfer_open: true)}
  end

  def handle_event("open_region_transfer", _params, socket), do: {:noreply, socket}

  def handle_event("close_region_transfer", _params, socket) do
    {:noreply, assign(socket, region_transfer_open: false)}
  end

  def handle_event(
        "request_region_transfer",
        _params,
        %{assigns: %{region_transfer_enabled: false}} = socket
      ) do
    {:noreply, socket}
  end

  def handle_event("request_region_transfer", _params, socket) do
    %{account: account, subject: subject, data_residency_region: region} = socket.assigns
    to_region = Page.other_region(region)

    socket = assign(socket, region_transfer_open: false)

    with {:ok, :reserved} <- Database.reserve_support_request(account.id),
         {:ok, _email} <-
           account
           |> InternalEmail.region_transfer_request_email(
             subject,
             Page.data_residency_name(region),
             Page.data_residency_name(to_region)
           )
           |> Portal.Mailer.deliver() do
      {:noreply,
       put_flash(
         socket,
         :success,
         "Request sent. Firezone support will contact you at #{subject.actor.email} to schedule the transfer."
       )}
    else
      {:error, :rate_limited} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You already sent a request today. Firezone support will contact you."
         )}

      {:error, reason} ->
        Logger.error("Failed to send region transfer request", reason: inspect(reason))

        {:noreply,
         put_flash(socket, :error, "Could not send the request. Please try again later.")}
    end
  end

  def handle_event("close_swag", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/account")}
  end

  def handle_event("change_swag", %{"swag" => params}, %{assigns: %{swag_form: %{}}} = socket) do
    changeset = params |> swag_changeset() |> Map.put(:action, :validate)
    {:noreply, assign(socket, swag_form: to_form(changeset, as: :swag))}
  end

  def handle_event("submit_swag", %{"swag" => params}, %{assigns: %{swag_form: %{}}} = socket) do
    %{account: account, subject: subject} = socket.assigns

    with true <- Billing.paid_plan?(account),
         {:ok, request} <- apply_action(swag_changeset(params), :insert),
         {:ok, :reserved} <- Database.reserve_support_request(account.id),
         {:ok, _email} <-
           account
           |> InternalEmail.swag_request_email(subject, request)
           |> Portal.Mailer.deliver() do
      {:noreply,
       socket
       |> put_flash(
         :success,
         "Request sent! Firezone support will email #{subject.actor.email} if we need anything else."
       )
       |> push_patch(to: ~p"/#{account}/settings/account")}
    else
      false ->
        {:noreply, socket}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, swag_form: to_form(changeset, as: :swag))}

      {:error, :rate_limited} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You already sent a few requests today. Please try again tomorrow."
         )}

      {:error, reason} ->
        Logger.error("Failed to send swag request", reason: inspect(reason))

        {:noreply,
         put_flash(socket, :error, "Could not send the request. Please try again later.")}
    end
  end

  def handle_event(event, _params, socket) when event in ["change_swag", "submit_swag"] do
    {:noreply, socket}
  end

  def handle_event("open_billing_portal", _params, socket) do
    Portal.Analytics.update_marketing_attribution(
      socket.assigns.account,
      socket.assigns.marketing_attribution
    )

    if Billing.billing_address_complete?(socket.assigns.account) do
      open_billing_portal(socket)
    else
      collect_billing_address(socket)
    end
  end

  def handle_event("close_billing_panel", _params, socket) do
    {:noreply, push_patch(socket, to: ~p"/#{socket.assigns.account}/settings/account")}
  end

  def handle_event(
        "change_billing_address",
        %{"billing_address" => params},
        %{assigns: %{billing_address_form: %{}}} = socket
      ) do
    changeset = params |> Billing.billing_address_changeset() |> Map.put(:action, :validate)
    {:noreply, assign_billing_address_form(socket, changeset)}
  end

  def handle_event(
        "submit_billing_address",
        %{"billing_address" => params},
        %{assigns: %{billing_address_form: %{}}} = socket
      ) do
    %{account: account, subject: subject} = socket.assigns

    case Billing.update_billing_address(account, params, subject) do
      {:ok, account} when socket.assigns.continue_to_portal ->
        open_billing_portal(assign(socket, account: account))

      {:ok, account} ->
        billing_saved(socket, account, "Billing address updated.")

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign_billing_address_form(changeset)
         |> push_event("close_open_url", %{})}

      {:error, reason} ->
        billing_unavailable(socket, reason)
    end
  end

  def handle_event(
        "change_billing_email",
        %{"billing_email" => params},
        %{assigns: %{billing_email_form: %{}}} = socket
      ) do
    changeset = params |> Billing.billing_email_changeset() |> Map.put(:action, :validate)
    {:noreply, assign_billing_email_form(socket, changeset)}
  end

  def handle_event(
        "submit_billing_email",
        %{"billing_email" => params},
        %{assigns: %{billing_email_form: %{}}} = socket
      ) do
    %{account: account, subject: subject} = socket.assigns

    case Billing.update_billing_email(account, params, subject) do
      {:ok, account} ->
        billing_saved(socket, account, "Billing email updated.")

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign_billing_email_form(socket, changeset)}

      {:error, reason} ->
        billing_unavailable(socket, reason)
    end
  end

  def handle_event(event, _params, socket)
      when event in ~w[change_billing_address submit_billing_address change_billing_email submit_billing_email] do
    {:noreply, socket}
  end

  def handle_event("cancel_account_deletion", _params, socket) do
    account = socket.assigns.account

    if Account.locked?(account) do
      {:noreply, assign(socket, error: "This account is locked and cannot be modified.")}
    else
      case Deletion.cancel_account_deletion(account, socket.assigns.subject) do
        {:ok, updated_account} ->
          {:noreply, assign(socket, account: updated_account, error: nil)}

        {:error, _reason} ->
          {:noreply, assign(socket, error: "Failed to cancel deletion. Please try again.")}
      end
    end
  end

  def handle_event("confirm_delete_account", _params, socket) do
    {:noreply, assign(socket, confirm_delete_account: true, error: nil)}
  end

  def handle_event("cancel_delete_account", _params, socket) do
    {:noreply, assign(socket, confirm_delete_account: false, slug_confirmation: "", error: nil)}
  end

  def handle_event("update_slug_confirmation", %{"slug_confirmation" => value}, socket) do
    {:noreply, assign(socket, slug_confirmation: value)}
  end

  def handle_event("delete_account", _params, socket) do
    account = socket.assigns.account

    cond do
      Account.locked?(account) ->
        {:noreply, assign(socket, error: "This account is locked and cannot be modified.")}

      socket.assigns.slug_confirmation == account.slug ->
        attrs = %{
          is_disabled: true,
          scheduled_deletion_at: DateTime.add(DateTime.utc_now(), 7, :day)
        }

        case Deletion.schedule_account_deletion(account, attrs, socket.assigns.subject) do
          {:ok, updated_account} ->
            {:noreply,
             assign(socket,
               account: updated_account,
               confirm_delete_account: false,
               slug_confirmation: "",
               deletion_feedback_form: deletion_feedback_form(),
               error: nil
             )}

          {:error, :reauthentication_required} ->
            {:noreply, Reauthentication.redirect_to_sign_in(socket)}

          {:error, _reason} ->
            {:noreply,
             assign(socket, error: "Failed to schedule account deletion. Please try again.")}
        end

      true ->
        {:noreply,
         assign(socket, slug_confirmation: "", error: "Slug does not match, please try again.")}
    end
  end

  def handle_event("submit_deletion_feedback", params, socket) do
    case params |> deletion_feedback_param() |> String.trim() do
      "" ->
        :ok

      feedback ->
        Deletion.send_deletion_feedback(socket.assigns.account, feedback, socket.assigns.subject)
    end

    {:noreply, assign(socket, deletion_feedback_form: nil)}
  end

  def handle_event("skip_deletion_feedback", _params, socket) do
    {:noreply, assign(socket, deletion_feedback_form: nil)}
  end

  # The static render shows a skeleton, so the list is only loaded once, by
  # the connected mount.
  defp load_usage_panel(socket, item, page, filter) do
    %{account: account, subject: subject} = socket.assigns
    {title, description, kind} = usage_panel_text(item, account)
    filter = String.slice(String.trim(filter), 0, 100)

    {rows, total} =
      if connected?(socket) do
        list_usage_rows(item, subject, page, filter)
      else
        {nil, 0}
      end

    %{
      item: item,
      title: title,
      description: description,
      kind: kind,
      filter: filter,
      page: page,
      pages: max(1, ceil(total / @usage_page_size)),
      total: total,
      rows: rows
    }
  end

  defp list_usage_rows("sites", subject, page, filter) do
    Database.list_sites_with_gateway_counts(subject, filter, page, @usage_page_size)
  end

  defp list_usage_rows(item, subject, page, filter) do
    {types, active_only?} = usage_actor_filter(item)

    {actors, total} =
      Database.list_actors_with_last_seen(
        subject,
        types,
        active_only?,
        filter,
        page,
        @usage_page_size
      )

    devices =
      Database.list_latest_client_device_by_actor(
        subject,
        Enum.map(actors, & &1.id),
        active_only?
      )

    {Enum.map(actors, &%{actor: &1, device: Map.get(devices, &1.id)}), total}
  end

  defp usage_actor_filter("seats"),
    do: {[:account_user, :account_admin_user, :service_account], true}

  defp usage_actor_filter("adhoc_service_accounts"), do: {[:service_account], true}
  defp usage_actor_filter("users"), do: {[:account_user, :account_admin_user], false}
  defp usage_actor_filter("service_accounts"), do: {[:service_account], false}
  defp usage_actor_filter("admins"), do: {[:account_admin_user], false}

  defp usage_panel_text("seats", account) do
    description =
      if (account.limits.adhoc_service_accounts_count || 0) == 0 do
        "Users and service accounts with a device active in the last month, most recently active first."
      else
        "Users and service accounts with a device active in the last month, most recently active first. " <>
          "Service accounts take a seat only after the ad hoc service account allowance is used up."
      end

    {"Seats", description, :actors}
  end

  defp usage_panel_text("adhoc_service_accounts", _account) do
    {"Ad hoc Service Accounts",
     "Service accounts with a device active in the last month, most recently active first.",
     :actors}
  end

  defp usage_panel_text("users", _account) do
    {"Users", "Enabled users and admins, most recently active first.", :actors}
  end

  defp usage_panel_text("service_accounts", _account) do
    {"Service Accounts", "Enabled service accounts, most recently active first.", :actors}
  end

  defp usage_panel_text("admins", _account) do
    {"Admins", "Enabled admins, most recently active first.", :actors}
  end

  defp usage_panel_text("sites", _account) do
    {"Sites", "Sites you manage, with the number of gateways in each.", :sites}
  end

  defp deletion_feedback_form do
    to_form(%{"feedback" => ""}, as: :deletion_feedback)
  end

  defp deletion_feedback_param(params) do
    case get_in(params, ["deletion_feedback", "feedback"]) do
      feedback when is_binary(feedback) -> feedback
      _ -> ""
    end
  end

  defp billing_currency(:us), do: "USD"
  defp billing_currency(:eu), do: "EUR"

  defp region_transfer_enabled?(region), do: region != :on_prem

  defp join_present(values, separator) do
    values |> Enum.filter(&present?/1) |> Enum.join(separator)
  end

  defp present?(value), do: value not in [nil, ""]

  defp close_panels(socket) do
    assign(socket,
      usage_panel: nil,
      swag_form: nil,
      billing_address_form: nil,
      billing_email_form: nil
    )
  end

  defp assign_billing_email_form(socket, changeset) do
    assign(socket, billing_email_form: to_form(changeset, as: :billing_email))
  end

  defp billing_saved(socket, account, message) do
    {:noreply,
     socket
     |> assign(account: account)
     |> put_flash(:success, message)
     |> push_patch(to: ~p"/#{account}/settings/account")}
  end

  defp assign_billing_address_form(socket, changeset) do
    assign(socket, billing_address_form: to_form(changeset, as: :billing_address))
  end

  # The browser has no tab reserved for the portal here, so an address that only
  # Stripe has is shown in the form too, and saving it opens the portal.
  defp collect_billing_address(socket) do
    case Billing.prepare_billing(socket.assigns.account, socket.assigns.subject) do
      {:ok, account} -> show_billing_address_form(socket, account)
      {:error, :billing_address_required, account} -> show_billing_address_form(socket, account)
      {:error, reason} -> billing_unavailable(socket, reason)
    end
  end

  defp show_billing_address_form(socket, account) do
    {:noreply,
     socket
     |> assign(account: account)
     |> push_patch(to: ~p"/#{account}/settings/account/billing_address?continue=portal")}
  end

  defp open_billing_portal(socket) do
    %{account: account, subject: subject} = socket.assigns
    return_url = url(~p"/#{account}/settings/account")

    with {:ok, account} <- Billing.prepare_billing(account, subject),
         {:ok, billing_portal_url} <- Billing.billing_portal_url(account, return_url, subject) do
      {:noreply,
       socket
       |> assign(account: account)
       |> push_event("open_url", %{url: billing_portal_url})
       |> push_patch(to: ~p"/#{account}/settings/account")}
    else
      {:error, :billing_address_required, account} ->
        socket
        |> push_event("close_open_url", %{})
        |> show_billing_address_form(account)

      {:error, reason} ->
        billing_unavailable(socket, reason)
    end
  end

  defp billing_unavailable(socket, reason) do
    Logger.error("Billing request failed",
      reason: inspect(reason),
      account_id: socket.assigns.account.id
    )

    {:noreply,
     socket
     |> push_event("close_open_url", %{})
     |> put_flash(:error, "Billing is temporarily unavailable. Please try again later.")}
  end

  defp swag_changeset(params) do
    types = Map.new(@swag_fields, &{&1, :string})

    {%{}, types}
    |> cast(params, @swag_fields)
    |> validate_required(@swag_fields)
    |> validate_length(:name, max: 200)
    |> validate_length(:address, max: 500)
    |> validate_length(:city, max: 200)
    |> validate_length(:state, max: 100)
    |> validate_length(:zip, max: 20)
    |> validate_inclusion(:shirt_size, @shirt_sizes)
  end

  defp account_changeset(%Account{} = account, attrs, slug_history) do
    account
    |> cast(attrs, [:name, :slug])
    |> update_change(:slug, &normalize_slug/1)
    |> Account.changeset()
    |> validate_required([:name, :slug])
    |> validate_exclusion(:slug, @reserved_slugs, message: "is reserved")
    |> validate_change(:slug, fn :slug, slug ->
      if Portal.Repo.valid_uuid?(slug), do: [slug: "may not look like an account ID"], else: []
    end)
    |> validate_slug_change(account, slug_history)
  end

  defp validate_slug_change(changeset, account, slug_history) do
    validate_change(changeset, :slug, fn :slug, slug ->
      cond do
        not Account.slug_changes_enabled?(account) ->
          [slug: "cannot be changed on your current plan"]

        Account.locked?(account) ->
          [slug: "cannot be changed while the account is locked"]

        used_before?(slug_history, slug) ->
          []

        slug_changes_left(slug_history) == 0 ->
          [
            slug:
              "can be changed at most #{@slug_changes_per_window} times every #{@slug_change_window_days} days"
          ]

        true ->
          []
      end
    end)
  end

  defp normalize_slug(nil), do: nil
  defp normalize_slug(slug), do: slug |> String.trim() |> String.downcase()

  defp used_before?(slug_history, slug) do
    Enum.any?(slug_history, &(String.downcase(&1.slug) == slug))
  end

  # The oldest row is the slug the account started with, so it never counts
  # as a change.
  defp slug_changes_left(slug_history) do
    window_start = DateTime.add(DateTime.utc_now(), -@slug_change_window_days, :day)

    recent_changes =
      slug_history
      |> Enum.drop(1)
      |> Enum.count(&(DateTime.compare(&1.inserted_at, window_start) == :gt))

    max(@slug_changes_per_window - recent_changes, 0)
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe
    alias Portal.Account
    alias Portal.Actor

    @spec update_account(Ecto.Changeset.t(), Portal.Authentication.Subject.t()) ::
            {:ok, Account.t()} | {:error, Ecto.Changeset.t() | :reauthentication_required}
    def update_account(%Ecto.Changeset{data: %Account{}} = changeset, subject) do
      changeset
      |> Safe.scoped(subject)
      |> Safe.update()
    end

    @spec list_account_slugs(Portal.Authentication.Subject.t()) :: [Portal.AccountSlug.t()]
    def list_account_slugs(subject) do
      from(s in Portal.AccountSlug, order_by: [asc: s.inserted_at, asc: s.slug])
      |> Safe.scoped(subject)
      |> Safe.all()
    end

    @spec count_account_admin_users_for_account(Portal.Authentication.Subject.t()) :: integer()
    def count_account_admin_users_for_account(subject) do
      from(a in Actor,
        where: a.is_disabled == false,
        where: a.type == :account_admin_user
      )
      |> Safe.scoped(subject)
      |> Safe.aggregate(:count)
    end

    @spec count_service_accounts_for_account(Portal.Authentication.Subject.t()) :: integer()
    def count_service_accounts_for_account(subject) do
      from(a in Actor,
        where: a.is_disabled == false,
        where: a.type == :service_account
      )
      |> Safe.scoped(subject)
      |> Safe.aggregate(:count)
    end

    @spec count_users_for_account(Portal.Authentication.Subject.t()) :: integer()
    def count_users_for_account(subject) do
      from(a in Actor,
        where: a.is_disabled == false,
        where: a.type in [:account_admin_user, :account_user]
      )
      |> Safe.scoped(subject)
      |> Safe.aggregate(:count)
    end

    @spec list_actors_with_last_seen(
            Portal.Authentication.Subject.t(),
            [atom()],
            boolean(),
            String.t(),
            pos_integer(),
            pos_integer()
          ) :: {[Actor.t()], non_neg_integer()}
    def list_actors_with_last_seen(subject, types, active_only?, filter, page, page_size) do
      stats =
        from(da in Portal.DeviceActor,
          where: da.account_id == parent_as(:actors).account_id,
          where: da.actor_id == parent_as(:actors).id,
          group_by: da.account_id,
          select: %{account_id: da.account_id, last_seen_at: max(da.last_seen_at)}
        )
        |> where_active(active_only?)

      query =
        from(a in Actor, as: :actors)
        |> where([actors: a], a.is_disabled == false and a.type in ^types)
        |> join(:left_lateral, [actors: a], s in subquery(stats),
          on: s.account_id == a.account_id,
          as: :stats
        )
        |> where_has_devices(active_only?)
        |> where_actor_matches(filter)

      actors =
        query
        |> order_by([actors: a, stats: s],
          desc_nulls_last: s.last_seen_at,
          asc: a.name,
          asc: a.id
        )
        |> select_merge([stats: s], %{last_seen_at: s.last_seen_at})
        |> limit(^page_size)
        |> offset(^((page - 1) * page_size))
        |> Safe.scoped(subject)
        |> Safe.all()

      {actors, query |> Safe.scoped(subject) |> Safe.aggregate(:count)}
    end

    @spec list_latest_client_device_by_actor(
            Portal.Authentication.Subject.t(),
            [Ecto.UUID.t()],
            boolean()
          ) :: %{Ecto.UUID.t() => map()}
    def list_latest_client_device_by_actor(_subject, [], _active_only?), do: %{}

    def list_latest_client_device_by_actor(subject, actor_ids, active_only?) do
      from(da in Portal.DeviceActor, as: :device_actors)
      |> where([device_actors: da], da.actor_id in ^actor_ids)
      |> where_active(active_only?)
      |> join(:inner, [device_actors: da], d in Portal.Device,
        on: d.account_id == da.account_id and d.id == da.device_id,
        as: :device
      )
      |> where([device: d], d.type == :client)
      |> distinct([device_actors: da], da.actor_id)
      |> order_by([device_actors: da, device: d], desc_nulls_last: da.last_seen_at, asc: d.id)
      |> select([device_actors: da, device: d], {
        da.actor_id,
        %{name: d.name, last_seen_user_agent: d.last_seen_user_agent}
      })
      |> Safe.scoped(subject)
      |> Safe.all()
      |> Map.new()
    end

    @spec list_sites_with_gateway_counts(
            Portal.Authentication.Subject.t(),
            String.t(),
            pos_integer(),
            pos_integer()
          ) :: {[%{site: Portal.Site.t(), gateways_count: non_neg_integer()}], non_neg_integer()}
    def list_sites_with_gateway_counts(subject, filter, page, page_size) do
      query =
        from(s in Portal.Site, as: :sites)
        |> where([sites: s], s.managed_by == :account)
        |> where_site_matches(filter)

      sites =
        query
        |> join(:left, [sites: s], sd in Portal.SiteDevice,
          on: sd.account_id == s.account_id and sd.site_id == s.id,
          as: :site_devices
        )
        |> join(:left, [site_devices: sd], d in Portal.Device,
          on: d.account_id == sd.account_id and d.id == sd.device_id and d.type == :gateway,
          as: :gateways
        )
        |> group_by([sites: s], [s.account_id, s.id])
        |> order_by([sites: s], asc: s.name, asc: s.id)
        |> select([sites: s, gateways: d], %{site: s, gateways_count: count(d.id)})
        |> limit(^page_size)
        |> offset(^((page - 1) * page_size))
        |> Safe.scoped(subject)
        |> Safe.all()

      {sites, query |> Safe.scoped(subject) |> Safe.aggregate(:count)}
    end

    defp where_actor_matches(query, ""), do: query

    defp where_actor_matches(query, filter) do
      pattern = like_pattern(filter)
      where(query, [actors: a], ilike(a.name, ^pattern) or ilike(a.email, ^pattern))
    end

    defp where_site_matches(query, ""), do: query

    defp where_site_matches(query, filter),
      do: where(query, [sites: s], ilike(s.name, ^like_pattern(filter)))

    defp like_pattern(filter) do
      "%" <> String.replace(filter, ["\\", "%", "_"], &("\\" <> &1)) <> "%"
    end

    # Same window as the seat count in Portal.Billing.
    defp where_active(query, false), do: query
    defp where_active(query, true), do: where(query, [da], da.last_seen_at > ago(1, "month"))

    defp where_has_devices(query, false), do: query
    defp where_has_devices(query, true), do: where(query, [stats: s], not is_nil(s.account_id))

    @spec count_groups_for_account(Portal.Authentication.Subject.t()) :: integer()
    def count_groups_for_account(subject) do
      from(g in Portal.Site,
        where: g.managed_by == :account
      )
      |> Safe.scoped(subject)
      |> Safe.aggregate(:count)
    end

    # Shares the support form's per-account budget so a stuck button cannot
    # flood support. Serialized across nodes by the row lock.
    def reserve_support_request(account_id) do
      account_id = Ecto.UUID.dump!(account_id)

      Safe.unscoped()
      |> Safe.transaction(fn ->
        query!("SELECT id FROM accounts WHERE id = $1 FOR UPDATE", [account_id])

        query!(
          "DELETE FROM feedback_submissions WHERE account_id = $1 AND inserted_at <= now() - interval '24 hours'",
          [account_id]
        )

        %{rows: [[count]]} =
          query!("SELECT count(*) FROM feedback_submissions WHERE account_id = $1", [account_id])

        if count >= 10 do
          {:error, :rate_limited}
        else
          query!(
            "INSERT INTO feedback_submissions (account_id, inserted_at) VALUES ($1, clock_timestamp())",
            [account_id]
          )

          {:ok, :reserved}
        end
      end)
    end

    defp query!(sql, params) do
      {:ok, result} = Safe.unscoped() |> Safe.query(sql, params)
      result
    end
  end
end
