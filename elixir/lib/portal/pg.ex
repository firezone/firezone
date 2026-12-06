defmodule Portal.PG do
  @moduledoc """
  Targeted message delivery to processes across the cluster using named `:pg` process groups.

  Each process registers under its own ID. Messages are delivered directly to the registered
  process, avoiding the broadcast-to-all-nodes overhead of PubSub.

  Uses a named `:pg` scope isolated from the default scope used by replication, so an OTP bug
  in `pg.leave_remote/3` that can crash the pg GenServer does not affect the rest of the system.
  Channel processes monitor this scope and re-register if it crashes.
  """

  @doc """
  Registers the calling process under `key` with upsert semantics.

  Any existing process registered under `key` is sent `:disconnect` before the calling
  process joins, ensuring only one process per key is ever registered (e.g. on reconnection).
  """
  def register(key) do
    self = self()
    scope = scope()

    :pg.get_members(scope, key)
    |> Enum.each(fn pid -> if pid != self, do: send(pid, :disconnect) end)

    :pg.join(scope, key, self)
  end

  @doc """
  Joins the calling process to the group under `key` without disconnecting existing members.

  Use this for keys where multiple processes can legitimately coexist
  (e.g. a credential shared by many clients).
  """
  def join(key) do
    :pg.join(scope(), key, self())
  end

  @doc """
  Returns the pids registered under `key`.
  """
  def members(key) do
    :pg.get_members(scope(), key)
  end

  @doc """
  Monitors the group under `key`.

  Returns `{ref, members}` with the current members; the caller then receives
  `{ref, :join | :leave, key, pids}` messages as membership changes. Monitors
  do not survive a scope crash — re-monitor after re-registering.
  """
  def monitor(key) do
    :pg.monitor(scope(), key)
  end

  @doc """
  Delivers `message` to all processes registered under `key`.

  Returns `:ok` if at least one process is registered, `{:error, :not_found}` otherwise.
  """
  def deliver(key, message) do
    case :pg.get_members(scope(), key) do
      [] ->
        {:error, :not_found}

      pids ->
        Enum.each(pids, &send(&1, message))
        :ok
    end
  end

  @doc """
  The group of the sessions that connected with a device certificate, so a
  revocation reaches them whatever the device row records.
  """
  def certificate_key(account_id, issuer, serial), do: {:certificate, account_id, issuer, serial}

  @doc """
  The group of one user's connections to one device, so a new connection can
  tell its own user's earlier connections from another user's.
  """
  def device_actor_key(device_id, actor_id), do: {:device_actor, device_id, actor_id}

  @doc """
  Returns the pids connected to `device_id` for a user other than `actor_id`.
  """
  def other_actor_members(device_id, actor_id) do
    members(device_id) -- members(device_actor_key(device_id, actor_id))
  end

  @doc """
  The group of a device's connections that stop when a newer connection replaces them.
  """
  def replaceable_key(device_id), do: {:replaceable, device_id}

  @doc """
  Returns the pids connected to `device_id` that a newer connection cannot replace.
  """
  def irreplaceable_members(device_id) do
    members(device_id) -- members(replaceable_key(device_id))
  end

  @doc """
  Returns the pid of the pg scope process, or nil if not running.

  Channel processes should monitor this pid and re-register if it crashes,
  since the scope losing its state means all group memberships are lost.
  """
  def scope_pid, do: Process.whereis(scope())

  defp scope, do: Portal.Config.get_env(:portal, :pg_scope, __MODULE__)
end
