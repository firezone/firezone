defmodule PortalAPI.Schemas.Client do
  alias OpenApiSpex.Schema

  defmodule GetSchema do
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @derive {PortalAPI.JSON.Encoder,
             for: Portal.Device,
             internal: [
               :account_id,
               :key_hash,
               :enrolled_token_id,
               :auto_upgrade_enabled,
               :actor,
               :attested?,
               :attested_until,
               :certificate_until,
               :trust_anchor_ids,
               :posture,
               :token_id,
               :firezone_id_merged?,
               :gateway_token_rotated_at,
               :inserted_at,
               :last_attested_cert_issuer,
               :online?,
               :proto_range,
               :provisioned_token,
               :type
             ]}
    OpenApiSpex.schema(%{
      title: "Client",
      description: "Client",
      type: :object,
      properties: %{
        id: %Schema{
          example: "42a7f82f-831a-4a9d-8f17-c66c2bb6e205",
          type: :string,
          format: :uuid,
          description: "Client ID"
        },
        firezone_id: %Schema{
          example: "b5bb9d8014a0f9b1d61e21e796d78dccdf1352f23cd32812f4850b878ae4944c",
          type: :string,
          nullable: true,
          description:
            "Identifier the Client reports for itself. Null for a Client whose identity " <>
              "comes from an MDM-issued certificate, since a self-reported value could " <>
              "otherwise be used to claim another Client's record."
        },
        actor_id: %Schema{
          example: "6ecc106b-75c1-48a5-846c-14782180c1ff",
          type: :string,
          format: :uuid,
          description:
            "ID of the Actor who connected from this Client most recently. " <>
              "`00000000-0000-0000-0000-000000000000` when none of its Actors remain."
        },
        name: %Schema{
          example: "John's Macbook Air",
          type: :string,
          description: "Client Name"
        },
        slug: %Schema{
          example: "johns-macbook-air",
          type: :string,
          nullable: true,
          description:
            "DNS label the Client is reached at under `firezone.network`, unique within " <>
              "the Account. Null until the Client connects once."
        },
        ipv4: %Schema{
          example: "100.64.0.1",
          type: :string,
          description: "Tunnel IPv4 Address of Client"
        },
        ipv6: %Schema{
          example: "fd00:2021:1111::1",
          type: :string,
          description: "Tunnel IPv6 Address of Client"
        },
        online: %Schema{
          example: true,
          type: :boolean,
          description: "Online status of Client"
        },
        device_serial: %Schema{
          example: "GCCFX0DBQ6L5",
          type: :string,
          nullable: true,
          description: "Device manufacturer serial number (unavailable for mobile devices)"
        },
        device_uuid: %Schema{
          example: "7A461FF9-0BE2-64A9-A418-539D9A21827B",
          type: :string,
          nullable: true,
          description: "Device manufacturer UUID (unavailable for mobile devices)"
        },
        identifier_for_vendor: %Schema{
          example: nil,
          type: :string,
          nullable: true,
          description: "App installation ID (iOS only)"
        },
        firebase_installation_id: %Schema{
          example: nil,
          type: :string,
          nullable: true,
          description: "Firebase installation ID (Android only)"
        },
        hostname: %Schema{
          example: "johns-macbook.example.com",
          type: :string,
          nullable: true,
          description: "Client hostname"
        },
        last_attested_device_serial: %Schema{
          example: "GCCFX0DBQ6L5",
          type: :string,
          nullable: true,
          readOnly: true,
          description: "Device serial number attested by an MDM-provisioned client certificate"
        },
        last_attested_device_uuid: %Schema{
          example: "7A461FF9-0BE2-64A9-A418-539D9A21827B",
          type: :string,
          nullable: true,
          readOnly: true,
          description: "Device UUID attested by an MDM-provisioned client certificate"
        },
        last_attested_mdm_device_id: %Schema{
          example: "5f2e7b7a-9d54-4bd2-9d4f-8f6c2a01f9d3",
          type: :string,
          nullable: true,
          readOnly: true,
          description: "MDM device ID attested by an MDM-provisioned client certificate"
        },
        last_attested_cert_serial: %Schema{
          example: "4A:2F:00:8C:11:03:9E:5B",
          type: :string,
          nullable: true,
          readOnly: true,
          description: "Serial number of the client certificate used for device verification"
        },
        last_attested_cert_fingerprint: %Schema{
          example: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
          type: :string,
          nullable: true,
          readOnly: true,
          description:
            "SHA-256 fingerprint of the client certificate used for device verification"
        },
        last_attested_at: %Schema{
          example: "2025-01-01T00:00:00Z",
          type: :string,
          format: :"date-time",
          nullable: true,
          readOnly: true,
          description:
            "When the device last proved possession of an MDM-provisioned client certificate"
        },
        verified_at: %Schema{
          example: "2025-01-01T00:00:00Z",
          type: :string,
          format: :"date-time",
          nullable: true,
          description: "Client verification timestamp"
        },
        public_key: %Schema{
          example: "WdKAyoA45xJllRUYnFhI5+Y4EjSTs50MzYYHfrIhVAc=",
          type: :string,
          nullable: true,
          description: "WireGuard public key from the latest session"
        },
        last_seen_at: %Schema{
          example: "2025-01-01T00:00:00Z",
          type: :string,
          format: :"date-time",
          nullable: true,
          description:
            "When the latest connection started. It is not updated while the Client stays " <>
              "connected, so check `online` too. Every Client has connected at least once, " <>
              "when it was created. Null when the Client has not connected since this field " <>
              "started to be recorded in February 2026."
        },
        last_seen_version: %Schema{
          example: "1.5.0",
          type: :string,
          nullable: true,
          description: "Client version from the latest session"
        },
        last_seen_user_agent: %Schema{
          example: "macOS/14.0 apple-client/1.5.0",
          type: :string,
          nullable: true,
          description: "User agent from the latest session"
        },
        last_seen_remote_ip: %Schema{
          example: "203.0.113.10",
          type: :string,
          nullable: true,
          description: "Remote IP from the latest session"
        },
        last_seen_remote_ip_location_region: %Schema{
          example: "US",
          type: :string,
          nullable: true,
          description: "Remote IP region from the latest session"
        },
        last_seen_remote_ip_location_city: %Schema{
          example: "New York",
          type: :string,
          nullable: true,
          description: "Remote IP city from the latest session"
        },
        last_seen_remote_ip_location_lat: %Schema{
          example: 40.7128,
          type: :number,
          nullable: true,
          description: "Remote IP latitude from the latest session"
        },
        last_seen_remote_ip_location_lon: %Schema{
          example: -74.006,
          type: :number,
          nullable: true,
          description: "Remote IP longitude from the latest session"
        },
        created_at: %Schema{
          example: "2025-01-01T00:00:00Z",
          type: :string,
          format: :"date-time",
          description: "Client creation timestamp"
        },
        updated_at: %Schema{
          example: "2025-01-01T00:00:00Z",
          type: :string,
          format: :"date-time",
          description: "Client update timestamp"
        }
      },
      required: [
        :actor_id,
        :created_at,
        :device_serial,
        :device_uuid,
        :firebase_installation_id,
        :firezone_id,
        :hostname,
        :id,
        :identifier_for_vendor,
        :slug,
        :ipv4,
        :ipv6,
        :last_attested_at,
        :last_attested_cert_fingerprint,
        :last_attested_cert_serial,
        :last_attested_device_serial,
        :last_attested_device_uuid,
        :last_attested_mdm_device_id,
        :last_seen_at,
        :last_seen_remote_ip,
        :last_seen_remote_ip_location_city,
        :last_seen_remote_ip_location_lat,
        :last_seen_remote_ip_location_lon,
        :last_seen_remote_ip_location_region,
        :last_seen_user_agent,
        :last_seen_version,
        :name,
        :online,
        :public_key,
        :updated_at,
        :verified_at
      ]
    })

    def map(%Portal.Device{} = device, _map) do
      %{online: device.online?, created_at: device.inserted_at}
    end
  end

  defmodule PutSchema do
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "ClientPut",
      description: "Put schema for updating a single Client",
      type: :object,
      properties: %{
        name: %Schema{
          example: "John's Macbook Air",
          type: :string,
          description: "Client Name"
        },
        slug: %Schema{
          example: "johns-macbook-air",
          type: :string,
          description:
            "DNS label the Client is reached at under `firezone.network`, unique within " <>
              "the Account. One to 63 lowercase letters, digits or hyphens, starting and " <>
              "ending with a letter or digit. Left as it is when omitted."
        }
      },
      required: [:name]
    })
  end

  defmodule Request do
    require OpenApiSpex
    alias OpenApiSpex.Schema
    alias PortalAPI.Schemas.Client

    OpenApiSpex.schema(%{
      title: "ClientPutRequest",
      description: "PUT body for updating a Client",
      type: :object,
      properties: %{
        client: Client.PutSchema
      },
      required: [:client]
    })
  end

  defmodule Response do
    require OpenApiSpex
    alias OpenApiSpex.Schema
    alias PortalAPI.Schemas.Client

    OpenApiSpex.schema(%{
      title: "ClientResponse",
      description: "Response schema for single Client",
      type: :object,
      properties: %{
        data: Client.GetSchema
      }
    })
  end

  defmodule ListResponse do
    require OpenApiSpex
    alias OpenApiSpex.Schema
    alias PortalAPI.Schemas.Client
    alias PortalAPI.Schemas.PaginationMetadata

    OpenApiSpex.schema(%{
      title: "ClientsResponse",
      description: "Response schema for multiple Clients",
      type: :object,
      properties: %{
        data: %Schema{description: "Clients details", type: :array, items: Client.GetSchema},
        metadata: PaginationMetadata
      }
    })
  end
end
