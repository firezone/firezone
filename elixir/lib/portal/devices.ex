defmodule Portal.Devices do
  @moduledoc """
  Domain functions for provisioning devices, shared between the admin
  LiveView (`PortalWeb.Live.Sites`) and the REST API
  (`PortalAPI.GatewayController`) so there's one source of truth for the
  "insert a gateway and mint its single-owner token" flow.
  """

  alias Portal.Authentication
  alias Portal.Device
  alias Portal.DeviceToken
  alias Portal.Site
  alias __MODULE__.Database

  @doc "Puts the slug a device named in `changeset` gets in `account_id`, see `next_free_slug/3`."
  @spec put_free_slug(Ecto.Changeset.t(), Ecto.UUID.t(), String.t() | nil) :: Ecto.Changeset.t()
  defdelegate put_free_slug(changeset, account_id, owner_name), to: Database

  @doc """
  The slug a device named `name` gets in `account_id`, composed by the `device_slug`
  database function: the name's first dotted part, lowercased, with `owner_name`'s
  first name in front unless the name already carries it, then numbered when
  another device in the account holds it.
  """
  @spec next_free_slug(Ecto.UUID.t(), String.t(), String.t() | nil) :: String.t()
  defdelegate next_free_slug(account_id, name, owner_name), to: Database

  @doc """
  The `site_devices` row that puts a new Gateway in `site`, for `put_assoc/3`
  on the Gateway's insert. The changeset turns a Site deleted in the meantime
  into an error rather than a raise.
  """
  @spec site_device_changeset(Site.t()) :: Ecto.Changeset.t()
  def site_device_changeset(%Site{} = site) do
    %Portal.SiteDevice{account_id: site.account_id, site_id: site.id}
    |> Ecto.Changeset.change()
    |> Portal.SiteDevice.changeset()
  end

  @doc "The name that prefixes a device slug: the owner's for people, nothing for service accounts."
  @spec owner_name(Portal.Actor.t() | nil) :: String.t() | nil
  def owner_name(%Portal.Actor{type: type, name: name})
      when type in [:account_user, :account_admin_user],
      do: name

  def owner_name(_actor), do: nil

  @doc """
  Inserts a Gateway without a token.

  The Gateway cannot connect until a token is minted for it, which is a
  separate grant: callers that may manage Gateways are not necessarily allowed
  to hand out the credential that lets one join a Site.
  """
  @spec create_gateway(Site.t(), String.t() | nil, Authentication.Subject.t()) ::
          {:ok, Device.t()} | {:error, term()}
  def create_gateway(%Site{} = site, name, %Authentication.Subject{} = subject) do
    Database.insert_gateway(site, name, subject)
  end

  @doc """
  Inserts a Gateway and mints its single-owner token.

  Both writes happen in one transaction. They are separately authorized -
  `Safe.permit/3` lets an `account_user` insert a Device (clients create
  their own row on first connect) but not a DeviceToken - so without the
  transaction a caller who can do the first and not the second gets a 401
  back while a tokenless Gateway stays behind in their account. The same
  applies to any other failure of the token insert, not just an
  authorization one.
  """
  @spec provision_gateway(Site.t(), String.t() | nil, Authentication.Subject.t()) ::
          {:ok, Device.t(), DeviceToken.t(), binary()} | {:error, term()}
  def provision_gateway(%Site{} = site, name, %Authentication.Subject{} = subject) do
    with :ok <- Portal.Devices.RegistrationRateLimit.check(subject.account) do
      do_provision_gateway(site, name, subject)
    end
  end

  defp do_provision_gateway(site, name, subject) do
    Database.transact(fn ->
      with {:ok, gateway} <- Database.insert_gateway(site, name, subject),
           {:ok, token} <- Authentication.create_gateway_token(gateway, subject) do
        {:ok, {gateway, %{token | secret_fragment: nil}, Authentication.encode_fragment!(token)}}
      end
    end)
    |> case do
      {:ok, {gateway, token, encoded_fragment}} -> {:ok, gateway, token, encoded_fragment}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "The Gateway `id` in `site`."
  @spec fetch_gateway(Ecto.UUID.t(), Site.t(), Authentication.Subject.t()) ::
          {:ok, Device.t()} | {:error, :not_found} | {:error, :unauthorized}
  defdelegate fetch_gateway(id, site, subject), to: Database

  @doc "Renames `gateway`, validating only the name so a Gateway that never connected can be renamed too."
  @spec rename_gateway(Device.t(), String.t(), Authentication.Subject.t()) ::
          {:ok, Device.t()} | {:error, Ecto.Changeset.t() | :unauthorized}
  defdelegate rename_gateway(gateway, name, subject), to: Database

  @doc "Mints a new single-owner token for `gateway` and returns it with its encoded secret."
  @spec rotate_gateway_token(Device.t(), Authentication.Subject.t()) ::
          {:ok, DeviceToken.t(), binary()} | {:error, term()}
  def rotate_gateway_token(%Device{} = gateway, %Authentication.Subject{} = subject) do
    with {:ok, token} <- Authentication.rotate_gateway_token(gateway, subject) do
      {:ok, %{token | secret_fragment: nil}, Authentication.encode_fragment!(token)}
    end
  end

  @doc "Deletes the Gateway `id` in `site`, with its single-owner tokens."
  @spec delete_gateway_by_id(Ecto.UUID.t(), Site.t(), Authentication.Subject.t()) ::
          {non_neg_integer(), nil} | {:error, :unauthorized}
  defdelegate delete_gateway_by_id(id, site, subject), to: Database

  @doc "The single-owner tokens of the Gateways in the site `site_id`."
  @spec list_gateway_tokens_for_devices_in_site(Ecto.UUID.t(), Authentication.Subject.t()) ::
          [DeviceToken.t()]
  defdelegate list_gateway_tokens_for_devices_in_site(site_id, subject), to: Database

  @doc "The legacy tokens of the site `site_id`, newest first."
  @spec list_gateway_tokens_for_site(Ecto.UUID.t(), Authentication.Subject.t()) :: [
          DeviceToken.t()
        ]
  defdelegate list_gateway_tokens_for_site(site_id, subject), to: Database

  @doc """
  Takes `device` out of the site it serves, with the authorizations toward it for
  that site's resources.
  """
  @spec remove_from_site(Device.t(), Authentication.Subject.t()) ::
          {:ok, Device.t()} | {:error, term()}
  def remove_from_site(%Device{} = device, %Authentication.Subject{} = subject) do
    Database.transact(fn ->
      with {deleted, _} when is_integer(deleted) <-
             Database.delete_site_authorizations(device, subject),
           {count, _} when is_integer(count) <- Database.delete_site_device(device, subject) do
        {:ok, device}
      end
    end)
  end

  @doc """
  Inserts the device that a connect makes. A connect with a token records the token on the
  device and is refused once the token has enrolled as many devices as its limit. The count
  and the insert run under a lock on the token, so two racing connects cannot both take the
  last place.
  """
  @spec enroll(Ecto.Changeset.t(), Authentication.Subject.t()) ::
          {:ok, Device.t()} | {:error, term()}
  def enroll(%Ecto.Changeset{} = changeset, %Authentication.Subject{} = subject) do
    case enrolling_token_id(subject.credential) do
      nil ->
        Database.insert_device(changeset, subject)

      token_id ->
        Database.transact(fn -> enroll_with_token(changeset, token_id, subject) end)
    end
  end

  @doc """
  Puts the actor who connected each device most recently, from
  `device_actors`, in its `actor` and `actor_id`. A device nobody has
  connected from gets `nil`.
  """
  @spec put_latest_actor([Device.t()], Authentication.Subject.t()) :: [Device.t()]
  def put_latest_actor(devices, %Authentication.Subject{} = subject) when is_list(devices) do
    actors = devices |> Enum.map(& &1.id) |> Database.latest_actors(subject)

    Enum.map(devices, fn device ->
      actor = Map.get(actors, device.id)
      %{device | actor: actor, actor_id: actor && actor.id}
    end)
  end

  defp enrolling_token_id(%Authentication.Credential.ClientToken{id: id}), do: id
  defp enrolling_token_id(%Authentication.Credential.GatewayToken{id: id}), do: id
  defp enrolling_token_id(_credential), do: nil

  defp enroll_with_token(changeset, token_id, subject) do
    with {:ok, limit} <- Database.lock_enrollment_limit(subject.account.id, token_id),
         :ok <- check_enrollment_limit(limit, subject.account.id, token_id) do
      changeset
      |> Ecto.Changeset.put_change(:enrolled_token_id, token_id)
      |> Database.insert_device(subject)
    end
  end

  defp check_enrollment_limit(nil, _account_id, _token_id), do: :ok

  defp check_enrollment_limit(limit, account_id, token_id) do
    if Database.count_enrolled(account_id, token_id) < limit do
      :ok
    else
      {:error, :enrollment_limit_reached}
    end
  end

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe

    def latest_actors([], _subject), do: %{}

    def latest_actors(device_ids, subject) do
      from(da in Portal.DeviceActor, as: :device_actors)
      |> where([device_actors: da], da.device_id in ^device_ids)
      |> join(:inner, [device_actors: da], a in Portal.Actor,
        on: a.account_id == da.account_id and a.id == da.actor_id,
        as: :actor
      )
      |> distinct([device_actors: da], da.device_id)
      |> order_by([device_actors: da], asc: da.device_id, desc: da.last_seen_at)
      |> select([device_actors: da, actor: a], {da.device_id, a})
      |> Safe.scoped(subject)
      |> Safe.all()
      |> case do
        {:error, _} -> %{}
        rows -> Map.new(rows)
      end
    end

    def delete_site_authorizations(device, subject) do
      from(pa in Portal.PolicyAuthorization, as: :policy_authorizations)
      |> join(:inner, [policy_authorizations: pa], r in Portal.Resource,
        on: r.account_id == pa.account_id and r.id == pa.resource_id,
        as: :resources
      )
      |> join(:inner, [resources: r], sd in Portal.SiteDevice,
        on: sd.account_id == r.account_id and sd.site_id == r.site_id,
        as: :site_device
      )
      |> where([policy_authorizations: pa], pa.receiving_device_id == ^device.id)
      |> where([site_device: sd], sd.device_id == ^device.id)
      |> Safe.scoped(subject)
      |> Safe.delete_all()
    end

    def delete_site_device(device, subject) do
      from(sd in Portal.SiteDevice, where: sd.device_id == ^device.id)
      |> Safe.scoped(subject)
      |> Safe.delete_all()
    end

    def fetch_gateway(id, site, subject) do
      result =
        from(d in Device, as: :devices)
        |> where([devices: d], d.id == ^id and d.type == :gateway)
        |> join(:inner, [devices: d], sd in Portal.SiteDevice,
          on: sd.account_id == d.account_id and sd.device_id == d.id,
          as: :site_device
        )
        |> where([site_device: sd], sd.site_id == ^site.id)
        |> Safe.scoped(subject)
        |> Safe.one()

      case result do
        nil -> {:error, :not_found}
        {:error, :unauthorized} -> {:error, :unauthorized}
        gateway -> {:ok, gateway}
      end
    end

    def rename_gateway(gateway, name, subject) do
      # Device.changeset/1 requires firezone_id, which deploy-created
      # gateways don't have until first connect, so validate only the name
      gateway
      |> Ecto.Changeset.cast(%{name: name}, [:name])
      |> Portal.Changeset.trim_change([:name])
      |> Ecto.Changeset.validate_required([:name])
      |> Ecto.Changeset.validate_length(:name, min: 1, max: 255)
      |> Safe.scoped(subject)
      |> Safe.update()
    end

    def delete_gateway_by_id(id, site, subject) do
      from(d in Device, as: :devices)
      |> where([devices: d], d.id == ^id and d.type == :gateway)
      |> join(:inner, [devices: d], sd in Portal.SiteDevice,
        on: sd.account_id == d.account_id and sd.device_id == d.id,
        as: :site_device
      )
      |> where([site_device: sd], sd.site_id == ^site.id)
      |> Safe.scoped(subject)
      |> Safe.delete_all()
    end

    def list_gateway_tokens_for_devices_in_site(site_id, subject) do
      from(t in Portal.DeviceToken, as: :gateway_tokens)
      |> join(:inner, [gateway_tokens: t], d in Device,
        on: d.account_id == t.account_id and d.id == t.device_id,
        as: :devices
      )
      |> where([devices: d], d.type == :gateway)
      |> join(:inner, [devices: d], sd in Portal.SiteDevice,
        on: sd.account_id == d.account_id and sd.device_id == d.id,
        as: :site_device
      )
      |> where([site_device: sd], sd.site_id == ^site_id)
      |> Safe.scoped(subject)
      |> Safe.all()
    end

    def list_gateway_tokens_for_site(site_id, subject) do
      from(t in Portal.DeviceToken, as: :gateway_tokens)
      |> where([gateway_tokens: t], t.site_id == ^site_id)
      |> order_by([gateway_tokens: t], desc: t.inserted_at)
      |> Safe.scoped(subject)
      |> Safe.all()
    end

    # Repo.transact/1 rolls the transaction back when fun returns
    # {:error, _}, which is what makes provision_gateway/3 all-or-nothing.
    def transact(fun), do: Safe.transact(fun)

    # FOR NO KEY UPDATE serializes enrollments with the token without blocking the foreign
    # key checks of devices that reference it.
    def lock_enrollment_limit(account_id, token_id) do
      from(t in DeviceToken,
        where: t.account_id == ^account_id and t.id == ^token_id,
        select: %{enrollment_limit: t.enrollment_limit},
        lock: "FOR NO KEY UPDATE"
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> case do
        nil -> {:error, :invalid_token}
        %{enrollment_limit: limit} -> {:ok, limit}
      end
    end

    def count_enrolled(account_id, token_id) do
      from(d in Device, where: d.account_id == ^account_id and d.enrolled_token_id == ^token_id)
      |> Safe.unscoped()
      |> Safe.aggregate(:count)
    end

    def insert_device(changeset, subject) do
      changeset
      |> Safe.scoped(subject)
      |> Safe.insert()
    end

    # Builds a changeset rather than a bare struct on purpose: Safe.insert/1
    # only applies the schema's own changeset/1 to changesets, not to structs
    # (see its two Scoped clauses). Inserting a struct here would skip
    # Device.changeset/1 entirely and persist names it rejects - blank,
    # whitespace-only, or longer than 255 - instead of returning the 422 the
    # provisioning endpoint documents.
    #
    # Only a nil name gets a generated one. An explicitly supplied blank
    # string is invalid input, not an omitted value, so it is validated and
    # refused rather than silently replaced.
    def insert_gateway(site, name, subject) do
      name = name || Portal.Crypto.random_token(5, encoder: :user_friendly)

      %Device{}
      |> Ecto.Changeset.cast(%{name: name}, [:name])
      |> Ecto.Changeset.put_change(:type, :gateway)
      |> put_free_slug(subject.account.id, nil)
      |> Ecto.Changeset.put_assoc(:site_device, Portal.Devices.site_device_changeset(site))
      |> Safe.scoped(subject)
      |> Safe.insert()
    end

    def put_free_slug(changeset, account_id, owner_name) do
      case Ecto.Changeset.get_field(changeset, :name) do
        nil ->
          changeset

        name ->
          Ecto.Changeset.put_change(
            changeset,
            :slug,
            next_free_slug(account_id, name, owner_name)
          )
      end
    end

    # Two devices inserted at the same time can still race for the slug; callers that
    # must not fail retry on the unique violation.
    def next_free_slug(account_id, name, owner_name) do
      from(
        slug in fragment(
          "SELECT next_free_device_slug(?, ?, ?) AS slug",
          type(^account_id, :binary_id),
          ^name,
          ^owner_name
        ),
        select: %{slug: slug.slug}
      )
      |> Safe.unscoped()
      |> Safe.one()
      |> Map.fetch!(:slug)
    end
  end
end
