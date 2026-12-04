defmodule Portal.Changes.Consumer do
  @moduledoc """
  Dispatches decoded changes from the changes publication to their
  `Portal.Changes.Hooks` modules.

  Hooks are side effects (broadcasts, cache updates) that cannot commit
  atomically with any progress marker, so delivery is at-least-once: a crash
  before the slot advances replays the batch and duplicates the hook calls.
  Hook implementations must tolerate duplicates.

  Logical decoding emits transactions in commit order, but a change's own WAL
  LSN is assigned when the row is written, so a transaction that wrote first
  and committed last delivers lower LSNs after higher ones. Hooks therefore
  receive a position that combines the transaction's commit LSN with the
  change's own LSN, which only grows in delivery order.
  """
  @behaviour Portal.Replication.SlotPoller

  import Bitwise
  require Logger

  alias Portal.Changes.Hooks
  alias Portal.SchemaHelpers

  @tables_to_hooks %{
    "accounts" => Hooks.Accounts,
    "account_slugs" => Hooks.AccountSlugs,
    "metrics_rules" => Hooks.MetricsRules,
    "actors" => Hooks.Actors,
    "groups" => Hooks.Groups,
    "memberships" => Hooks.Memberships,
    "devices" => Hooks.Devices,
    "external_identities" => Hooks.ExternalIdentities,
    "policy_authorizations" => Hooks.PolicyAuthorizations,
    "device_tokens" => Hooks.DeviceTokens,
    "sites" => Hooks.Sites,
    "site_devices" => Hooks.SiteDevices,
    "policies" => Hooks.Policies,
    "resources" => Hooks.Resources,
    "portal_sessions" => Hooks.PortalSessions,
    "google_auth_providers" => Hooks.AuthProviders,
    "github_auth_providers" => Hooks.AuthProviders,
    "okta_auth_providers" => Hooks.AuthProviders,
    "entra_auth_providers" => Hooks.AuthProviders,
    "oidc_auth_providers" => Hooks.AuthProviders,
    "email_otp_auth_providers" => Hooks.AuthProviders,
    "userpass_auth_providers" => Hooks.AuthProviders,
    "trust_anchor_certificates" => Hooks.TrustAnchorCertificates,
    "entra_directories" => Hooks.Directories,
    "okta_directories" => Hooks.Directories,
    "google_directories" => Hooks.Directories,
    "relay_tokens" => Hooks.RelayTokens,
    "intune_posture_providers" => Hooks.IntunePostureProviders,
    "iru_posture_providers" => Hooks.IruPostureProviders,
    "defender_posture_providers" => Hooks.DefenderPostureProviders,
    "santa_posture_providers" => Hooks.SantaPostureProviders,
    "sentinelone_posture_providers" => Hooks.SentinelOnePostureProviders,
    "sophos_posture_providers" => Hooks.SophosPostureProviders,
    "intune_devices" => Hooks.IntuneDevices,
    "iru_devices" => Hooks.IruDevices,
    "defender_devices" => Hooks.DefenderDevices,
    "santa_devices" => Hooks.SantaDevices,
    "sentinelone_devices" => Hooks.SentinelOneDevices,
    "sophos_devices" => Hooks.SophosDevices
  }

  @impl true
  def init_state(_config), do: %{commit_lsn: 0}

  @impl true
  def on_begin(state, %{final_lsn: {xlog_file, xlog_offset}}) do
    %{state | commit_lsn: (xlog_file <<< 32) + xlog_offset}
  end

  @impl true
  def on_logical_message(state, _msg), do: state

  # The migration that removed X.509 authentication deleted these rows, one per account.
  @impl true
  def on_write(state, _lsn, :delete, "x509_auth_providers", _old_data, _data), do: state

  def on_write(state, lsn, op, table, old_data, data) do
    hook = Map.get(@tables_to_hooks, table)
    position = (state.commit_lsn <<< 64) + lsn

    if hook do
      dispatch(hook, position, op, table, old_data, data)
    else
      log_warning(op, table)
    end

    state
  end

  @impl true
  def flush(state), do: state

  # A row that does not cast is skipped: hooks never act on a partial struct.
  defp dispatch(hook, position, op, table, old_data, data) do
    case op do
      :insert -> :ok = hook.on_insert(position, data)
      :update -> :ok = hook.on_update(position, old_data, data)
      :delete -> :ok = hook.on_delete(position, old_data)
    end
  rescue
    error in SchemaHelpers.CastError ->
      Logger.error("Skipping #{op} on table #{table}: #{Exception.message(error)}", position: position)
  end

  defp log_warning(op, table) do
    Logger.warning(
      "No hook defined for #{op} on table #{table}. Please implement Portal.Changes.Hooks for this table."
    )
  end
end
