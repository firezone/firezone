defmodule PortalAPI.Relay.Protocol do
  @moduledoc """
  The relay protocol, on any transport. The socket's `stamp_secret` and
  `turn_account_validation` are set before `start/1`.
  """
  import PortalAPI.Protocol.Socket, only: [assign: 2, assign: 3, push: 3]
  alias Portal.{Accounts.Limits, Changes.Change, PG, Presence, PubSub}
  alias PortalAPI.Protocol.Session
  alias __MODULE__.Database
  require OpenTelemetry.Tracer
  require Logger

  @check_token_every :timer.minutes(1)

  @doc "Starts the session of a relay that has just connected."
  def start(socket) do
    OpenTelemetry.Ctx.attach(socket.assigns.opentelemetry_ctx)
    OpenTelemetry.Tracer.set_current_span(socket.assigns.opentelemetry_span_ctx)

    OpenTelemetry.Tracer.with_span "relay.join" do
      opentelemetry_ctx = OpenTelemetry.Ctx.get_current()
      opentelemetry_span_ctx = OpenTelemetry.Tracer.current_span_ctx()

      send(
        self(),
        {:after_join, socket.assigns.stamp_secret, socket.assigns.turn_account_validation,
         {opentelemetry_ctx, opentelemetry_span_ctx}}
      )

      assign(socket,
        opentelemetry_ctx: opentelemetry_ctx,
        opentelemetry_span_ctx: opentelemetry_span_ctx
      )
    end
  end

  # On an abnormal exit of a Phoenix channel, drain the whole WebSocket instead of just
  # letting the channel die. connlib ignores `phx_error` and would keep the transport alive,
  # re-joining reactively while presence stays dead. Draining forces a full reconnect that
  # re-runs the join and re-establishes presence. Graceful stops already send `phx_close`.
  def terminate(reason, socket) do
    if abnormal_exit?(reason) do
      PortalAPI.Protocol.Socket.close(socket)
    end

    :ok
  end

  def handle_info(
        {:after_join, stamp_secret, turn_account_validation,
         {opentelemetry_ctx, opentelemetry_span_ctx}},
        socket
      ) do
    OpenTelemetry.Ctx.attach(opentelemetry_ctx)
    OpenTelemetry.Tracer.set_current_span(opentelemetry_span_ctx)

    OpenTelemetry.Tracer.with_span "relay.after_join" do
      if token_exists?(socket) do
        schedule_token_check()
        socket |> connect(stamp_secret, turn_account_validation) |> register()
      else
        Session.close_transport(socket)
      end
    end
  end

  def handle_info(:check_token, socket) do
    if token_exists?(socket) do
      schedule_token_check()
      {:noreply, socket}
    else
      Session.close_transport(socket)
    end
  end

  def handle_info(%Change{lsn: lsn} = change, socket) do
    last_lsn = socket.assigns[:last_lsn] || 0

    if lsn > last_lsn do
      case change do
        %Change{op: :insert, struct: %Portal.Account{} = account} ->
          push(socket, "account_added", account_payload(account))

        %Change{op: :update, struct: %Portal.Account{} = account} ->
          push(socket, "account_added", account_payload(account))

        %Change{op: :delete, old_struct: %Portal.Account{id: id}} ->
          push(socket, "account_removed", %{account_id: id})

        _ ->
          :ok
      end

      {:noreply, assign(socket, :last_lsn, lsn)}
    else
      # CDC changes can be replayed after a reconnect. The Relay cache is
      # idempotent, but avoiding stale creates after a newer removal keeps the
      # Portal and Relay convergent.
      {:noreply, socket}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, socket) do
    if pid == socket.assigns[:pg_scope_pid] do
      register(socket)
    else
      {:noreply, socket}
    end
  end

  def handle_info(:register, socket) do
    register(socket)
  end

  def handle_info({:candidate_ips, account_id, ips}, socket) do
    push(socket, "candidate_ips", %{account_id: account_id, ips: ips})
    {:noreply, socket}
  end

  # Catch-all for unknown messages
  def handle_in(message, payload, socket) do
    Logger.error("Unknown relay message", message: message, payload: payload)

    {:reply, {:error, %{reason: :unknown_message}}, socket}
  end

  defp connect(socket, stamp_secret, turn_account_validation) do
    relay = socket.assigns.relay

    # Generate the relay ID from the stamp_secret and connect
    relay = %{
      relay
      | id: Portal.Relay.generate_id(stamp_secret),
        stamp_secret: stamp_secret,
        turn_account_validation: turn_account_validation
    }

    # Old Relay binaries ignore unknown fields on `init`, but fail their
    # Portal connection on unknown events. Account updates therefore remain
    # capability-gated, while the initial snapshot uses the existing event.
    # For the same reason, account limit changes reuse `account_added`.
    init_payload =
      if turn_account_validation do
        :ok = PubSub.Changes.subscribe_to_accounts()
        accounts = Database.all_enabled_accounts()

        %{
          account_ids: Enum.map(accounts, fn {id, _limits} -> id end),
          throughput_limits_bps: throughput_limits_bps(accounts),
          allocation_limits: allocation_limits(accounts)
        }
      else
        %{}
      end

    push(socket, "init", init_payload)
    :ok = Presence.Relays.connect(relay)

    assign(socket, :relay, relay)
  end

  # Registers under the relay ID so channels can address this relay through `Portal.PG`.
  # Memberships die with the PG scope, so a scope crash re-registers.
  defp register(socket) do
    current_pid = socket.assigns[:pg_scope_pid]

    case PG.scope_pid() do
      nil ->
        Logger.error("Portal.PG scope is not running, retrying registration shortly")
        Process.send_after(self(), :register, 50)
        {:noreply, socket}

      ^current_pid ->
        {:noreply, socket}

      new_pid ->
        Process.monitor(new_pid)
        :ok = PG.join(socket.assigns.relay.id)
        {:noreply, assign(socket, :pg_scope_pid, new_pid)}
    end
  end

  defp token_exists?(socket) do
    Database.relay_token_exists?(socket.assigns.token_id)
  rescue
    error in DBConnection.ConnectionError ->
      Logger.warning("Could not check the relay token", error: error)
      true
  end

  defp schedule_token_check do
    Process.send_after(self(), :check_token, @check_token_every)
  end

  # Unlimited accounts are omitted to keep the snapshot small.
  defp throughput_limits_bps(accounts) do
    for {id, limits} <- accounts,
        mbps = limits && limits.relay_throughput_mbps,
        bps = mbps_to_bps(mbps),
        not is_nil(bps),
        into: %{} do
      {id, bps}
    end
  end

  defp allocation_limits(accounts) do
    for {id, limits} <- accounts,
        limit = Limits.relay_allocation_limit(limits),
        not is_nil(limit),
        into: %{} do
      {id, limit}
    end
  end

  defp account_payload(%Portal.Account{id: id, limits: limits}) do
    mbps = if limits, do: limits.relay_throughput_mbps

    %{
      account_id: id,
      throughput_limit_bps: mbps_to_bps(mbps),
      allocation_limit: Limits.relay_allocation_limit(limits)
    }
  end

  defp mbps_to_bps(mbps) when is_integer(mbps) and mbps > 0, do: mbps * 1_000_000
  defp mbps_to_bps(_mbps), do: nil

  defp abnormal_exit?(:normal), do: false
  defp abnormal_exit?(:shutdown), do: false
  defp abnormal_exit?({:shutdown, _reason}), do: false
  defp abnormal_exit?(_reason), do: true

  defmodule Database do
    import Ecto.Query
    alias Portal.Safe

    def all_enabled_accounts do
      from(account in Portal.Account,
        where: account.is_disabled == false,
        select: {account.id, account.limits}
      )
      |> Safe.unscoped()
      |> Safe.all()
    end

    def relay_token_exists?(id) do
      from(token in Portal.RelayToken, where: token.id == ^id)
      |> Safe.unscoped()
      |> Safe.exists?()
    end
  end
end
