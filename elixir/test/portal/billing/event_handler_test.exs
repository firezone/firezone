defmodule Portal.Billing.EventHandlerTest do
  use Portal.DataCase, async: true

  alias Portal.Billing.EventHandler
  alias Portal.Billing.EventHandler.Database
  alias Portal.Fixture
  alias Portal.Mocks.Stripe

  import ExUnit.CaptureLog
  import Portal.AccountFixtures

  describe "subscription_attrs/1" do
    test "builds the plan attributes the subscription's webhook applies" do
      trial_end = System.os_time(:second) + 3600
      {product, _price, subscription} = Stripe.build_all(:starter, "cus_attrs", 1)
      subscription = %{subscription | "status" => "trialing", "trial_end" => trial_end}

      Stripe.stub(Stripe.fetch_product_endpoint(product))

      assert {:ok, attrs} = EventHandler.subscription_attrs(subscription)

      assert attrs.metadata.stripe["subscription_id"] == subscription["id"]
      assert attrs.metadata.stripe["subscription_status"] == "trialing"
      assert attrs.metadata.stripe["product_name"] == "Starter"
      assert attrs.metadata.stripe["trial_ends_at"] == DateTime.from_unix!(trial_end)
      assert attrs.metadata.stripe["add_ons"] == []
      assert attrs.limits["users_count"] == 6
      assert attrs.limits["sites_count"] == 10
      refute Map.has_key?(attrs.limits, "monthly_active_users_count")
      refute Map.has_key?(attrs, :is_disabled)
      refute Map.has_key?(attrs, :disabled_reason)
    end

    test "returns an error when the product cannot be fetched" do
      {product, _price, subscription} = Stripe.build_all(:starter, "cus_attrs", 1)

      Stripe.stub([{"GET", "/v1/products/#{product["id"]}", 500, %{"error" => "Server error"}}])

      capture_log(fn ->
        assert {:error, :retry_later} = EventHandler.subscription_attrs(subscription)
      end)
    end
  end

  describe "handle_event/1 for invoice.finalized" do
    test "retries the event when the YC deal cap check fails" do
      Req.Test.stub(Portal.Billing.Stripe.APIClient, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => %{"message" => "boom"}})
      end)

      event =
        Stripe.build_event("invoice.finalized", %{
          "object" => "invoice",
          "id" => "in_1",
          "customer" => "cus_#{Stripe.random_id()}",
          "total_discount_amounts" => [%{"amount" => 100, "discount" => "di_1"}]
        })

      capture_log(fn ->
        assert {:error, {400, _}} = EventHandler.handle_event(event)
      end)

      refute Portal.Billing.Stripe.ProcessedEvents.event_processed?(event["id"])
    end

    test "records the event once the YC deal cap check passes" do
      event =
        Stripe.build_event("invoice.finalized", %{
          "object" => "invoice",
          "id" => "in_1",
          "customer" => "cus_#{Stripe.random_id()}",
          "total_discount_amounts" => []
        })

      assert {:ok, _event} = EventHandler.handle_event(event)
      assert Portal.Billing.Stripe.ProcessedEvents.event_processed?(event["id"])
    end

    test "processes invoices finalized in the same second" do
      customer_id = "cus_#{Stripe.random_id()}"
      created_at = DateTime.to_unix(DateTime.utc_now())

      for invoice_id <- ["in_1", "in_2"] do
        event =
          Stripe.build_event(
            "invoice.finalized",
            %{
              "object" => "invoice",
              "id" => invoice_id,
              "customer" => customer_id,
              "total_discount_amounts" => []
            },
            created_at
          )

        assert {:ok, _event} = EventHandler.handle_event(event)
        assert Portal.Billing.Stripe.ProcessedEvents.event_processed?(event["id"])
      end
    end
  end

  describe "handle_event/1 with customer.updated" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      %{account: account}
    end

    test "updates account with legal_name from customer name", %{account: account} do
      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          name: "Updated Legal Name",
          email: "updated@example.com",
          metadata: %{
            "account_id" => account.id
          }
        )

      event = Stripe.build_event("customer.updated", customer)

      # Mock the fetch customer endpoint (called to get account_id from metadata)
      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.legal_name == "Updated Legal Name"
    end

    test "uses account_name from metadata for name but legal_name from customer name", %{
      account: account
    } do
      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          name: "Legal Corp Inc",
          email: "updated@example.com",
          metadata: %{
            "account_id" => account.id,
            "account_name" => "Friendly Display Name"
          }
        )

      event = Stripe.build_event("customer.updated", customer)

      # Mock the fetch customer endpoint (called to get account_id from metadata)
      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.name == "Friendly Display Name"
      assert updated_account.legal_name == "Legal Corp Inc"
    end

    test "syncs the billing address", %{account: account} do
      address = %{"line1" => "1 Main St", "city" => "Oakland", "country" => "US"}

      stripe = handle_address_update(account, address)
      assert stripe.billing_address.city == "Oakland"
      assert stripe.customer_id == account.metadata.stripe.customer_id
    end

    test "removes a billing address that was removed in Stripe", %{account: account} do
      account =
        update_account(account, metadata: %{stripe: %{billing_address: %{city: "Oakland"}}})

      assert account.metadata.stripe.billing_address.city == "Oakland"
      assert handle_address_update(account, nil).billing_address == nil
    end

    defp handle_address_update(account, address) do
      customer =
        [id: account.metadata.stripe.customer_id, metadata: %{"account_id" => account.id}]
        |> Stripe.build_customer()
        |> Map.put("address", address)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))
      event = Stripe.build_event("customer.updated", customer)
      assert {:ok, _event} = EventHandler.handle_event(event)

      Portal.Repo.get!(Portal.Account, account.id).metadata.stripe
    end

    test "applies an account slug edited in Stripe", %{account: account} do
      event = slug_event(account, " New-Custom-Slug ", %{"account_slug" => account.slug})

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get!(Portal.Account, account.id).slug == "new_custom_slug"
    end

    test "keeps the slug when the update did not edit it in Stripe", %{account: account} do
      original_slug = account.slug
      event = slug_event(account, "stale_slug", %{"account_name" => "Old Name"})

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get!(Portal.Account, account.id).slug == original_slug
    end

    test "logs a slug it cannot apply and still applies the rest", %{account: account} do
      original_slug = account.slug
      event = slug_event(account, "bad slug!", %{"account_slug" => account.slug})

      log = capture_log(fn -> assert {:ok, _event} = EventHandler.handle_event(event) end)

      assert log =~ "Cannot set the account slug from Stripe"
      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.slug == original_slug
      assert updated_account.legal_name == "Slug Corp"
    end
  end

  describe "handle_event/1 with customer.subscription.deleted" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      %{account: account}
    end

    test "disables account when subscription is deleted", %{account: account} do
      subscription = Stripe.subscription_object(account.metadata.stripe.customer_id, %{}, %{}, 1)
      subscription = Map.put(subscription, "status", "canceled")

      event = Stripe.build_event("customer.subscription.deleted", subscription)

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.is_disabled == true
      assert updated_account.disabled_reason == "Stripe subscription deleted"
    end
  end

  describe "handle_event/1 for an account that does not exist" do
    setup do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(id: customer_id, metadata: %{"account_id" => Ecto.UUID.generate()})

      %{customer_id: customer_id, customer: customer}
    end

    test "acknowledges customer.subscription.deleted with a warning", %{
      customer_id: customer_id,
      customer: customer
    } do
      subscription = Stripe.subscription_object(customer_id, %{}, %{}, 1)
      event = Stripe.build_event("customer.subscription.deleted", subscription)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      {result, log} = with_log(fn -> EventHandler.handle_event(event) end)

      assert {:ok, _event} = result
      assert log =~ "[warning] Skipping stripe event for an account that does not exist"
      refute Fixture.logged_lines(log) =~ "[error]"
    end

    test "acknowledges customer.subscription.created with a warning", %{
      customer_id: customer_id,
      customer: customer
    } do
      {product, _price, subscription} = Stripe.build_all(:team, customer_id, 10)
      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++ Stripe.fetch_product_endpoint(product)
      )

      {result, log} = with_log(fn -> EventHandler.handle_event(event) end)

      assert {:ok, _event} = result
      assert log =~ "[warning] Skipping stripe event for an account that does not exist"
      refute Fixture.logged_lines(log) =~ "[error]"
    end

    test "acknowledges customer.updated with a warning", %{customer: customer} do
      event = Stripe.build_event("customer.updated", customer)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      {result, log} = with_log(fn -> EventHandler.handle_event(event) end)

      assert {:ok, _event} = result
      assert log =~ "[warning] Skipping stripe event for an account that does not exist"
      refute Fixture.logged_lines(log) =~ "[error]"
    end
  end

  describe "handle_event/1 with customer.created" do
    test "returns error when required metadata is missing" do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Incomplete Corp",
          email: "admin@incomplete.com",
          metadata: %{}
        )

      event = Stripe.build_event("customer.created", customer)

      assert {:error, :missing_custom_metadata} = EventHandler.handle_event(event)
    end

    test "skips account creation when account_id already in metadata" do
      customer_id = "cus_" <> Stripe.random_id()
      existing_account_id = Ecto.UUID.generate()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Existing Corp",
          email: "admin@existing.com",
          metadata: %{
            "account_id" => existing_account_id,
            "company_website" => "existing.com",
            "account_owner_first_name" => "Test",
            "account_owner_last_name" => "User"
          }
        )

      event = Stripe.build_event("customer.created", customer)

      assert {:ok, _event} = EventHandler.handle_event(event)

      # No account should be created
      account = Portal.Repo.get_by(Portal.Account, slug: "existing")
      assert account == nil
    end

    test "creates account with all defaults when metadata is complete" do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "New Corp Inc",
          email: "billing@newcorp.com",
          metadata: %{
            "company_website" => "https://newcorp.com",
            "account_owner_first_name" => "Jane",
            "account_owner_last_name" => "Doe"
          }
        )

      event = Stripe.build_event("customer.created", customer)

      # Mock the update customer endpoint (called to set account_id in Stripe metadata)
      # and the create subscription endpoint
      expectations =
        [{"POST", "/v1/customers/#{customer_id}", 200, customer}] ++
          Stripe.mock_create_subscription_endpoint()

      Stripe.stub(expectations)

      assert {:ok, _event} = EventHandler.handle_event(event)

      # Account should be created
      account = Portal.Repo.get_by(Portal.Account, slug: "newcorp")
      assert account != nil
      assert account.name == "New Corp Inc"
      assert account.legal_name == "New Corp Inc"

      # Email OTP provider should be created
      email_provider = Portal.Repo.get_by(Portal.EmailOTP.AuthProvider, account_id: account.id)
      assert email_provider != nil
      assert email_provider.name == "Email (OTP)"

      # Admin actor should be created
      admin = Portal.Repo.get_by(Portal.Actor, account_id: account.id, type: :account_admin_user)
      assert admin != nil
      assert admin.email == "billing@newcorp.com"
      assert admin.name == "Jane Doe"

      pool =
        Portal.Repo.get_by!(Portal.Resource, account_id: account.id, type: :device_pool)

      assert pool.name == "Jane's devices"

      assert pool.device_membership_criteria ==
               Portal.Resource.DeviceMembershipCriteria.own_devices()

      assert is_nil(pool.address)

      assert Portal.Repo.get_by!(Portal.Group, account_id: account.id, name: "Everyone")

      owner_group =
        Portal.Repo.get_by!(Portal.Group, account_id: account.id, name: "Account owner")

      assert owner_group.type == :static

      policy = Portal.Repo.get_by!(Portal.Policy, account_id: account.id, resource_id: pool.id)
      assert policy.group_id == owner_group.id

      admin =
        Portal.Repo.get_by!(Portal.Actor, account_id: account.id, type: :account_admin_user)

      assert Portal.Repo.get_by!(Portal.Membership,
               account_id: account.id,
               group_id: owner_group.id,
               actor_id: admin.id
             )
    end
  end

  describe "handle_event/1 with subscription active events" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "processes subscription with a single plan product", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.is_disabled == false
    end

    test "adds an add-on quantity to the limit it names", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 100)

      add_on = add_on_product("adhoc_service_accounts_count")
      subscription = add_items(subscription, [{add_on, 10_000}])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product) ++
          Stripe.fetch_product_endpoint(add_on)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.adhoc_service_accounts_count == 10_000

      assert [
               %Portal.Account.Metadata.Stripe.AddOn{
                 name: "Add-on",
                 quantity: 10_000,
                 limit: "adhoc_service_accounts_count"
               }
             ] = updated.metadata.stripe.add_ons

      assert updated.limits.monthly_active_users_count == 100
    end

    test "adds add-ons on top of the plan limit and sums them", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 5)

      first = add_on_product("sites_count")
      second = add_on_product("sites_count")
      subscription = add_items(subscription, [{first, 3}, {second, 4}])

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product) ++
          Stripe.fetch_product_endpoint(first) ++
          Stripe.fetch_product_endpoint(second)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get!(Portal.Account, account.id).limits.sites_count == 107
    end

    test "keeps an unlimited limit unlimited", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      add_on = add_on_product("sites_count")
      subscription = add_items(subscription, [{add_on, 5}])

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product) ++
          Stripe.fetch_product_endpoint(add_on)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get!(Portal.Account, account.id).limits.sites_count == nil
    end

    test "resets an add-on limit when the add-on is removed", %{
      account: account,
      customer: customer
    } do
      update_account(account, %{limits: %{adhoc_service_accounts_count: 50}})

      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.adhoc_service_accounts_count == 0
      assert updated.metadata.stripe.add_ons == []
    end

    test "ignores an add-on for an unknown limit", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      add_on = add_on_product("not_a_limit")
      subscription = add_items(subscription, [{add_on, 5}])

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product) ++
          Stripe.fetch_product_endpoint(add_on)
      )

      log =
        capture_log(fn ->
          assert {:ok, _event} = EventHandler.handle_event(event)
        end)

      assert log =~ "Ignoring add-on for unknown limit"
      assert Portal.Repo.get!(Portal.Account, account.id).is_disabled == false
    end

    test "leaves the staff-set unified_devices flag alone", %{
      account: account,
      customer: customer
    } do
      account = put_unified_devices(account, true)
      assert account.metadata.stripe.customer_id == "cus_existing123"

      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} =
               EventHandler.handle_event(
                 Stripe.build_event("customer.subscription.updated", subscription)
               )

      assert {:ok, _event} =
               EventHandler.handle_event(Stripe.build_event("customer.updated", customer))

      assert {:ok, _account} =
               Database.update_account_by_id(account.id, %{
                 metadata: %{stripe: %{customer_id: "cus_other"}}
               })

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.metadata.unified_devices == true
      assert updated.metadata.stripe.customer_id == "cus_other"
    end

    test "processes plan product and warns on unrecognized product", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      unknown = Stripe.build_product(id: "prod_unknown_xyz", name: "Unknown", metadata: %{})
      subscription = add_items(subscription, [{unknown, 1}])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product) ++
          Stripe.fetch_product_endpoint(unknown)
      )

      log =
        capture_log(fn ->
          assert {:ok, _event} = EventHandler.handle_event(event)
        end)

      assert log =~ "Ignoring unrecognized product in subscription"
      assert Portal.Repo.get!(Portal.Account, account.id).is_disabled == false
    end

    test "returns error when subscription has multiple plan products", %{
      account: account,
      customer: customer
    } do
      {_product1, _price1, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 10)

      team_price = Stripe.build_price(product: "prod_test_team")
      team_item = Stripe.build_subscription_item(price: team_price, quantity: 5)
      subscription = update_in(subscription, ["items", "data"], &[team_item | &1])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:error, :multiple_plan_products} = EventHandler.handle_event(event)
    end

    test "returns error when subscription has no plan products", %{
      account: account,
      customer: customer
    } do
      subscription =
        Stripe.build_subscription(
          customer: account.metadata.stripe.customer_id,
          items: [[price: Stripe.build_price(product: "prod_unknown_xyz"), quantity: 1]]
        )

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:error, :no_plan_product} = EventHandler.handle_event(event)
    end

    test "sets the monthly active users limit from Enterprise seats", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 42, %{
          "monthly_active_users_count" => "7"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.monthly_active_users_count == 42
    end

    test "sets the Relay throughput limit from subscription metadata", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 1, %{
          "relay_throughput_mbps" => "15"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.relay_throughput_mbps == 15
    end

    test "leaves the Relay throughput limit unlimited when metadata says so", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 1, %{
          "relay_throughput_mbps" => "unlimited"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.relay_throughput_mbps == nil
    end

    test "sets the flow-log limits from metadata", %{account: account, customer: customer} do
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 1, %{
          "flow_log_responder_refill_rate" => "5000",
          "flow_log_responder_capacity" => "5000000"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.flow_log_responder_refill_rate == 5000
      assert updated.limits.flow_log_responder_capacity == 5_000_000
    end

    test "sets the monthly active users limit from Business seats", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:business, account.metadata.stripe.customer_id, 25, %{
          "monthly_active_users_count" => "7"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.monthly_active_users_count == 25
      assert updated.limits.users_count == nil
      assert updated.metadata.stripe.product_name == "Business"
    end

    test "sets connected_devices_per_actor from product metadata", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 5, %{
          "connected_devices_per_actor" => "3"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get!(Portal.Account, account.id).limits.connected_devices_per_actor == 3
    end

    test "treats \"unlimited\" connected_devices_per_actor as no limit", %{
      account: account,
      customer: customer
    } do
      update_account(account, %{limits: %{connected_devices_per_actor: 3}})

      {product, _price, subscription} =
        Stripe.build_all(:enterprise, account.metadata.stripe.customer_id, 5, %{
          "connected_devices_per_actor" => "unlimited"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get!(Portal.Account, account.id).limits.connected_devices_per_actor ==
               nil
    end

    test "clears the monthly active users limit for Team seats", %{
      account: account,
      customer: customer
    } do
      update_account(account, %{limits: %{monthly_active_users_count: 99}})

      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 42, %{
          "monthly_active_users_count" => "7"
        })

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.monthly_active_users_count == nil
      assert updated.limits.users_count == 42
    end

    test "clears account limit flags when subscription update increases limits", %{
      account: account,
      customer: customer
    } do
      # Set limit flags on the account indicating limits exceeded
      update_account(account, %{
        users_limit_exceeded: true,
        limits: %{users_count: 1}
      })

      # Verify limit flag is set
      account_before = Portal.Repo.get!(Portal.Account, account.id)
      assert account_before.users_limit_exceeded

      # Process subscription update with higher limits
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 100)

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      # Limit flags should be cleared after subscription update
      updated = Portal.Repo.get!(Portal.Account, account.id)
      refute Portal.Billing.any_limit_exceeded?(updated)
    end

    test "sets account limit flags when subscription update results in exceeded limits", %{
      account: account,
      customer: customer
    } do
      # Create actors to exceed the limit
      Portal.ActorFixtures.actor_fixture(account: account, type: :account_user)
      Portal.ActorFixtures.actor_fixture(account: account, type: :account_user)
      Portal.ActorFixtures.actor_fixture(account: account, type: :account_user)

      # Account starts with no limit flags set
      refute Portal.Billing.any_limit_exceeded?(account)

      # Process subscription update with low limits (1 user)
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 1)

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      # Limit flags should be set after subscription update
      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.users_limit_exceeded
    end
  end

  describe "handle_event/1 with customer.subscription.paused" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "disables account when subscription is paused", %{account: account, customer: customer} do
      subscription = Stripe.subscription_object(account.metadata.stripe.customer_id, %{}, %{}, 1)
      subscription = Map.put(subscription, "status", "paused")

      event = Stripe.build_event("customer.subscription.paused", subscription)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.is_disabled == true
      assert updated_account.disabled_reason == "Stripe subscription paused"
    end
  end

  describe "handle_event/1 with customer.subscription.updated (paused)" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "disables account when subscription is paused via update event", %{
      account: account,
      customer: customer
    } do
      subscription = Stripe.subscription_object(account.metadata.stripe.customer_id, %{}, %{}, 1)
      subscription = Stripe.pause_subscription(subscription)

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.is_disabled == true
      assert updated_account.disabled_reason == "Stripe subscription paused"
    end
  end

  describe "handle_event/1 with unknown event type" do
    test "handles unknown event types gracefully" do
      customer = Stripe.build_customer(id: "cus_test123")
      event = Stripe.build_event("some.unknown.event", customer)

      assert {:ok, _event} = EventHandler.handle_event(event)
    end
  end

  describe "handle_event/1 with already processed events" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      %{account: account}
    end

    test "skips already processed events", %{account: account} do
      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          name: "Updated Name",
          metadata: %{"account_id" => account.id}
        )

      event = Stripe.build_event("customer.updated", customer)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      # Process the event first time
      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.legal_name == "Updated Name"

      # Update the account name back
      update_account(updated_account, %{legal_name: "Original Name"})

      # Process the same event again - should be skipped
      assert {:ok, _event} = EventHandler.handle_event(event)

      # Account should not be updated because event was skipped
      final_account = Portal.Repo.get!(Portal.Account, account.id)
      assert final_account.legal_name == "Original Name"
    end

    test "skips older events based on chronological order", %{account: account} do
      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          name: "Newer Name",
          metadata: %{"account_id" => account.id}
        )

      # Create a newer event first
      newer_time = DateTime.utc_now() |> DateTime.to_unix()
      newer_event = Stripe.build_event("customer.updated", customer, newer_time)

      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      # Process newer event
      assert {:ok, _event} = EventHandler.handle_event(newer_event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.legal_name == "Newer Name"

      # Reset the name
      update_account(updated_account, %{legal_name: "Reset Name"})

      # Now try to process an older event (1 hour older)
      older_customer = Map.put(customer, "name", "Older Name")
      older_time = newer_time - 3600
      # Need a different event ID for the older event
      older_event =
        Stripe.build_event("customer.updated", older_customer, older_time)
        |> Map.put("id", "evt_older_" <> Stripe.random_id())

      # The older event should be skipped
      assert {:ok, _event} = EventHandler.handle_event(older_event)

      # Account should not be updated because event was older
      final_account = Portal.Repo.get!(Portal.Account, account.id)
      assert final_account.legal_name == "Reset Name"
    end
  end

  describe "handle_event/1 with customer.created - slug generation" do
    test "uses account_slug from metadata in its canonical form" do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Slug Test Corp",
          email: "admin@slugtest.com",
          metadata: %{
            "company_website" => "https://slugtest.com",
            "account_owner_first_name" => "Test",
            "account_owner_last_name" => "User",
            "account_slug" => " Custom-Provided_Slug "
          }
        )

      event = Stripe.build_event("customer.created", customer)

      Stripe.stub([
        {"POST", "/v1/customers/#{customer_id}", 200, customer},
        {"POST", "/v1/subscriptions", 200, Stripe.subscription_object(customer_id, %{}, %{}, 1)}
      ])

      assert {:ok, _event} = EventHandler.handle_event(event)

      assert Portal.Repo.get_by(Portal.Account, slug: "custom_provided_slug")
    end

    test "does not create the account for an account_slug with a bad format" do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Bad Slug Corp",
          email: "admin@badslug.com",
          metadata: %{
            "company_website" => "https://badslug.com",
            "account_owner_first_name" => "Test",
            "account_owner_last_name" => "User",
            "account_slug" => "bad slug!"
          }
        )

      event = Stripe.build_event("customer.created", customer)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, _reason} = EventHandler.handle_event(event)
        end)

      assert log =~ "Failed to create account from Stripe"
      refute Portal.Repo.get_by(Portal.Account, legal_name: "Bad Slug Corp")
    end

    test "extracts slug from company website path when no host" do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Path Test Corp",
          email: "admin@pathtest.com",
          metadata: %{
            "company_website" => "pathtest.com",
            "account_owner_first_name" => "Test",
            "account_owner_last_name" => "User"
          }
        )

      event = Stripe.build_event("customer.created", customer)

      Stripe.stub([
        {"POST", "/v1/customers/#{customer_id}", 200, customer},
        {"POST", "/v1/subscriptions", 200, Stripe.subscription_object(customer_id, %{}, %{}, 1)}
      ])

      assert {:ok, _event} = EventHandler.handle_event(event)

      # The slug should be extracted from the path
      account = Portal.Repo.get_by(Portal.Account, slug: "pathtest")
      assert account != nil
    end
  end

  describe "handle_event/1 with subscription metadata parsing" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "parses string 'true' and 'false' values in metadata", %{
      account: account,
      customer: customer
    } do
      # Build a subscription with string boolean metadata
      product =
        Stripe.build_product(
          id: "prod_test_team",
          name: "Team",
          metadata: %{
            "policy_conditions" => "true",
            "idp_sync" => "false",
            "sites_count" => 100
          }
        )

      price = Stripe.build_price(product: product["id"])

      subscription =
        Stripe.build_subscription(customer: customer["id"], items: [[price: price, quantity: 5]])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.features.policy_conditions == true
      assert updated.features.idp_sync == false
    end

    test "parses numeric string limits in metadata", %{account: account, customer: customer} do
      # Build a subscription with string number in metadata
      product =
        Stripe.build_product(
          id: "prod_test_team",
          name: "Team",
          metadata: %{
            "sites_count" => "50",
            "service_accounts_count" => "25"
          }
        )

      price = Stripe.build_price(product: product["id"])

      subscription =
        Stripe.build_subscription(customer: customer["id"], items: [[price: price, quantity: 5]])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.sites_count == 50
      assert updated.limits.service_accounts_count == 25
    end

    test "updates account_admin_users_count when upgrading plan", %{
      account: account,
      customer: customer
    } do
      # Start with starter plan limits
      update_account(account, %{limits: %{account_admin_users_count: 1, sites_count: 10}})

      account_before = Portal.Repo.get!(Portal.Account, account.id)
      assert account_before.limits.account_admin_users_count == 1

      # Update to team plan (account_admin_users_count: 10)
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 10)

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.account_admin_users_count == 10
      assert updated.limits.sites_count == 100
    end

    test "resets limit to nil when field not in new subscription metadata", %{
      account: account,
      customer: customer
    } do
      # Set up account with existing limits
      update_account(account, %{limits: %{account_admin_users_count: 5, sites_count: 50}})

      account_before = Portal.Repo.get!(Portal.Account, account.id)
      assert account_before.limits.account_admin_users_count == 5

      # Process subscription with metadata that DOESN'T include account_admin_users_count
      product =
        Stripe.build_product(
          id: "prod_test_team",
          name: "Team",
          metadata: %{
            "sites_count" => "100"
          }
        )

      price = Stripe.build_price(product: product["id"])

      subscription =
        Stripe.build_subscription(customer: customer["id"], items: [[price: price, quantity: 5]])

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.sites_count == 100
      # Limit field not in metadata is reset to nil (not preserved)
      assert updated.limits.account_admin_users_count == nil
    end

    test "sets users_count from quantity when no limit fields in metadata", %{
      account: account,
      customer: customer
    } do
      update_account(account, %{
        limits: %{
          account_admin_users_count: 5,
          sites_count: 50,
          service_accounts_count: 20
        }
      })

      # Process subscription with only feature flags, no limits
      product =
        Stripe.build_product(
          id: "prod_test_team",
          name: "Team",
          metadata: %{"policy_conditions" => "true"}
        )

      price = Stripe.build_price(product: product["id"])

      subscription =
        Stripe.build_subscription(customer: customer["id"], items: [[price: price, quantity: 5]])

      event = Stripe.build_event("customer.subscription.updated", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)

      # All limits reset to nil when not in metadata
      assert updated.limits.account_admin_users_count == nil
      assert updated.limits.sites_count == nil
      assert updated.limits.service_accounts_count == nil

      # users_count is set from subscription quantity
      assert updated.limits.users_count == 5
    end
  end

  describe "handle_event/1 with subscription.resumed" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          },
          is_disabled: true,
          disabled_reason: "Stripe subscription paused"
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "re-enables account when subscription is resumed", %{
      account: account,
      customer: customer
    } do
      {product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 10)

      # Make sure it's resumed (no pause_collection)
      subscription = Stripe.resume_subscription(subscription)

      event = Stripe.build_event("customer.subscription.resumed", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.is_disabled == false
      assert updated_account.disabled_reason == nil
    end
  end

  describe "handle_event/1 with customer.updated - error paths" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      %{account: account}
    end

    test "creates account when customer_not_provisioned", %{account: _account} do
      # Use a customer_id that doesn't have an account
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "New Customer Corp",
          email: "new@customer.com",
          metadata: %{
            "company_website" => "https://newcustomer.com",
            "account_owner_first_name" => "New",
            "account_owner_last_name" => "Customer"
          }
        )

      # Fetch customer returns no account_id, triggering customer_not_provisioned
      customer_without_account_id =
        Stripe.build_customer(id: customer_id, metadata: %{})

      event = Stripe.build_event("customer.updated", customer)

      Stripe.stub([
        {"GET", "/v1/customers/#{customer_id}", 200, customer_without_account_id},
        {"POST", "/v1/customers/#{customer_id}", 200, customer},
        {"POST", "/v1/subscriptions", 200, Stripe.subscription_object(customer_id, %{}, %{}, 1)}
      ])

      assert {:ok, _event} = EventHandler.handle_event(event)

      # Account should be created
      account = Portal.Repo.get_by(Portal.Account, slug: "newcustomer")
      assert account != nil
    end

    test "returns error when fetch_customer fails", %{account: _account} do
      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Error Corp",
          metadata: %{}
        )

      event = Stripe.build_event("customer.updated", customer)

      # Stripe fetch customer returns error
      Stripe.stub([{"GET", "/v1/customers/#{customer_id}", 500, %{"error" => "Server error"}}])

      assert {:error, :retry_later} = EventHandler.handle_event(event)
    end
  end

  describe "handle_event/1 with customer.deleted" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "disables account when customer is deleted", %{account: account, customer: customer} do
      Stripe.stub(Stripe.fetch_customer_endpoint(customer))

      assert :ok = EventHandler.handle_customer_deleted(customer)

      updated_account = Portal.Repo.get!(Portal.Account, account.id)
      assert updated_account.is_disabled == true
      assert updated_account.disabled_reason == "Stripe customer deleted"
    end
  end

  describe "handle_event/1 with subscription error paths" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      %{account: account}
    end

    test "returns error when fetch_customer fails during subscription update", %{
      account: account
    } do
      {_product, _price, subscription} =
        Stripe.build_all(:team, account.metadata.stripe.customer_id, 10)

      event = Stripe.build_event("customer.subscription.created", subscription)

      # Stripe fetch customer returns error
      Stripe.stub([
        {"GET", "/v1/customers/#{account.metadata.stripe.customer_id}", 500,
         %{"error" => "Server error"}}
      ])

      assert {:error, :retry_later} = EventHandler.handle_event(event)
    end
  end

  describe "handle_event/1 with customer.created - error paths" do
    test "returns slug_taken error when slug already exists" do
      # Create an existing account with the target slug
      _existing = account_fixture(%{slug: "slugconflict"})

      customer_id = "cus_" <> Stripe.random_id()

      customer =
        Stripe.build_customer(
          id: customer_id,
          name: "Slug Conflict Corp",
          email: "admin@slugconflict.com",
          metadata: %{
            "company_website" => "https://slugconflict.com",
            "account_owner_first_name" => "Test",
            "account_owner_last_name" => "User"
          }
        )

      event = Stripe.build_event("customer.created", customer)

      Stripe.stub([
        {"POST", "/v1/customers/#{customer_id}", 200, customer},
        {"POST", "/v1/subscriptions", 200, Stripe.subscription_object(customer_id, %{}, %{}, 1)}
      ])

      assert {:error, :slug_taken} = EventHandler.handle_event(event)
    end
  end

  describe "handle_event/1 with subscription metadata - boolean false" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "parses boolean false value in metadata", %{account: account, customer: customer} do
      product =
        Stripe.build_product(
          id: "prod_test_team",
          name: "Team",
          metadata: %{
            "policy_conditions" => false,
            "sites_count" => 100
          }
        )

      price = Stripe.build_price(product: product["id"])

      subscription =
        Stripe.build_subscription(customer: customer["id"], items: [[price: price, quantity: 5]])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.features.policy_conditions == false
    end

    test "ignores unrecognized metadata keys", %{account: account, customer: customer} do
      product =
        Stripe.build_product(
          id: "prod_test_team",
          name: "Team",
          metadata: %{
            "some_unknown_key" => "unknown_value",
            "another_random_field" => 123,
            "sites_count" => 50
          }
        )

      price = Stripe.build_price(product: product["id"])

      subscription =
        Stripe.build_subscription(customer: customer["id"], items: [[price: price, quantity: 5]])

      event = Stripe.build_event("customer.subscription.created", subscription)

      Stripe.stub(
        Stripe.fetch_customer_endpoint(customer) ++
          Stripe.fetch_product_endpoint(product)
      )

      assert {:ok, _event} = EventHandler.handle_event(event)

      # Should process without error, ignoring unrecognized keys
      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.limits.sites_count == 50
    end
  end

  describe "handle_event/1 chronological order - newer event" do
    setup do
      account =
        account_fixture(%{
          metadata: %{
            stripe: %{
              customer_id: "cus_existing123"
            }
          }
        })

      customer =
        Stripe.build_customer(
          id: account.metadata.stripe.customer_id,
          metadata: %{"account_id" => account.id}
        )

      %{account: account, customer: customer}
    end

    test "processes newer event when older event was already processed", %{
      account: account,
      customer: customer
    } do
      # First, process an older event
      old_customer = Map.put(customer, "name", "Old Name")
      old_time = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.to_unix()
      old_event = Stripe.build_event("customer.updated", old_customer, old_time)

      Stripe.stub(Stripe.fetch_customer_endpoint(old_customer))

      assert {:ok, _event} = EventHandler.handle_event(old_event)

      updated = Portal.Repo.get!(Portal.Account, account.id)
      assert updated.legal_name == "Old Name"

      # Now process a newer event
      new_customer = Map.put(customer, "name", "New Name")
      new_time = DateTime.utc_now() |> DateTime.to_unix()
      new_event = Stripe.build_event("customer.updated", new_customer, new_time)

      Stripe.stub(Stripe.fetch_customer_endpoint(new_customer))

      assert {:ok, _event} = EventHandler.handle_event(new_event)

      # The newer event should be processed
      final = Portal.Repo.get!(Portal.Account, account.id)
      assert final.legal_name == "New Name"
    end
  end

  describe "Database.slug_exists?/1" do
    test "returns true when slug exists" do
      _account = account_fixture(%{slug: "existing_slug"})

      assert EventHandler.Database.slug_exists?("existing_slug") == true
    end

    test "returns false when slug does not exist" do
      assert EventHandler.Database.slug_exists?("nonexistent_slug") == false
    end
  end

  defp add_on_product(limit) do
    Stripe.build_product(name: "Add-on", metadata: %{"adds_to_limit" => limit})
  end

  defp add_items(subscription, products_and_quantities) do
    items =
      for {product, quantity} <- products_and_quantities do
        Stripe.build_subscription_item(
          price: Stripe.build_price(product: product["id"]),
          quantity: quantity
        )
      end

    update_in(subscription, ["items", "data"], &(items ++ &1))
  end

  defp slug_event(account, slug, previous_metadata) do
    customer =
      Stripe.build_customer(
        id: account.metadata.stripe.customer_id,
        name: "Slug Corp",
        email: "updated@example.com",
        metadata: %{"account_id" => account.id, "account_slug" => slug}
      )

    Stripe.stub(Stripe.fetch_customer_endpoint(customer))

    "customer.updated"
    |> Stripe.build_event(customer)
    |> put_in(["data", "previous_attributes"], %{"metadata" => previous_metadata})
  end
end
