defmodule PortalAPI.Schemas.IntuneDevice do
  alias OpenApiSpex.Schema

  defmodule Schema do
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @not_null [:account_id, :posture_provider_id, :intune_id, :synced_at]

    # Property types come from the Ecto schema; the field list is explicit so a
    # newly synced column is published only once it is added here.
    @fields [
      :account_id,
      :intune_id,
      :posture_provider_id,
      :device_name,
      :managed_device_name,
      :serial_number,
      :entra_device_id,
      :enrollment_profile_name,
      :device_category_display_name,
      :user_id,
      :user_principal_name,
      :user_display_name,
      :email_address,
      :operating_system,
      :os_version,
      :model,
      :manufacturer,
      :imei,
      :meid,
      :iccid,
      :udid,
      :phone_number,
      :subscriber_carrier,
      :wifi_mac_address,
      :ethernet_mac_address,
      :android_security_patch_level,
      :total_storage_space_bytes,
      :free_storage_space_bytes,
      :physical_memory_bytes,
      :compliance_state,
      :management_state,
      :management_agent,
      :managed_device_owner_type,
      :device_enrollment_type,
      :device_registration_state,
      :partner_reported_threat_state,
      :jail_broken,
      :is_encrypted,
      :is_supervised,
      :entra_registered,
      :require_user_enrollment_approval,
      :notes,
      :eas_activated,
      :eas_device_id,
      :eas_activated_at,
      :exchange_access_state,
      :exchange_access_state_reason,
      :exchange_last_successful_sync_at,
      :config_manager_inventory,
      :config_manager_modern_apps,
      :config_manager_resource_access,
      :config_manager_device_configuration,
      :config_manager_compliance_policy,
      :config_manager_windows_update_for_business,
      :attestation_status,
      :attestation_content_version,
      :attestation_issued_at,
      :attestation_identity_key,
      :attestation_reset_count,
      :attestation_restart_count,
      :attestation_data_execution_policy_enabled,
      :attestation_bit_locker_enabled,
      :attestation_boot_manager_version,
      :attestation_code_integrity_check_version,
      :attestation_secure_boot,
      :attestation_boot_debugging,
      :attestation_operating_system_kernel_debugging,
      :attestation_code_integrity,
      :attestation_test_signing,
      :attestation_safe_mode,
      :attestation_windows_pe,
      :attestation_early_launch_anti_malware_driver_protection,
      :attestation_virtual_secure_mode,
      :attestation_pcr_hash_algorithm,
      :attestation_boot_app_security_version,
      :attestation_boot_manager_security_version,
      :attestation_tpm_version,
      :attestation_pcr0,
      :attestation_secure_boot_config_policy_fingerprint,
      :attestation_code_integrity_policy,
      :attestation_boot_revision_list_info,
      :attestation_operating_system_rev_list_info,
      :attestation_health_status_mismatch_info,
      :attestation_supported,
      :enrolled_at,
      :last_sync_at,
      :compliance_grace_period_expiration_at,
      :management_certificate_expires_at,
      :synced_at,
      :inserted_at,
      :updated_at
    ]

    @properties Map.new(@fields, fn field ->
                  nullable = field not in @not_null

                  schema =
                    case Portal.Intune.Device.__schema__(:type, field) do
                      :binary_id ->
                        %Schema{type: :string, format: :uuid, nullable: nullable}

                      :string ->
                        %Schema{type: :string, nullable: nullable}

                      :boolean ->
                        %Schema{type: :boolean, nullable: nullable}

                      :integer ->
                        %Schema{type: :integer, nullable: nullable}

                      :date ->
                        %Schema{type: :string, format: :date, nullable: nullable}

                      :utc_datetime_usec ->
                        %Schema{type: :string, format: :"date-time", nullable: nullable}

                      :map ->
                        %Schema{type: :object, additionalProperties: true, nullable: nullable}

                      {:array, :map} ->
                        %Schema{type: :array, items: %Schema{type: :object}, nullable: nullable}
                    end

                  {field, schema}
                end)

    # Left off the API and out of the posture grammar:
    # - device_action_results: outcomes of remote actions Intune ran, not device state
    # - attestation_content_namespace_url: the report schema namespace, a constant
    # - attestation_last_update_date_time: Graph sends it as an opaque string;
    #   attestation_issued_at is the parsed evaluation time freshness checks use
    @derive {PortalAPI.JSON.Encoder,
             for: Portal.Intune.Device,
             internal:
               ~w[device_action_results attestation_content_namespace_url attestation_last_update_date_time]a}
    OpenApiSpex.schema(%{
      title: "IntuneDevice",
      description: "Device synced from Microsoft Intune",
      type: :object,
      properties: @properties,
      required: @fields
    })
  end

  defmodule Response do
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "IntuneDeviceResponse",
      type: :object,
      properties: %{data: PortalAPI.Schemas.IntuneDevice.Schema}
    })
  end

  defmodule ListResponse do
    require OpenApiSpex
    alias OpenApiSpex.Schema
    alias PortalAPI.Schemas.PaginationMetadata

    OpenApiSpex.schema(%{
      title: "IntuneDeviceListResponse",
      type: :object,
      properties: %{
        data: %Schema{type: :array, items: PortalAPI.Schemas.IntuneDevice.Schema},
        metadata: PaginationMetadata
      }
    })
  end
end
