defmodule Portal.ActorFixtures do
  @moduledoc """
  Test helpers for creating actors and related data.
  """

  import Portal.AccountFixtures

  @doc """
  Generate valid actor attributes with sensible defaults.
  """
  def valid_actor_attrs(attrs \\ %{}) do
    unique_num = System.unique_integer([:positive, :monotonic])
    first_name = Enum.random(~w[Wade Dave Seth Riley Gilbert Jorge Dan Brian Roberto Ramon Juan])
    last_name = Enum.random(~w[Robyn Traci Desiree Jon Bob Karl Joe Alberta Lynda Cara Brandi])

    # For account_user and account_admin_user, we need an email (database constraint)
    # For service_account and api_client, we must NOT have an email
    type = Map.get(attrs, :type, :account_user)

    base_attrs = %{
      name: "#{first_name} #{last_name} #{unique_num}",
      type: type
    }

    # Add email for user types that require it
    base_attrs =
      if type in [:account_user, :account_admin_user] do
        Map.put(
          base_attrs,
          :email,
          "#{String.downcase(first_name)}.#{String.downcase(last_name)}.#{unique_num}@example.com"
        )
      else
        base_attrs
      end

    Enum.into(attrs, base_attrs)
  end

  @doc """
  Generate an actor with valid default attributes.

  The actor will be created with an associated account unless one is provided.

  ## Examples

      actor = actor_fixture()
      actor = actor_fixture(name: "John Doe")
      actor = actor_fixture(account: account, type: :account_admin_user)

  """
  def actor_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})

    # Get or create account
    account = Map.get(attrs, :account) || account_fixture()

    # Build actor attrs without the account key
    actor_attrs =
      attrs
      |> Map.delete(:account)
      |> valid_actor_attrs()

    {:ok, actor} =
      %Portal.Actor{}
      |> Ecto.Changeset.cast(actor_attrs, [
        :name,
        :type,
        :email,
        :allow_email_otp_sign_in,
        :password_hash
      ])
      |> Ecto.Changeset.put_assoc(:account, account)
      |> Portal.Actor.changeset()
      |> Portal.Repo.insert()

    actor
  end

  @doc """
  Generate an admin actor.
  """
  def admin_actor_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})
    actor_fixture(Map.put(attrs, :type, :account_admin_user))
  end

  @doc """
  Generate a service account actor.
  """
  def service_account_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})
    actor_fixture(Map.put(attrs, :type, :service_account))
  end

  @doc """
  Generate an API client actor.
  """
  def api_client_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})
    actor_fixture(Map.put(attrs, :type, :api_client))
  end

  @doc """
  Generate the actor that owns an account's legacy Gateway tokens. Built as a
  struct because no cast may set this type.
  """
  def legacy_gateway_actor_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})
    account = Map.get_lazy(attrs, :account, fn -> account_fixture() end)

    %Portal.Actor{account_id: account.id, type: :legacy_gateway, name: "Legacy Gateway"}
    |> Ecto.Changeset.change()
    |> Portal.Actor.changeset()
    |> Portal.Repo.insert!()
  end

  @doc """
  Generate an actor with an email.
  """
  def actor_with_email_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})
    unique_num = System.unique_integer([:positive, :monotonic])
    email = "user#{unique_num}@example.com"

    actor_fixture(Map.put(attrs, :email, email))
  end

  @doc """
  Generate a disabled actor.
  """
  def disabled_actor_fixture(attrs \\ %{}) do
    attrs = Enum.into(attrs, %{})
    actor = actor_fixture(attrs)

    actor
    |> Ecto.Changeset.change(is_disabled: true)
    |> Portal.Repo.update!()
  end

  @doc "Mark an actor as created by a directory and preload its account."
  def mark_created_by_directory(actor_id, directory) do
    Portal.Actor
    |> Portal.Repo.get_by!(id: actor_id)
    |> Ecto.Changeset.change(created_by_directory_id: directory.id)
    |> Portal.Repo.update!()
    |> Portal.Repo.preload(:account)
  end

  @doc """
  Update an actor's preferences, such as the channels a notification uses.

      actor_preferences_fixture(actor, notifications: %{outdated_gateways: []})

  """
  def actor_preferences_fixture(actor, attrs \\ %{}) do
    preferences_fields = Portal.Actor.Preferences.__schema__(:fields) -- [:notifications]
    notifications_fields = Portal.Actor.Preferences.Notifications.__schema__(:fields)

    actor
    |> Ecto.Changeset.cast(%{preferences: Enum.into(attrs, %{})}, [])
    |> Ecto.Changeset.cast_embed(:preferences,
      with: fn preferences, attrs ->
        (preferences || %Portal.Actor.Preferences{})
        |> Ecto.Changeset.cast(attrs, preferences_fields)
        |> Ecto.Changeset.cast_embed(:notifications,
          with: fn notifications, attrs ->
            Ecto.Changeset.cast(
              notifications || %Portal.Actor.Preferences.Notifications{},
              attrs,
              notifications_fields
            )
          end
        )
      end
    )
    |> Portal.Repo.update!()
  end
end
