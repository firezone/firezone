defmodule Portal.Billing do
  alias Portal.Account.Metadata.Stripe.BillingAddress
  alias Portal.Authentication
  alias Portal.Billing.EventHandler
  alias Portal.Billing.Stripe.APIClient
  alias __MODULE__.Database
  require Logger

  @countries_with_states ["US", "CA"]

  # Configuration helpers

  def enabled? do
    fetch_config!(:enabled)
  end

  def fetch_webhook_signing_secret! do
    fetch_config!(:webhook_signing_secret)
  end

  def plan_product_ids do
    fetch_config!(:plan_product_ids)
  end

  # Limits and Features

  @doc """
  Returns true if any billing limit is exceeded.
  """
  @spec any_limit_exceeded?(Portal.Account.t()) :: boolean()
  def any_limit_exceeded?(%Portal.Account{} = account) do
    account.users_limit_exceeded or
      account.seats_limit_exceeded or
      account.service_accounts_limit_exceeded or
      account.sites_limit_exceeded or
      account.admins_limit_exceeded
  end

  @doc """
  Builds a human-readable warning message from the exceeded limit flags.
  Returns nil if no limits are exceeded.

  When counts are provided, displays each exceeded limit in the format:
  "label (count / limit)"
  """
  @spec build_limits_exceeded_message(Portal.Account.t(), map()) :: String.t() | nil
  def build_limits_exceeded_message(%Portal.Account{} = account, counts \\ %{}) do
    limits =
      []
      |> maybe_add_with_counts(
        "users",
        account.users_limit_exceeded,
        counts[:users],
        account.limits && account.limits.users_count
      )
      |> maybe_add_with_counts(
        "monthly active users",
        account.seats_limit_exceeded,
        counts[:active_users],
        account.limits && account.limits.monthly_active_users_count
      )
      |> maybe_add_with_counts(
        "service accounts",
        account.service_accounts_limit_exceeded,
        counts[:service_accounts],
        account.limits && account.limits.service_accounts_count
      )
      |> maybe_add_with_counts(
        "sites",
        account.sites_limit_exceeded,
        counts[:sites],
        account.limits && account.limits.sites_count
      )
      |> maybe_add_with_counts(
        "account admins",
        account.admins_limit_exceeded,
        counts[:admins],
        account.limits && account.limits.account_admin_users_count
      )

    case limits do
      [] -> nil
      limits -> Enum.join(limits, "\n")
    end
  end

  defp maybe_add_with_counts(list, label, true, count, limit)
       when is_integer(count) and is_integer(limit) do
    list ++ ["#{label} (#{count} / #{limit})"]
  end

  defp maybe_add_with_counts(list, label, true, _count, _limit) do
    list ++ [label]
  end

  defp maybe_add_with_counts(list, _label, false, _count, _limit), do: list

  @doc """
  Returns the plan type for the account based on the Stripe product name.
  Returns :enterprise, :business, :team, :starter, or :unknown.
  """
  @spec plan_type(Portal.Account.t() | String.t() | nil) ::
          :enterprise | :business | :team | :starter | :unknown
  def plan_type(%Portal.Account{metadata: %{stripe: %{product_name: product_name}}}),
    do: plan_type(product_name)

  def plan_type(%Portal.Account{}), do: :unknown

  def plan_type(product_name) when is_binary(product_name) do
    cond do
      String.starts_with?(product_name, "Enterprise") -> :enterprise
      product_name == "Business" -> :business
      product_name == "Team" -> :team
      product_name == "Starter" -> :starter
      true -> :unknown
    end
  end

  def plan_type(nil), do: :unknown

  @spec paid_plan?(Portal.Account.t()) :: boolean()
  def paid_plan?(%Portal.Account{} = account),
    do: plan_type(account) in [:team, :business, :enterprise]

  def users_limit_exceeded?(%Portal.Account{} = account, users_count) do
    not is_nil(account.limits.users_count) and
      users_count > account.limits.users_count
  end

  @no_active_actors %{users: 0, service_accounts: 0}

  @doc """
  Monthly active seats: distinct enabled users, admins and service accounts
  who connected a client in the last month. Up to `adhoc_service_accounts_count`
  active service accounts take no seat, the others take one each.
  """
  @spec count_monthly_active_users(Portal.Account.t()) :: non_neg_integer()
  def count_monthly_active_users(%Portal.Account{} = account) do
    monthly_active_usage(account).seats
  end

  @doc """
  The seats used, as `count_monthly_active_users/1` returns them, and the active
  service accounts that take no seat because of `adhoc_service_accounts_count`.
  """
  @spec monthly_active_usage(Portal.Account.t()) :: %{
          seats: non_neg_integer(),
          adhoc_service_accounts: non_neg_integer()
        }
  def monthly_active_usage(%Portal.Account{} = account) do
    counts =
      [account.id]
      |> Database.count_monthly_active_actors_by_account()
      |> Map.get(account.id, @no_active_actors)

    seats = seats_used(account, counts)
    service_accounts_in_seats = seats - counts.users

    %{seats: seats, adhoc_service_accounts: counts.service_accounts - service_accounts_in_seats}
  end

  @doc """
  Same as `count_monthly_active_users/1` for many accounts at once, as a map of
  account id to count.
  """
  @spec count_monthly_active_users_by_account([Portal.Account.t()]) :: %{
          Ecto.UUID.t() => non_neg_integer()
        }
  def count_monthly_active_users_by_account(accounts) do
    counts =
      accounts
      |> Enum.map(& &1.id)
      |> Database.count_monthly_active_actors_by_account()

    Map.new(accounts, fn account ->
      {account.id, seats_used(account, Map.get(counts, account.id, @no_active_actors))}
    end)
  end

  defp seats_used(%{limits: %{adhoc_service_accounts_count: nil}}, counts), do: counts.users

  defp seats_used(%{limits: %{adhoc_service_accounts_count: adhoc}}, counts),
    do: counts.users + max(counts.service_accounts - adhoc, 0)

  defp seats_used(_account, counts), do: counts.users + counts.service_accounts

  def seats_limit_exceeded?(%Portal.Account{} = account, active_users_count) do
    not is_nil(account.limits.monthly_active_users_count) and
      active_users_count > account.limits.monthly_active_users_count
  end

  def can_create_users?(%Portal.Account{} = account) do
    users_count = Database.count_users_for_account(account)
    active_users_count = count_monthly_active_users(account)

    cond do
      not Portal.Account.active?(account) ->
        false

      not is_nil(account.limits.monthly_active_users_count) ->
        active_users_count < account.limits.monthly_active_users_count

      not is_nil(account.limits.users_count) ->
        users_count < account.limits.users_count

      true ->
        true
    end
  end

  def service_accounts_limit_exceeded?(%Portal.Account{} = account, service_accounts_count) do
    not is_nil(account.limits.service_accounts_count) and
      service_accounts_count > account.limits.service_accounts_count
  end

  def can_create_service_accounts?(%Portal.Account{} = account) do
    service_accounts_count = Database.count_service_accounts_for_account(account)

    Portal.Account.active?(account) and
      (is_nil(account.limits.service_accounts_count) or
         service_accounts_count < account.limits.service_accounts_count)
  end

  def sites_limit_exceeded?(%Portal.Account{} = account, sites_count) do
    not is_nil(account.limits.sites_count) and
      sites_count > account.limits.sites_count
  end

  def can_create_sites?(%Portal.Account{} = account) do
    sites_count = Database.count_sites_for_account(account)

    Portal.Account.active?(account) and
      (is_nil(account.limits.sites_count) or
         sites_count < account.limits.sites_count)
  end

  def admins_limit_exceeded?(%Portal.Account{} = account, account_admins_count) do
    not is_nil(account.limits.account_admin_users_count) and
      account_admins_count > account.limits.account_admin_users_count
  end

  def can_create_admin_users?(%Portal.Account{} = account) do
    account_admins_count = Database.count_account_admin_users_for_account(account)

    Portal.Account.active?(account) and
      (is_nil(account.limits.account_admin_users_count) or
         account_admins_count < account.limits.account_admin_users_count)
  end

  def api_clients_limit_exceeded?(%Portal.Account{} = account, api_clients_count) do
    not is_nil(account.limits.api_clients_count) and
      api_clients_count > account.limits.api_clients_count
  end

  def can_create_api_clients?(%Portal.Account{} = account) do
    api_clients_count = Database.count_api_clients_for_account(account)

    Portal.Account.active?(account) and
      (is_nil(account.limits.api_clients_count) or
         api_clients_count < account.limits.api_clients_count)
  end

  @doc """
  Returns `true` when connecting `device_id` would put the actor over its
  `connected_devices_per_actor` limit. A `nil` limit means unlimited. The device
  itself is not counted, so a client that reconnects is never refused.
  """
  @spec connected_devices_limit_reached?(Portal.Account.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          boolean()
  def connected_devices_limit_reached?(%Portal.Account{} = account, actor_id, device_id) do
    case account.limits && account.limits.connected_devices_per_actor do
      nil ->
        false

      limit ->
        connected =
          Portal.Presence.Devices.online_client_ids_for_actor(account.id, actor_id, device_id)

        length(connected) >= limit
    end
  end

  @type actor_enable_limit_error ::
          :users_limit_reached
          | :admin_users_limit_reached
          | :service_accounts_limit_reached
          | :api_clients_limit_reached

  @doc """
  Checks whether an actor can be enabled without exceeding its account's billing limits.
  """
  @spec check_actor_enable_limits(Portal.Account.t(), Portal.Actor.t()) ::
          :ok | {:error, actor_enable_limit_error()}
  def check_actor_enable_limits(%Portal.Account{} = account, %Portal.Actor{
        type: :account_admin_user
      }) do
    cond do
      not can_create_users?(account) ->
        {:error, :users_limit_reached}

      not can_create_admin_users?(account) ->
        {:error, :admin_users_limit_reached}

      true ->
        :ok
    end
  end

  def check_actor_enable_limits(%Portal.Account{} = account, %Portal.Actor{
        type: :account_user
      }) do
    if can_create_users?(account), do: :ok, else: {:error, :users_limit_reached}
  end

  def check_actor_enable_limits(%Portal.Account{} = account, %Portal.Actor{
        type: :service_account
      }) do
    if can_create_service_accounts?(account),
      do: :ok,
      else: {:error, :service_accounts_limit_reached}
  end

  def check_actor_enable_limits(%Portal.Account{} = account, %Portal.Actor{type: :api_client}) do
    if can_create_api_clients?(account), do: :ok, else: {:error, :api_clients_limit_reached}
  end

  def api_tokens_limit_exceeded?(%Portal.Account{} = account, api_tokens_count) do
    not is_nil(account.limits.api_tokens_per_client_count) and
      api_tokens_count > account.limits.api_tokens_per_client_count
  end

  def can_create_api_tokens?(%Portal.Account{} = account, %Portal.Actor{} = actor) do
    api_tokens_count = Database.count_api_tokens_for_actor(actor)

    Portal.Account.active?(account) and
      (is_nil(account.limits.api_tokens_per_client_count) or
         api_tokens_count < account.limits.api_tokens_per_client_count)
  end

  @doc """
  Checks if a UI client sign-in should be blocked for the given account.

  Returns `true` if sign-in should be blocked (users limit exceeded),
  `false` otherwise.

  Note: seats_limit_exceeded is a soft limit - it doesn't block sign-ins.
  The Business plan enforces seats per user, see `client_seat_restricted?/2`.
  A warning is logged by CheckAccountLimits worker when first exceeded.
  """
  @spec client_sign_in_restricted?(Portal.Account.t()) :: boolean()
  def client_sign_in_restricted?(%Portal.Account{} = account) do
    account.users_limit_exceeded
  end

  @doc """
  Checks if an API client connection should be blocked for the given account.

  Returns `true` if connection should be blocked (users or service accounts
  limits exceeded), `false` otherwise.

  Note: seats_limit_exceeded is a soft limit - it doesn't block connections.
  The Business plan enforces seats per user, see `client_seat_restricted?/2`.
  A warning is logged by CheckAccountLimits worker when first exceeded.
  """
  @spec client_connect_restricted?(Portal.Account.t()) :: boolean()
  def client_connect_restricted?(%Portal.Account{} = account) do
    account.users_limit_exceeded or account.service_accounts_limit_exceeded
  end

  @doc """
  Business plan seat enforcement for a single user. Returns `true` only when the
  user is not yet a monthly active user and every seat is already taken, so
  the user would push the account past its limit. Users who are already active
  are never restricted. Other plans are never restricted.
  """
  @spec client_seat_restricted?(Portal.Account.t(), Ecto.UUID.t()) :: boolean()
  def client_seat_restricted?(%Portal.Account{} = account, actor_id) do
    limit = account.limits && account.limits.monthly_active_users_count

    plan_type(account) == :business and is_integer(limit) and
      not Database.actor_active_in_last_month?(account, actor_id) and
      seats_used_with_actor(account, actor_id) > limit
  end

  defp seats_used_with_actor(account, actor_id) do
    counts =
      [account.id]
      |> Database.count_monthly_active_actors_by_account()
      |> Map.get(account.id, @no_active_actors)

    counts =
      if Database.service_account?(account, actor_id) do
        Map.update!(counts, :service_accounts, &(&1 + 1))
      else
        Map.update!(counts, :users, &(&1 + 1))
      end

    seats_used(account, counts)
  end

  @low_seats_threshold 0.1

  @doc """
  Whether the account's plan sends seat limit warning emails to its admins.
  """
  @spec seats_warning_plan?(Portal.Account.t()) :: boolean()
  def seats_warning_plan?(%Portal.Account{} = account), do: plan_type(account) == :business

  @doc """
  Where a Business or Enterprise account stands against its monthly active seat limit.

    * `:approaching` - fewer than 10% of seats remain, at least one is free
    * `:at_limit` - every seat is used; Business blocks new users from here
    * `:over` - more active users than seats
    * `:clear` - plenty of seats remain

  Returns `nil` for other plans and for accounts without a seat limit.
  """
  @spec seats_warning_level(Portal.Account.t(), non_neg_integer()) ::
          :approaching | :at_limit | :over | :clear | nil
  def seats_warning_level(%Portal.Account{} = account, active_users_count) do
    limit = account.limits && account.limits.monthly_active_users_count

    cond do
      plan_type(account) not in [:business, :enterprise] or not is_integer(limit) -> nil
      active_users_count > limit -> :over
      active_users_count == limit -> :at_limit
      (limit - active_users_count) / limit < @low_seats_threshold -> :approaching
      true -> :clear
    end
  end

  @doc """
  Evaluates account limits and updates the limit exceeded flags accordingly.

  This should be called after subscription updates to immediately reflect
  any changes in limits (e.g., when seats are added/removed).
  """
  @spec evaluate_account_limits(Portal.Account.t()) ::
          {:ok, Portal.Account.t()} | {:error, term()}
  def evaluate_account_limits(%Portal.Account{} = account) do
    if account_provisioned?(account) do
      limit_flags = %{
        users_limit_exceeded:
          users_limit_exceeded?(account, Database.count_users_for_account(account)),
        seats_limit_exceeded: seats_limit_exceeded?(account, count_monthly_active_users(account)),
        service_accounts_limit_exceeded:
          service_accounts_limit_exceeded?(
            account,
            Database.count_service_accounts_for_account(account)
          ),
        sites_limit_exceeded:
          sites_limit_exceeded?(account, Database.count_sites_for_account(account)),
        admins_limit_exceeded:
          admins_limit_exceeded?(account, Database.count_account_admin_users_for_account(account))
      }

      Database.update_account_limit_flags(account, limit_flags)
    else
      {:ok, account}
    end
  end

  # API wrappers

  def create_customer(%Portal.Account{} = account) do
    secret_key = fetch_config!(:secret_key)
    email = get_customer_email(account)

    with {:ok, %{"id" => customer_id, "email" => customer_email}} <-
           APIClient.create_customer(secret_key, account.legal_name, email, %{
             account_id: account.id,
             account_name: account.name,
             account_slug: account.slug
           }) do
      account
      |> update_account_metadata_changeset(%{
        customer_id: customer_id,
        billing_email: customer_email
      })
      |> Database.update()
    else
      {:error, reason} ->
        :ok =
          Logger.error("Cannot create Stripe customer",
            reason: inspect(reason)
          )

        {:error, :retry_later}
    end
  end

  defp get_customer_email(%{metadata: %{stripe: %{billing_email: email}}}), do: email
  defp get_customer_email(_account), do: nil

  def update_stripe_customer(%Portal.Account{} = account) do
    secret_key = fetch_config!(:secret_key)
    customer_id = account.metadata.stripe.customer_id

    with {:ok, _customer} <-
           APIClient.update_customer_metadata(secret_key, customer_id, %{
             account_id: account.id,
             account_name: account.name,
             account_slug: account.slug
           }) do
      {:ok, account}
    else
      {:error, {status, body}} ->
        :ok =
          Logger.error("Cannot update Stripe customer",
            status: status,
            body: inspect(body)
          )

        {:error, :retry_later}

      {:error, reason} ->
        :ok =
          Logger.error("Cannot update Stripe customer",
            reason: inspect(reason)
          )

        {:error, :retry_later}
    end
  end

  def fetch_customer_account_id(customer_id) do
    secret_key = fetch_config!(:secret_key)

    with {:ok, %{"metadata" => %{"account_id" => account_id}}} <-
           APIClient.fetch_customer(secret_key, customer_id) do
      {:ok, account_id}
    else
      {:ok, params} ->
        :ok =
          Logger.info("Stripe customer does not have account_id in metadata",
            customer_id: customer_id,
            metadata: inspect(params["metadata"])
          )

        {:error, :customer_not_provisioned}

      {:error, reason} ->
        :ok =
          Logger.error("Cannot fetch Stripe customer",
            reason: inspect(reason)
          )

        {:error, :retry_later}
    end
  end

  @doc """
  Cancels all Stripe subscriptions for the given Stripe customer ID.
  Use when the account record is no longer available (e.g. after deletion).
  """
  @spec cancel_subscriptions_by_customer_id(String.t()) :: :ok | {:error, :retry_later}
  def cancel_subscriptions_by_customer_id(customer_id) do
    if enabled?() do
      do_cancel_subscriptions(customer_id)
    else
      :ok
    end
  end

  defp do_cancel_subscriptions(customer_id) do
    secret_key = fetch_config!(:secret_key)

    case APIClient.fetch_customer_subscriptions(secret_key, customer_id) do
      {:ok, %{"data" => subscriptions}} ->
        subscriptions
        |> Enum.reject(&(&1["status"] == "incomplete_expired"))
        |> Enum.reduce_while(:ok, fn subscription, :ok ->
          cancel_subscription(secret_key, customer_id, subscription)
        end)

      {:error, reason} ->
        Logger.error("Cannot fetch Stripe subscriptions for customer",
          customer_id: customer_id,
          reason: inspect(reason)
        )

        {:error, :retry_later}
    end
  end

  def list_all_subscriptions do
    secret_key = fetch_config!(:secret_key)
    APIClient.list_all_subscriptions(secret_key)
  end

  defp cancel_subscription(secret_key, customer_id, %{"id" => subscription_id} = subscription) do
    case cancel_subscription_by_id(secret_key, customer_id, subscription_id) do
      {:cont, :ok} -> keep_collecting_debt(secret_key, customer_id, subscription)
      {:halt, error} -> {:halt, error}
    end
  end

  # Canceling turns off collection of open invoices; keep collecting what is already owed.
  defp keep_collecting_debt(secret_key, customer_id, %{
         "id" => subscription_id,
         "status" => status
       })
       when status in ["past_due", "unpaid"] do
    with {:ok, %{"data" => invoices}} <-
           APIClient.fetch_open_subscription_invoices(secret_key, subscription_id),
         :ok <- resume_invoice_collection(secret_key, invoices) do
      {:cont, :ok}
    else
      {:error, reason} ->
        Logger.error("Cannot resume collection of a canceled Stripe subscription's invoices",
          customer_id: customer_id,
          subscription_id: subscription_id,
          reason: inspect(reason)
        )

        {:halt, {:error, :retry_later}}
    end
  end

  defp keep_collecting_debt(_secret_key, _customer_id, _subscription), do: {:cont, :ok}

  defp resume_invoice_collection(secret_key, invoices) do
    Enum.reduce_while(invoices, :ok, fn %{"id" => invoice_id}, :ok ->
      case APIClient.update_invoice_auto_advance(secret_key, invoice_id, true) do
        {:ok, _invoice} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp cancel_subscription_by_id(secret_key, customer_id, subscription_id) do
    case APIClient.cancel_subscription(secret_key, subscription_id) do
      {:ok, _} ->
        {:cont, :ok}

      {:error, {404, _}} ->
        {:cont, :ok}

      {:error, reason} ->
        Logger.error("Cannot cancel Stripe subscription",
          customer_id: customer_id,
          subscription_id: subscription_id,
          reason: inspect(reason)
        )

        {:halt, {:error, :retry_later}}
    end
  end

  def create_subscription(%Portal.Account{} = account) do
    secret_key = fetch_config!(:secret_key)
    default_price_id = fetch_config!(:default_price_id)
    customer_id = account.metadata.stripe.customer_id

    with {:ok, %{"id" => subscription_id}} <-
           APIClient.create_subscription(secret_key, customer_id, default_price_id) do
      account
      |> update_account_metadata_changeset(%{subscription_id: subscription_id})
      |> Database.update()
    else
      {:error, reason} ->
        :ok =
          Logger.error("Cannot create Stripe subscription",
            reason: inspect(reason)
          )

        {:error, :retry_later}
    end
  end

  def fetch_product(product_id) do
    secret_key = fetch_config!(:secret_key)

    with {:ok, product} <- APIClient.fetch_product(secret_key, product_id) do
      {:ok, product}
    else
      {:error, {status, body}} ->
        :ok =
          Logger.error("Cannot fetch Stripe product",
            status: status,
            body: inspect(body)
          )

        {:error, :retry_later}

      {:error, reason} ->
        :ok =
          Logger.error("Cannot fetch Stripe product",
            reason: inspect(reason)
          )

        {:error, :retry_later}
    end
  end

  # Account management, sync and provisioning

  def account_provisioned?(%Portal.Account{metadata: %{stripe: %{customer_id: customer_id}}})
      when not is_nil(customer_id) do
    enabled?()
  end

  def account_provisioned?(%Portal.Account{}) do
    false
  end

  # Everything sign-up gives a new account, for one that predates it or was created some
  # other way. Each step is skipped when the row is already there, so it is safe to re-run.
  defp ensure_defaults_exist(%Portal.Account{} = account) do
    with {:ok, account} <- ensure_internet_site_and_resource_exist(account) do
      ensure_self_device_pool_exists(account)
    end
  end

  defp ensure_self_device_pool_exists(%Portal.Account{} = account) do
    pool =
      case Database.fetch_self_device_pool(account) do
        {:ok, pool} ->
          pool

        {:error, :not_found} ->
          admin =
            case Database.fetch_oldest_admin(account) do
              {:ok, admin} -> admin
              _other -> nil
            end

          {:ok, pool} = Database.create_self_device_pool(account, admin)
          pool
      end

    group =
      case Database.fetch_account_owner_group(account) do
        {:ok, group} ->
          group

        {:error, :not_found} ->
          {:ok, group} = Database.create_account_owner_group(account)
          group
      end

    :ok = ensure_account_owner_membership_exists(account, group)

    case Database.fetch_self_device_pool_policy(account, group, pool) do
      {:ok, _policy} ->
        {:ok, account}

      {:error, :not_found} ->
        {:ok, _policy} = Database.create_self_device_pool_policy(account, group, pool)
        {:ok, account}
    end
  end

  # The account's oldest admin is the closest thing an existing account has to the actor who
  # created it. An account without one is left alone; the group is there for the first admin.
  defp ensure_account_owner_membership_exists(%Portal.Account{} = account, group) do
    with {:ok, actor} <- Database.fetch_oldest_admin(account),
         {:error, :not_found} <- Database.fetch_membership(account, group, actor) do
      {:ok, _membership} = Database.create_membership(account, group, actor)
      :ok
    else
      _other -> :ok
    end
  end

  defp ensure_internet_site_and_resource_exist(%Portal.Account{} = account) do
    # Ensure Internet site exists
    site =
      case Database.fetch_internet_site(account) do
        {:ok, site} ->
          site

        {:error, :not_found} ->
          {:ok, site} = Database.create_internet_site(account)
          site
      end

    # Ensure Internet resource exists
    case Database.fetch_internet_resource(account) do
      {:ok, _resource} ->
        {:ok, account}

      {:error, :not_found} ->
        {:ok, _resource} = Database.create_internet_resource(account, site)
        {:ok, account}
    end
  end

  @doc """
  Provisions a Stripe customer and subscription for a new account before it is
  created in the database. Called during sign-up so that Stripe failures are
  detected upfront rather than inside a database transaction.

  Returns `{:ok, attrs}` with the billing attributes to insert the account with:
  its Stripe metadata and, from the new subscription, its plan's limits and
  features. The account then never exists without a plan, whenever the
  subscription's webhook arrives. If the plan cannot be built, `attrs` holds only
  the Stripe customer and subscription, and the webhook applies the plan once the
  account commits. When billing is disabled, `attrs` holds only the billing email.

  Returns `{:error, :retry_later}` when the customer or subscription cannot be
  created.
  """
  @spec provision_stripe_for_signup(String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :retry_later}
  def provision_stripe_for_signup(account_id, legal_name, email) do
    if enabled?() do
      secret_key = fetch_config!(:secret_key)
      default_price_id = fetch_config!(:default_price_id)

      with {:ok, %{"id" => customer_id, "email" => billing_email}} <-
             APIClient.create_customer(secret_key, legal_name, email, %{
               account_id: account_id,
               account_name: legal_name
             }),
           {:ok, %{"id" => subscription_id} = subscription} <-
             APIClient.create_subscription(secret_key, customer_id, default_price_id) do
        stripe = %{
          "customer_id" => customer_id,
          "billing_email" => billing_email,
          "subscription_id" => subscription_id
        }

        {:ok, signup_account_attrs(account_id, stripe, subscription)}
      else
        {:error, reason} ->
          :ok =
            Logger.error("Cannot provision Stripe account for signup",
              reason: inspect(reason)
            )

          {:error, :retry_later}
      end
    else
      {:ok, %{metadata: %{stripe: %{"billing_email" => email}}}}
    end
  end

  defp signup_account_attrs(account_id, stripe, subscription) do
    case EventHandler.subscription_attrs(subscription) do
      {:ok, %{metadata: %{stripe: plan_stripe}} = attrs} ->
        %{attrs | metadata: %{stripe: Map.merge(plan_stripe, stripe)}}

      {:error, reason} ->
        :ok =
          Logger.warning("Cannot apply Stripe subscription at sign-up; waiting for webhook",
            account_id: account_id,
            reason: inspect(reason)
          )

        %{metadata: %{stripe: stripe}}
    end
  end

  def provision_account(%Portal.Account{} = account) do
    with true <- enabled?(),
         true <- not account_provisioned?(account),
         {:ok, account} <- ensure_defaults_exist(account),
         {:ok, account} <- create_customer(account),
         {:ok, account} <- create_subscription(account) do
      {:ok, account}
    else
      false ->
        ensure_defaults_exist(account)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Sends the account ID, current name and current slug of the account to the
  metadata of its Stripe customer. Nothing else on the customer changes.

  It reads the account again under the lock that Stripe events of the
  customer take, so a slow send for an older change cannot land in Stripe
  after a newer one.
  """
  @spec sync_stripe_customer(Ecto.UUID.t()) :: :ok | {:error, :retry_later}
  def sync_stripe_customer(account_id) do
    with %Portal.Account{} = account <- Database.get_account(account_id),
         true <- account_provisioned?(account) do
      account.metadata.stripe.customer_id
      |> EventHandler.with_current_account(fn
        nil -> {:ok, nil}
        current -> update_stripe_customer(current)
      end)
      |> case do
        {:ok, _account} -> :ok
        {:error, _reason} -> {:error, :retry_later}
      end
    else
      _ -> :ok
    end
  end

  @doc """
  Creates a single-use promotion code for `coupon_id` that stops working at
  `expires_at`. Calls with the same `idempotency_key` and arguments within 24
  hours return the code Stripe made the first time.
  """
  # Stripe keeps idempotency keys for a day, so the code is looked up first
  # to make later retries return the code instead of failing on it.
  def create_promotion_code(code, coupon_id, metadata, %DateTime{} = expires_at, idempotency_key) do
    secret_key = fetch_config!(:secret_key)

    case APIClient.fetch_promotion_code(secret_key, code) do
      {:ok, %{"code" => code}} ->
        {:ok, code}

      {:error, :not_found} ->
        with {:ok, %{"code" => code}} <-
               APIClient.create_promotion_code(
                 secret_key,
                 code,
                 coupon_id,
                 metadata,
                 expires_at,
                 idempotency_key
               ) do
          {:ok, code}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Turns on automatic tax for the account's subscription, so that a plan change in
  the billing portal is invoiced with tax.

  Returns `{:error, :billing_address_required, account}` when Stripe has no
  complete address for the customer. The returned account holds what it has.
  """
  @spec prepare_billing(Portal.Account.t(), Authentication.Subject.t()) ::
          {:ok, Portal.Account.t()}
          | {:error, :billing_address_required, Portal.Account.t()}
          | {:error, term()}
  def prepare_billing(%Portal.Account{} = account, %Authentication.Subject{} = subject) do
    secret_key = fetch_config!(:secret_key)

    with :ok <- authorize_billing(account, subject),
         {:ok, customer} <-
           APIClient.fetch_customer(secret_key, account.metadata.stripe.customer_id),
         {:ok, account} <- store_billing_details(account, %{billing_address: customer["address"]}) do
      if billing_address_complete?(account) do
        enable_automatic_tax(account)
      else
        {:error, :billing_address_required, account}
      end
    end
  end

  @doc """
  Saves the billing address to Stripe and the account.
  """
  @spec update_billing_address(Portal.Account.t(), map(), Authentication.Subject.t()) ::
          {:ok, Portal.Account.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update_billing_address(
        %Portal.Account{} = account,
        attrs,
        %Authentication.Subject{} = subject
      ) do
    secret_key = fetch_config!(:secret_key)
    customer_id = account.metadata.stripe.customer_id
    changeset = billing_address_changeset(attrs)

    with :ok <- authorize_billing(account, subject),
         {:ok, address} <- Ecto.Changeset.apply_action(changeset, :update) do
      secret_key
      |> APIClient.update_customer_address(customer_id, Map.from_struct(address))
      |> save_billing_details(account, changeset)
    end
  end

  def billing_address_complete?(%Portal.Account{
        metadata: %{stripe: %{billing_address: %BillingAddress{} = address}}
      }) do
    billing_address_changeset(Map.from_struct(address)).valid?
  end

  def billing_address_complete?(%Portal.Account{}), do: false

  def billing_address_changeset(attrs) do
    import Ecto.Changeset

    changeset = BillingAddress.changeset(attrs)

    required =
      if get_field(changeset, :country) in @countries_with_states do
        [:line1, :city, :state, :postal_code, :country]
      else
        [:line1, :city, :country]
      end

    changeset
    |> validate_required(required)
    |> validate_length(:line1, max: 500)
    |> validate_length(:line2, max: 500)
    |> validate_length(:city, max: 200)
    |> validate_length(:state, max: 100)
    |> validate_length(:postal_code, max: 20)
    |> validate_inclusion(:country, Portal.Geo.all_country_codes!())
  end

  @doc """
  Saves the billing email to Stripe and the account.
  """
  @spec update_billing_email(Portal.Account.t(), map(), Authentication.Subject.t()) ::
          {:ok, Portal.Account.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  def update_billing_email(
        %Portal.Account{} = account,
        attrs,
        %Authentication.Subject{} = subject
      ) do
    secret_key = fetch_config!(:secret_key)
    customer_id = account.metadata.stripe.customer_id
    changeset = billing_email_changeset(attrs)

    with :ok <- authorize_billing(account, subject),
         {:ok, %{billing_email: email}} <- Ecto.Changeset.apply_action(changeset, :update) do
      secret_key
      |> APIClient.update_customer_email(customer_id, email)
      |> save_billing_details(account, changeset)
    end
  end

  def billing_email_changeset(attrs) do
    %Portal.Account.Metadata.Stripe{}
    |> Ecto.Changeset.cast(attrs, [:billing_email])
    |> Portal.Changeset.trim_change(:billing_email)
    |> Ecto.Changeset.validate_required([:billing_email])
    |> Portal.Changeset.validate_email(:billing_email)
  end

  def billing_portal_url(
        %Portal.Account{} = account,
        return_url,
        %Authentication.Subject{} = subject
      ) do
    secret_key = fetch_config!(:secret_key)

    with :ok <- authorize_billing(account, subject),
         {:ok, %{"url" => url}} <-
           APIClient.create_billing_portal_session(
             secret_key,
             account.metadata.stripe.customer_id,
             return_url
           ) do
      {:ok, url}
    end
  end

  def handle_events(events) when is_list(events) do
    Enum.reduce_while(events, :ok, fn event, :ok ->
      case EventHandler.handle_event(event) do
        {:ok, _event} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Only account admins can manage billing
  defp authorize_billing(account, subject) do
    if subject.actor.type == :account_admin_user and subject.account.id == account.id do
      :ok
    else
      {:error, :unauthorized}
    end
  end

  # Reads the account again under the lock that Stripe events of the customer take,
  # because an update writes all of its metadata.
  defp save_billing_details(stripe_result, account, changeset) do
    with {:ok, customer} <- stripe_result,
         attrs = %{billing_email: customer["email"], billing_address: customer["address"]},
         {:ok, account} <- store_billing_details(account, attrs) do
      {:ok, account}
    else
      {:error, reason} ->
        {field, message} = billing_details_error(reason, account)
        changeset = Ecto.Changeset.add_error(changeset, field, message)
        {:error, %{changeset | action: :update}}
    end
  end

  defp billing_details_error(
         {400, %{"error" => %{"code" => "customer_tax_location_invalid"}}},
         _account
       ),
       do: {:line1, "could not be verified, check the full address"}

  defp billing_details_error({400, %{"error" => %{"param" => "email"}}}, _account),
    do: {:billing_email, "is not a valid email address"}

  defp billing_details_error(reason, account) do
    Logger.error("Failed to save billing details",
      account_id: account.id,
      reason: inspect(reason)
    )

    {:base, "Your changes could not be saved. Please try again later."}
  end

  defp store_billing_details(account, attrs) do
    EventHandler.with_current_account(account.metadata.stripe.customer_id, fn
      nil ->
        {:error, :account_not_found}

      current ->
        Database.update_billing_details(current, attrs)
    end)
  end

  defp enable_automatic_tax(%{metadata: %{stripe: %{subscription_id: nil}}} = account),
    do: {:ok, account}

  defp enable_automatic_tax(account) do
    subscription_id = account.metadata.stripe.subscription_id

    case APIClient.enable_automatic_tax(fetch_config!(:secret_key), subscription_id) do
      {:ok, _subscription} ->
        {:ok, account}

      {:error, {400, %{"error" => %{"code" => "customer_tax_location_invalid"}}}} ->
        {:error, :billing_address_required, account}

      # Admins must still be able to reach the portal, for example to cancel.
      {:error, reason} ->
        Logger.error("Cannot enable automatic tax",
          account_id: account.id,
          subscription_id: subscription_id,
          reason: inspect(reason)
        )

        {:ok, account}
    end
  end

  defp fetch_config!(key) do
    Portal.Config.fetch_env!(:portal, __MODULE__)
    |> Keyword.fetch!(key)
  end

  defp update_account_metadata_changeset(account, stripe_metadata) do
    import Ecto.Changeset

    # Merge new stripe metadata with existing metadata
    existing_stripe =
      case account.metadata do
        %{stripe: stripe} when not is_nil(stripe) -> Map.from_struct(stripe)
        _ -> %{}
      end

    merged_stripe = Map.merge(existing_stripe, stripe_metadata)

    account
    |> change()
    |> put_change(:metadata, %{stripe: merged_stripe})
    |> cast_embed(:metadata)
  end

  defmodule Database do
    import Ecto.Query
    import Ecto.Changeset
    alias Portal.Safe
    alias Portal.Account
    alias Portal.Actor
    alias Portal.DeviceActor

    def get_account(account_id) do
      from(a in Account, where: a.id == ^account_id)
      |> Safe.unscoped()
      |> Safe.one()
    end

    def update(changeset) do
      changeset
      |> Safe.unscoped()
      |> Safe.update()
    end

    def update_billing_details(%Account{} = account, attrs) do
      account
      |> cast(%{metadata: %{stripe: attrs}}, [])
      |> cast_embed(:metadata)
      |> update()
    end

    def update_account_limit_flags(%Account{} = account, attrs) do
      fields = [
        :users_limit_exceeded,
        :seats_limit_exceeded,
        :service_accounts_limit_exceeded,
        :sites_limit_exceeded,
        :admins_limit_exceeded
      ]

      account
      |> cast(attrs, fields)
      |> Safe.unscoped()
      |> Safe.update()
    end

    def count_users_for_account(%Account{} = account) do
      from(a in Actor,
        where: a.account_id == ^account.id,
        where: a.is_disabled == false,
        where: a.type in [:account_admin_user, :account_user]
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def count_service_accounts_for_account(%Account{} = account) do
      from(a in Actor,
        where: a.account_id == ^account.id,
        where: a.is_disabled == false,
        where: a.type == :service_account
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def count_account_admin_users_for_account(%Account{} = account) do
      from(a in Actor,
        where: a.account_id == ^account.id,
        where: a.is_disabled == false,
        where: a.type == :account_admin_user
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def actor_active_in_last_month?(%Account{} = account, actor_id) do
      from(da in DeviceActor,
        where: da.account_id == ^account.id,
        where: da.actor_id == ^actor_id,
        where: da.last_seen_at > ago(1, "month")
      )
      |> Safe.unscoped()
      |> Safe.exists?()
    end

    def service_account?(%Account{} = account, actor_id) do
      from(a in Actor,
        where: a.account_id == ^account.id,
        where: a.id == ^actor_id,
        where: a.type == :service_account
      )
      |> Safe.unscoped()
      |> Safe.exists?()
    end

    def count_monthly_active_actors_by_account(account_ids) do
      from(da in DeviceActor, as: :device_actors)
      |> where([device_actors: da], da.account_id in ^account_ids)
      |> where([device_actors: da], da.last_seen_at > ago(1, "month"))
      |> join(:inner, [device_actors: da], a in Actor,
        on: da.actor_id == a.id and da.account_id == a.account_id,
        as: :actor
      )
      |> where([actor: a], a.is_disabled == false)
      |> where([actor: a], a.type in [:account_user, :account_admin_user, :service_account])
      |> group_by([device_actors: da], da.account_id)
      |> select([device_actors: da, actor: a], {
        da.account_id,
        %{
          users: filter(count(da.actor_id, :distinct), a.type != :service_account),
          service_accounts: filter(count(da.actor_id, :distinct), a.type == :service_account)
        }
      })
      |> Safe.unscoped()
      |> Safe.all()
      |> Map.new()
    end

    def count_sites_for_account(account) do
      from(g in Portal.Site,
        where: g.account_id == ^account.id,
        where: g.managed_by == :account
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def count_api_clients_for_account(%Account{} = account) do
      from(a in Actor,
        where: a.account_id == ^account.id,
        where: a.is_disabled == false,
        where: a.type == :api_client
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def count_api_tokens_for_actor(%Actor{} = actor) do
      from(t in Portal.APIToken,
        where: t.actor_id == ^actor.id,
        where: t.account_id == ^actor.account_id
      )
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def fetch_internet_site(%Account{} = account) do
      result =
        from(s in Portal.Site,
          where: s.account_id == ^account.id,
          where: s.name == "Internet",
          where: s.managed_by == :system
        )
        |> Safe.unscoped()
        |> Safe.one()

      case result do
        nil -> {:error, :not_found}
        site -> {:ok, site}
      end
    end

    def create_internet_site(%Account{} = account) do
      %Portal.Site{
        account_id: account.id,
        name: "Internet",
        managed_by: :system
      }
      |> Safe.unscoped()
      |> Safe.insert()
    end

    def fetch_internet_resource(%Account{} = account) do
      result =
        from(r in Portal.Resource,
          where: r.account_id == ^account.id,
          where: r.type == :internet
        )
        |> Safe.unscoped()
        |> Safe.one()

      case result do
        nil -> {:error, :not_found}
        resource -> {:ok, resource}
      end
    end

    def create_internet_resource(%Account{} = account, %Portal.Site{} = site) do
      %Portal.Resource{
        account_id: account.id,
        name: "Internet",
        type: :internet,
        site_id: site.id
      }
      |> Safe.unscoped()
      |> Safe.insert()
    end

    def fetch_self_device_pool(%Account{} = account) do
      from(r in Portal.Resource,
        where: r.account_id == ^account.id,
        where: r.type == :device_pool
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> case do
        nil -> {:error, :not_found}
        resource -> {:ok, resource}
      end
    end

    def create_self_device_pool(%Account{} = account, admin) do
      %Portal.Resource{account_id: account.id}
      |> Ecto.Changeset.cast(Portal.Resource.self_device_pool_attrs(admin), [
        :type,
        :device_membership_criteria,
        :name
      ])
      |> Portal.Resource.changeset()
      |> Safe.unscoped()
      |> Safe.insert()
    end

    def fetch_account_owner_group(%Account{} = account) do
      %{name: name} = Portal.Group.account_owner_attrs()

      from(g in Portal.Group,
        where: g.account_id == ^account.id,
        where: g.name == ^name
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> case do
        nil -> {:error, :not_found}
        group -> {:ok, group}
      end
    end

    def create_account_owner_group(%Account{} = account) do
      %Portal.Group{account_id: account.id}
      |> Ecto.Changeset.cast(Portal.Group.account_owner_attrs(), [:name, :type])
      |> Portal.Group.changeset()
      |> Safe.unscoped()
      |> Safe.insert()
    end

    def fetch_self_device_pool_policy(%Account{} = account, group, resource) do
      from(p in Portal.Policy,
        where: p.account_id == ^account.id,
        where: p.group_id == ^group.id,
        where: p.resource_id == ^resource.id
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> case do
        nil -> {:error, :not_found}
        policy -> {:ok, policy}
      end
    end

    def create_self_device_pool_policy(%Account{} = account, group, resource) do
      %Portal.Policy{account_id: account.id}
      |> Ecto.Changeset.cast(
        %{
          group_id: group.id,
          resource_id: resource.id,
          description: "Lets the account owner reach their own devices."
        },
        [:group_id, :resource_id, :description]
      )
      |> Portal.Policy.changeset()
      |> Safe.unscoped()
      |> Safe.insert()
    end

    def fetch_oldest_admin(%Account{} = account) do
      from(a in Portal.Actor,
        where: a.account_id == ^account.id,
        where: a.type == :account_admin_user,
        order_by: [asc: a.inserted_at, asc: a.id],
        limit: 1
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> case do
        nil -> {:error, :not_found}
        actor -> {:ok, actor}
      end
    end

    def fetch_membership(%Account{} = account, group, actor) do
      from(m in Portal.Membership,
        where: m.account_id == ^account.id,
        where: m.group_id == ^group.id,
        where: m.actor_id == ^actor.id
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> case do
        nil -> {:error, :not_found}
        membership -> {:ok, membership}
      end
    end

    def create_membership(%Account{} = account, group, actor) do
      %Portal.Membership{account_id: account.id}
      |> Ecto.Changeset.cast(%{group_id: group.id, actor_id: actor.id}, [:group_id, :actor_id])
      |> Portal.Membership.changeset()
      |> Safe.unscoped()
      |> Safe.insert()
    end
  end
end
