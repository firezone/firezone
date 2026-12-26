defmodule Portal.Telemetry do
  use Supervisor
  import Telemetry.Metrics
  require Logger

  # Values of the `tab` param that LiveView and LiveComponent events may be tagged
  # with. The param comes from the client, so only known tabs are recorded and
  # anything else becomes "other", keeping the metric's attribute values bounded.
  # Add a tab here when adding one to the UI, or it is counted as "other".
  @event_tabs ~w[
    authorizations certificates cli client_sessions console curl custom-instructions
    debian debian-instructions devices docker docker-instructions gateways groups
    identities json linux macos members overview portal portal_sessions posture
    resources revocation simple systemd systemd-instructions terraform
    terraform-instructions tokens ui windows
  ]

  @socket_counts :portal_socket_counts
  @socket_key :portal_socket_key

  @gauges :portal_gauges
  # Checks run at least once a minute, and some run on one node at a time. A node that
  # stopped running a check must not keep reporting its last result.
  @gauge_max_age_ms :timer.minutes(3)

  @metric_groups %{
    http: %{
      handler_id: "portal-http-metrics",
      events: [
        [:phoenix, :router_dispatch, :stop],
        [:phoenix, :endpoint, :start],
        [:phoenix, :endpoint, :stop],
        [:bandit, :request, :exception]
      ]
    },
    db: %{
      handler_id: "portal-db-metrics",
      events: [
        [:portal, :repo, :query],
        [:portal, :repo, :web, :query],
        [:portal, :repo, :api, :query],
        [:portal, :repo, :job, :query],
        [:portal, :repo, :poller, :query]
      ]
    },
    jobs: %{
      handler_id: "portal-job-metrics",
      events: [
        [:oban, :job, :stop],
        [:oban, :job, :exception]
      ]
    },
    change_processing: %{
      handler_id: "portal-change-processing-metrics",
      events: [
        [:portal, :change_processing, :writes_skipped]
      ]
    },
    batch_writes: %{
      handler_id: "portal-batch-write-metrics",
      events: [
        [:portal, :batch_writes, :failed]
      ]
    },
    liveview_lifecycle: %{
      handler_id: "portal-liveview-lifecycle-metrics",
      events: [
        [:phoenix, :live_view, :mount, :stop],
        [:phoenix, :live_view, :handle_params, :stop]
      ]
    },
    liveview_events: %{
      handler_id: "portal-liveview-event-metrics",
      events: [
        [:phoenix, :live_view, :handle_event, :stop],
        [:phoenix, :live_component, :handle_event, :stop]
      ]
    },
    sockets: %{
      handler_id: "portal-socket-metrics",
      events: [
        [:bandit, :request, :stop],
        [:bandit, :websocket, :stop]
      ]
    },
    channels: %{
      handler_id: "portal-channel-metrics",
      events: [
        [:phoenix, :channel_joined],
        [:phoenix, :channel_handled_in]
      ]
    },
    authorizations: %{
      handler_id: "portal-authorization-metrics",
      events: [
        [:portal, :authorization, :granted]
      ]
    },
    ice_candidates: %{
      handler_id: "portal-ice-candidate-metrics",
      events: [
        [:portal, :ice_candidates, :received],
        [:portal, :ice_candidates, :dropped]
      ]
    },
    flow_logs: %{
      handler_id: "portal-flow-log-metrics",
      events: [
        [:portal, :flow_logs, :upload_denied],
        [:portal, :flow_logs, :upload_unauthorized]
      ]
    },
    getting_started: %{
      handler_id: "portal-getting-started-metrics",
      events: [
        [:portal, :getting_started, :auto_opened]
      ]
    }
  }

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    config = Portal.Config.fetch_env!(:portal, __MODULE__)

    :ets.new(@socket_counts, [:named_table, :public, :set, write_concurrency: true])
    :ets.new(@gauges, [:named_table, :public, :set, write_concurrency: true])

    Enum.each(@metric_groups, fn {_group, %{handler_id: id}} -> :telemetry.detach(id) end)

    children =
      if Keyword.get(config, :enabled, true) do
        register_otel_instruments()
        Enum.each(Map.keys(@metric_groups), &enable_metrics/1)
        build_children(config)
      else
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp build_children(config) do
    [
      {:telemetry_poller, measurements: periodic_measurements(), period: 10_000}
    ] ++
      reporter_child(config) ++
      dev_aggregator_child(config)
  end

  defp reporter_child(config) do
    case Keyword.get(config, :metrics_reporter) do
      nil -> []
      reporter -> [{reporter, metrics: metrics()}]
    end
  end

  defp dev_aggregator_child(config) do
    if Keyword.get(config, :metrics_debug) do
      [Portal.Telemetry.DevAggregator]
    else
      []
    end
  end

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      # Database Metrics
      distribution("portal.repo.query.total_time", unit: {:native, :millisecond}),
      summary("portal.repo.query.decode_time", unit: {:native, :millisecond}),
      summary("portal.repo.query.query_time", tags: [:query], unit: {:native, :millisecond}),
      summary("portal.repo.query.queue_time", unit: {:native, :millisecond}),
      summary("portal.repo.query.idle_time", unit: {:native, :millisecond}),

      # Phoenix Metrics
      counter("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        description: "HTTP request count by route"
      ),
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_join.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Basic VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io"),

      # Enhanced BEAM Health Metrics
      last_value("vm.process_count.total"),
      last_value("vm.process_count.limit"),
      last_value("vm.process_count.utilization_percent"),
      last_value("vm.atom_count.count"),
      last_value("vm.atom_count.limit"),
      last_value("vm.atom_count.utilization_percent"),
      last_value("vm.port_count.count"),
      last_value("vm.port_count.limit"),
      last_value("vm.port_count.utilization_percent"),
      last_value("vm.ets.count"),

      # Detailed Memory Breakdown
      last_value("vm.memory.detailed.processes", unit: {:byte, :kilobyte}),
      last_value("vm.memory.detailed.system", unit: {:byte, :kilobyte}),
      last_value("vm.memory.detailed.atom", unit: {:byte, :kilobyte}),
      last_value("vm.memory.detailed.binary", unit: {:byte, :kilobyte}),
      last_value("vm.memory.detailed.code", unit: {:byte, :kilobyte}),
      last_value("vm.memory.detailed.ets", unit: {:byte, :kilobyte}),

      # Garbage Collection Metrics
      summary("vm.gc.collections_count"),
      summary("vm.gc.words_reclaimed"),

      # Scheduler/Run Queue Metrics
      last_value("vm.scheduler_utilization.total_run_queue"),
      last_value("vm.scheduler_utilization.max_run_queue"),
      last_value("vm.scheduler_utilization.avg_run_queue"),
      last_value("vm.scheduler_utilization.scheduler_count"),

      # Application metrics
      last_value("portal.relays.online_relays_count"),
      last_value("portal.cluster.discovered_nodes_count"),

      ## Directory Syncs
      summary("portal.directory_sync.data_fetch_total_time",
        tags: [:account_id, :provider_id, :provider_adapter]
      ),
      summary("portal.directory_sync.db_operations_total_time",
        tags: [:account_id, :provider_id, :provider_adapter]
      ),
      distribution("portal.directory_sync.total_time",
        tags: [:account_id, :provider_id, :provider_adapter]
      )
    ]
  end

  defp periodic_measurements do
    [
      {__MODULE__, :emit_relay_metrics, [&Portal.Presence.Relays.list/0]},
      {__MODULE__, :emit_cluster_metrics, [fn -> Node.list(:connected) end]},
      # Enhanced BEAM measurements
      {__MODULE__, :emit_beam_health_metrics, []},
      {__MODULE__, :emit_gc_metrics, []},
      {__MODULE__, :emit_scheduler_metrics, []}
    ]
  end

  @doc """
  Emits the number of relays online, as listed by `list_relays`.
  """
  @spec emit_relay_metrics((-> map())) :: :ok
  def emit_relay_metrics(list_relays) do
    :telemetry.execute([:portal, :relays], %{online_relays_count: map_size(list_relays.())})
  catch
    :exit, reason ->
      Logger.error("Error in emit_relay_metrics", reason: inspect(reason))
      :ok
  end

  @doc """
  Emits the number of nodes connected to this one, as listed by `list_nodes`.
  """
  @spec emit_cluster_metrics((-> [node()])) :: :ok
  def emit_cluster_metrics(list_nodes) do
    :telemetry.execute([:portal, :cluster], %{discovered_nodes_count: length(list_nodes.())})
  end

  @doc """
  Emits comprehensive BEAM health metrics including process counts,
  atom usage, port usage, ETS tables, and detailed memory breakdown.
  """
  @spec emit_beam_health_metrics() :: :ok
  def emit_beam_health_metrics do
    # Process counts and utilization
    process_count = :erlang.system_info(:process_count)
    process_limit = :erlang.system_info(:process_limit)
    process_utilization = Float.round(process_count / process_limit * 100, 2)

    :telemetry.execute([:vm, :process_count], %{
      total: process_count,
      limit: process_limit,
      utilization_percent: process_utilization
    })

    # Atom table usage
    atom_count = :erlang.system_info(:atom_count)
    atom_limit = :erlang.system_info(:atom_limit)
    atom_utilization = Float.round(atom_count / atom_limit * 100, 2)

    :telemetry.execute([:vm, :atom_count], %{
      count: atom_count,
      limit: atom_limit,
      utilization_percent: atom_utilization
    })

    # Port usage
    port_count = :erlang.system_info(:port_count)
    port_limit = :erlang.system_info(:port_limit)
    port_utilization = Float.round(port_count / port_limit * 100, 2)

    :telemetry.execute([:vm, :port_count], %{
      count: port_count,
      limit: port_limit,
      utilization_percent: port_utilization
    })

    # ETS table count
    ets_count = length(:ets.all())
    :telemetry.execute([:vm, :ets], %{count: ets_count})

    # Detailed memory breakdown
    memory_info = :erlang.memory() |> Enum.into(%{})
    :telemetry.execute([:vm, :memory, :detailed], memory_info)
  rescue
    error ->
      Logger.error("Error in emit_beam_health_metrics",
        reason: inspect(error)
      )

      :ok
  end

  @doc """
  Emits garbage collection metrics across all processes.
  """
  @spec emit_gc_metrics() :: :ok
  def emit_gc_metrics do
    gc_info = :erlang.statistics(:garbage_collection)
    {collections, words_reclaimed, _} = gc_info

    :telemetry.execute([:vm, :gc], %{
      collections_count: collections,
      words_reclaimed: words_reclaimed,
      # We'll skip GC time for now as it's complex to measure accurately
      time: 0
    })
  rescue
    error ->
      Logger.error("Error in emit_gc_metrics",
        reason: inspect(error)
      )

      :ok
  end

  @doc """
  Emits scheduler utilization metrics.
  """
  @spec emit_scheduler_metrics() :: :ok
  def emit_scheduler_metrics do
    # Get total run queue length (single integer)
    total_run_queue = :erlang.statistics(:total_run_queue_lengths)

    # Get run queue lengths per scheduler (list of integers)
    run_queue_lengths = :erlang.statistics(:run_queue_lengths)

    max_run_queue = Enum.max(run_queue_lengths, fn -> 0 end)

    avg_run_queue =
      if run_queue_lengths != [] do
        Enum.sum(run_queue_lengths) / length(run_queue_lengths)
      else
        0.0
      end

    :telemetry.execute([:vm, :scheduler_utilization], %{
      total_run_queue: total_run_queue,
      max_run_queue: max_run_queue,
      avg_run_queue: Float.round(avg_run_queue, 2),
      scheduler_count: length(run_queue_lengths)
    })
  rescue
    error ->
      Logger.error("Error in emit_scheduler_metrics",
        reason: inspect(error)
      )

      :ok
  end

  @doc """
  Records that the portal granted a policy authorization to a peer.

  `receiver` is `:gateway` for client-to-gateway authorizations and `:client` for
  client-to-client device access. The initiator is always the requesting client.

  The three inputs the ICE-less decision is derived from are reported separately, so
  an authorization that did not go ICE-less can be attributed to the account's
  feature flag rather than to a peer that never advertised the capability (or the
  other way around).
  """
  @spec authorization_granted(:client | :gateway, keyword()) :: :ok
  def authorization_granted(receiver, opts) when receiver in [:client, :gateway] do
    :telemetry.execute([:portal, :authorization, :granted], %{count: 1}, %{
      receiver: receiver,
      iceless_feature_enabled: Keyword.fetch!(opts, :iceless_feature_enabled) == true,
      initiator_iceless_capable: Keyword.fetch!(opts, :initiator_iceless_capable) == true,
      receiver_iceless_capable: Keyword.fetch!(opts, :receiver_iceless_capable) == true
    })
  end

  @doc """
  Records the number of ICE candidates in one signaling message from a `sender`.
  """
  @spec ice_candidates_received(:client | :gateway, non_neg_integer()) :: :ok
  def ice_candidates_received(sender, count) when sender in [:client, :gateway] do
    :telemetry.execute([:portal, :ice_candidates, :received], %{count: count}, %{sender: sender})
  end

  @doc """
  Records ICE candidates from a `sender` that the portal did not forward.

  `reason` is `:invalid` (not a string), `:oversized` (string too long), `:over_limit`
  (too many in one message) or `:unauthorized` (no authorization between the peers).
  """
  @spec ice_candidates_dropped(
          :client | :gateway,
          :invalid | :oversized | :over_limit | :unauthorized,
          non_neg_integer()
        ) :: :ok
  def ice_candidates_dropped(_sender, _reason, 0), do: :ok

  def ice_candidates_dropped(sender, reason, count)
      when sender in [:client, :gateway] and
             reason in [:invalid, :oversized, :over_limit, :unauthorized] do
    :telemetry.execute([:portal, :ice_candidates, :dropped], %{count: count}, %{
      sender: sender,
      reason: reason
    })
  end

  @doc """
  Records a flow-log upload the portal refused because its source IP was out of
  requests (`:ip`), or the reporting device (`:device`) or its account
  (`:account`) was out of rows. The IP limit runs before the token is read, so
  its role is `:unknown`.
  """
  @spec flow_log_upload_denied(:ip, :unknown) :: :ok
  @spec flow_log_upload_denied(:device | :account, :initiator | :responder) :: :ok
  def flow_log_upload_denied(bucket, role)
      when (bucket == :ip and role == :unknown) or
             (bucket in [:device, :account] and role in [:initiator, :responder]) do
    :telemetry.execute([:portal, :flow_logs, :upload_denied], %{count: 1}, %{
      bucket: bucket,
      role: role
    })
  end

  @doc """
  Records a flow-log upload the portal refused with a 401, by why its ingest
  token was rejected.
  """
  @spec flow_log_upload_unauthorized(
          :missing
          | :malformed
          | :unknown_account
          | :invalid
          | :expired
          | :uploads_disabled
        ) :: :ok
  def flow_log_upload_unauthorized(reason)
      when reason in [
             :missing,
             :malformed,
             :unknown_account,
             :invalid,
             :expired,
             :uploads_disabled
           ] do
    :telemetry.execute([:portal, :flow_logs, :upload_unauthorized], %{count: 1}, %{reason: reason})
  end

  @doc """
  Records the Getting started guide opening by itself for an admin who hasn't
  picked a goal or closed it yet. Opening it from the sidebar or user menu is
  counted separately, as the guide's `open` LiveComponent event.

  This counts each time the guide is shown, not each admin: an admin who leaves
  it open is counted again whenever the page reconnects (after a deploy or a
  network blip) and once for every browser tab the portal is open in. That
  matches `dismiss`, which is also counted per showing, but don't read it as a
  number of admins.
  """
  @spec getting_started_auto_opened() :: :ok
  def getting_started_auto_opened do
    :telemetry.execute([:portal, :getting_started, :auto_opened], %{count: 1}, %{})
  end

  @doc """
  Records that a replication consumer has processed every change committed up to
  `caught_up_to`. The exported lag is the time since then, so it keeps growing while the
  consumer is stuck.
  """
  @spec changes_processed_up_to(String.t(), DateTime.t()) :: :ok
  def changes_processed_up_to(consumer, %DateTime{} = caught_up_to) do
    put_gauge(
      :"portal.change_processing.lag",
      %{"change_processing.consumer" => consumer},
      caught_up_to
    )
  end

  @doc """
  Records changes a replication consumer will never act on, because they were too old
  (`:lag`) or because Postgres invalidated the slot (`:slot_invalidated`). Nobody knows how
  many changes an invalidated slot lost, so that counts as one.
  """
  @spec change_writes_skipped(String.t(), :lag | :slot_invalidated) :: :ok
  def change_writes_skipped(consumer, reason) when reason in [:lag, :slot_invalidated] do
    :telemetry.execute([:portal, :change_processing, :writes_skipped], %{count: 1}, %{
      consumer: consumer,
      reason: reason
    })
  end

  @doc """
  Records buffered entries that could not be written to the database. `label` names the
  queue or batch, never user input.
  """
  @spec batch_writes_failed(String.t(), pos_integer()) :: :ok
  def batch_writes_failed(label, count) do
    :telemetry.execute([:portal, :batch_writes, :failed], %{count: count}, %{label: label})
  end

  @doc """
  Records how far the database clock is ahead of this node's clock.
  """
  @spec clock_drift(integer()) :: :ok
  def clock_drift(drift_ms), do: put_gauge(:"portal.clock_drift", %{}, drift_ms)

  @doc """
  Records how many nodes this node expects to be connected to but is not.
  """
  @spec missing_cluster_nodes(non_neg_integer()) :: :ok
  def missing_cluster_nodes(count), do: put_gauge(:"portal.cluster.missing_nodes", %{}, count)

  @doc """
  Records how many outbound emails are overdue for a delivery report.
  """
  @spec lagging_outbound_emails(non_neg_integer()) :: :ok
  def lagging_outbound_emails(count),
    do: put_gauge(:"portal.outbound_email.lagging_messages", %{}, count)

  defp put_gauge(name, attrs, value) do
    :ets.insert(@gauges, {{name, attrs}, value, System.monotonic_time(:millisecond)})
    :ok
  rescue
    # There is no table while telemetry is disabled or this supervisor restarts.
    ArgumentError -> :ok
  end

  @doc false
  @spec gauge_observations(atom(), integer()) :: [{number(), map()}]
  def gauge_observations(name, now_ms \\ System.monotonic_time(:millisecond))

  def gauge_observations(:"portal.change_processing.lag" = name, _now_ms) do
    now = DateTime.utc_now()

    for [attrs, caught_up_to] <- :ets.match(@gauges, {{name, :"$1"}, :"$2", :_}) do
      {max(DateTime.diff(now, caught_up_to, :millisecond), 0) / 1000, attrs}
    end
  end

  def gauge_observations(name, now_ms) do
    for [attrs, value, recorded_at] <- :ets.match(@gauges, {{name, :"$1"}, :"$2", :"$3"}),
        now_ms - recorded_at <= @gauge_max_age_ms do
      {value, attrs}
    end
  end

  defp register_otel_instruments do
    meter = :opentelemetry_experimental.get_meter()
    node_attrs = %{"node_name" => to_string(node())}
    register_vm_instruments(meter, node_attrs)
    register_socket_instruments(meter, node_attrs)
    register_gauge_instruments(meter, node_attrs)
    register_application_instruments(meter)
  end

  defp labelled_observations(name, node_attrs) do
    for {value, attrs} <- gauge_observations(name), do: {value, Map.merge(node_attrs, attrs)}
  end

  defp register_gauge_instruments(meter, node_attrs) do
    for {name, opts} <- [
          {:"portal.change_processing.lag",
           %{description: "Time since a replication consumer was last caught up", unit: :s}},
          {:"portal.clock_drift",
           %{description: "How far the database clock is ahead of this node", unit: :ms}},
          {:"portal.cluster.missing_nodes",
           %{description: "Expected cluster nodes this node is not connected to"}},
          {:"portal.outbound_email.lagging_messages",
           %{description: "Outbound emails that are overdue for a delivery report"}}
        ] do
      :otel_meter.create_observable_gauge(
        meter,
        name,
        fn _args -> labelled_observations(name, node_attrs) end,
        [],
        opts
      )
    end

    :ok
  end

  defp register_socket_instruments(meter, node_attrs) do
    :otel_meter.create_observable_gauge(
      meter,
      :"portal.sockets.connected",
      fn _args ->
        for {attrs, count} <- connected_socket_counts() do
          {count, Map.merge(node_attrs, attrs)}
        end
      end,
      [],
      %{description: "Connected portal sockets by type, protocol version and mTLS"}
    )
  end

  # Plain WebSockets are counted by `handle_socket_metric/4`, Phoenix sockets by their pool.
  defp connected_socket_counts do
    plain =
      for {{type, version, mtls?}, count} <- :ets.tab2list(@socket_counts) do
        {%{"socket.type" => type, "socket.version" => version, "socket.mtls" => mtls?}, count}
      end

    phoenix =
      for {path, handler, _opts} <- PortalAPI.Endpoint.__sockets__(),
          not plain_socket?(handler) do
        {type, version} = socket_labels(path, handler)

        {%{"socket.type" => type, "socket.version" => version}, phoenix_socket_count(handler)}
      end

    plain ++ phoenix
  end

  # Endpoint and socket modules, not user input.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp phoenix_socket_count(handler) do
    pool = Module.concat(PortalAPI.Endpoint, handler)

    for {_id, partition, _type, _modules} <- Supervisor.which_children(pool),
        is_pid(partition),
        reduce: 0 do
      total -> total + DynamicSupervisor.count_children(partition).active
    end
  catch
    :exit, _reason -> 0
  end

  defp plain_socket?(handler) do
    Code.ensure_loaded?(handler) and function_exported?(handler, :connections, 0)
  end

  defp socket_labels("/" <> path, handler) do
    [type | _version] = String.split(path, "/")
    {type, handler |> PortalAPI.Sockets.protocol_version() |> to_string()}
  end

  @doc false
  @spec handle_socket_metric(list(), map(), map(), map()) :: :ok
  def handle_socket_metric(
        [:bandit, :request, :stop],
        _measurements,
        %{conn: %Plug.Conn{status: 101} = conn},
        _config
      ) do
    path = String.replace_suffix(conn.request_path, "/websocket", "")

    with {_path, handler, _opts} <-
           List.keyfind(PortalAPI.Endpoint.__sockets__(), path, 0),
         true <- plain_socket?(handler) do
      {type, version} = socket_labels(path, handler)
      key = {type, version, presented_certificate?(conn)}

      Process.put(@socket_key, key)
      :ets.update_counter(@socket_counts, key, 1, {key, 0})
    end

    :ok
  end

  def handle_socket_metric([:bandit, :request, :stop], _measurements, _metadata, _config),
    do: :ok

  def handle_socket_metric([:bandit, :websocket, :stop], _measurements, _metadata, _config) do
    case Process.delete(@socket_key) do
      nil -> :ok
      key -> :ets.update_counter(@socket_counts, key, -1)
    end

    :ok
  end

  defp presented_certificate?(conn) do
    connect_info = %{
      uri: %URI{host: conn.host, port: conn.port},
      peer_data: Plug.Conn.get_peer_data(conn)
    }

    match?({:ok, _der}, PortalAPI.Sockets.DeviceIdentity.presented_certificate(connect_info))
  end

  defp register_vm_instruments(meter, node_attrs) do
    # Observable gauges for BEAM health
    :otel_meter.create_observable_gauge(
      meter,
      :"vm.process_count",
      fn _args ->
        count = :erlang.system_info(:process_count)
        limit = :erlang.system_info(:process_limit)
        utilization = Float.round(count / limit * 100, 2)

        [
          {count, Map.put(node_attrs, "type", "total")},
          {limit, Map.put(node_attrs, "type", "limit")},
          {utilization, Map.put(node_attrs, "type", "utilization_percent")}
        ]
      end,
      [],
      %{description: "BEAM process count, limit, and utilization"}
    )

    :otel_meter.create_observable_gauge(
      meter,
      :"vm.atom_count",
      fn _args ->
        count = :erlang.system_info(:atom_count)
        limit = :erlang.system_info(:atom_limit)
        utilization = Float.round(count / limit * 100, 2)

        [
          {count, Map.put(node_attrs, "type", "count")},
          {limit, Map.put(node_attrs, "type", "limit")},
          {utilization, Map.put(node_attrs, "type", "utilization_percent")}
        ]
      end,
      [],
      %{description: "BEAM atom count, limit, and utilization"}
    )

    :otel_meter.create_observable_gauge(
      meter,
      :"vm.port_count",
      fn _args ->
        count = :erlang.system_info(:port_count)
        limit = :erlang.system_info(:port_limit)
        utilization = Float.round(count / limit * 100, 2)

        [
          {count, Map.put(node_attrs, "type", "count")},
          {limit, Map.put(node_attrs, "type", "limit")},
          {utilization, Map.put(node_attrs, "type", "utilization_percent")}
        ]
      end,
      [],
      %{description: "BEAM port count, limit, and utilization"}
    )

    :otel_meter.create_observable_gauge(
      meter,
      :"vm.ets.count",
      fn _args ->
        [{length(:ets.all()), node_attrs}]
      end,
      [],
      %{description: "Number of ETS tables"}
    )

    :otel_meter.create_observable_gauge(
      meter,
      :"vm.memory",
      fn _args ->
        memory = :erlang.memory() |> Enum.into(%{})

        [
          {memory[:processes], Map.put(node_attrs, "type", "processes")},
          {memory[:system], Map.put(node_attrs, "type", "system")},
          {memory[:atom], Map.put(node_attrs, "type", "atom")},
          {memory[:binary], Map.put(node_attrs, "type", "binary")},
          {memory[:code], Map.put(node_attrs, "type", "code")},
          {memory[:ets], Map.put(node_attrs, "type", "ets")}
        ]
      end,
      [],
      %{description: "BEAM memory usage in bytes", unit: :By}
    )

    :otel_meter.create_observable_gauge(
      meter,
      :"vm.scheduler_utilization",
      fn _args ->
        total_run_queue = :erlang.statistics(:total_run_queue_lengths)
        run_queue_lengths = :erlang.statistics(:run_queue_lengths)
        max_run_queue = Enum.max(run_queue_lengths, fn -> 0 end)

        avg_run_queue =
          if run_queue_lengths != [] do
            Float.round(Enum.sum(run_queue_lengths) / length(run_queue_lengths), 2)
          else
            0.0
          end

        [
          {total_run_queue, Map.put(node_attrs, "type", "total_run_queue")},
          {max_run_queue, Map.put(node_attrs, "type", "max_run_queue")},
          {avg_run_queue, Map.put(node_attrs, "type", "avg_run_queue")},
          {length(run_queue_lengths), Map.put(node_attrs, "type", "scheduler_count")}
        ]
      end,
      [],
      %{description: "BEAM scheduler run queue metrics"}
    )

    # Observable counters for monotonically increasing values
    :otel_meter.create_observable_counter(
      meter,
      :"vm.gc.collections_count",
      fn _args ->
        {collections, _words_reclaimed, _} = :erlang.statistics(:garbage_collection)
        [{collections, node_attrs}]
      end,
      [],
      %{description: "Total number of garbage collections"}
    )

    :otel_meter.create_observable_counter(
      meter,
      :"vm.gc.words_reclaimed",
      fn _args ->
        {_collections, words_reclaimed, _} = :erlang.statistics(:garbage_collection)
        [{words_reclaimed, node_attrs}]
      end,
      [],
      %{description: "Total words reclaimed by garbage collection"}
    )

    :ok
  rescue
    error ->
      Logger.error("Failed to register VM OTel instruments", reason: inspect(error))
  end

  defp register_application_instruments(meter) do
    :otel_meter.create_counter(
      meter,
      :"http.server.requests",
      %{description: "Total HTTP requests by route, method, and status", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"http.server.request.duration",
      %{description: "HTTP request duration by route", unit: :ms}
    )

    :otel_meter.create_updown_counter(
      meter,
      :"http.server.active_requests",
      %{description: "Number of HTTP requests currently being processed"}
    )

    :otel_meter.create_histogram(
      meter,
      :"db.query.duration",
      %{description: "Database query duration", unit: :ms}
    )

    :otel_meter.create_histogram(
      meter,
      :"db.query.queue_time",
      %{description: "Time a query waited for a database connection, by pool", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"http.server.exceptions",
      %{description: "HTTP requests that raised and got a 5xx response", unit: :"1"}
    )

    :otel_meter.create_counter(
      meter,
      :"oban.jobs",
      %{description: "Executed background jobs by worker, queue and state", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"oban.job.duration",
      %{description: "Background job duration", unit: :ms}
    )

    :otel_meter.create_histogram(
      meter,
      :"oban.job.queue_time",
      %{description: "Time a background job waited to run after it was due", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"portal.change_processing.skipped_writes",
      %{description: "Database changes a replication consumer never acted on", unit: :"1"}
    )

    :otel_meter.create_counter(
      meter,
      :"portal.batch_writes.failed",
      %{description: "Buffered entries that could not be written, by batch", unit: :"1"}
    )

    :otel_meter.create_counter(
      meter,
      :"phoenix.live_view.mounts",
      %{description: "Total LiveView mounts", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"phoenix.live_view.mount.duration",
      %{description: "LiveView mount duration", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"phoenix.live_view.handle_params",
      %{description: "Total LiveView handle_params calls", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"phoenix.live_view.handle_params.duration",
      %{description: "LiveView handle_params duration", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"phoenix.live_view.handle_events",
      %{description: "Total LiveView handle_event calls", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"phoenix.live_view.handle_event.duration",
      %{description: "LiveView handle_event duration", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"phoenix.live_component.handle_events",
      %{description: "Total LiveComponent handle_event calls", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"phoenix.live_component.handle_event.duration",
      %{description: "LiveComponent handle_event duration", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"phoenix.channel.joins",
      %{description: "Total channel join events", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"phoenix.channel.join.duration",
      %{description: "Channel join duration", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"phoenix.channel.messages",
      %{description: "Total channel messages handled", unit: :"1"}
    )

    :otel_meter.create_histogram(
      meter,
      :"phoenix.channel.message.duration",
      %{description: "Channel message handling duration", unit: :ms}
    )

    :otel_meter.create_counter(
      meter,
      :"portal.authorizations.granted",
      %{
        description: "Total policy authorizations granted, split by ICE-less eligibility",
        unit: :"1"
      }
    )

    :otel_meter.create_histogram(
      meter,
      :"portal.ice_candidates.per_message",
      %{description: "ICE candidates in one signaling message, by sender", unit: :"1"}
    )

    :otel_meter.create_counter(
      meter,
      :"portal.ice_candidates.dropped",
      %{
        description: "ICE candidates the portal did not forward, by sender and reason",
        unit: :"1"
      }
    )

    :otel_meter.create_counter(
      meter,
      :"portal.flow_logs.uploads_denied",
      %{
        description:
          "Flow-log uploads refused by a rate limit, by bucket (ip, device, account) and reporter role",
        unit: :"1"
      }
    )

    :otel_meter.create_counter(
      meter,
      :"portal.flow_logs.uploads_unauthorized",
      %{description: "Flow-log uploads refused with a 401, by reason", unit: :"1"}
    )

    :otel_meter.create_counter(
      meter,
      :"portal.getting_started.auto_opens",
      %{description: "Times the Getting started guide opened by itself", unit: :"1"}
    )

    :ok
  rescue
    error ->
      Logger.error("Failed to register application OTel instruments", reason: inspect(error))
  end

  @doc false
  @spec handle_http_metric(list(), map(), map(), map()) :: :ok
  def handle_http_metric([:phoenix, :router_dispatch, :stop], measurements, metadata, config) do
    conn = metadata.conn
    route = metadata[:route] || "(unrouted)"

    attrs = %{
      "http.route" => route,
      "http.request.method" => conn.method,
      "http.response.status_code" => conn.status || 0,
      "http.endpoint" => endpoint_name(conn),
      "node_name" => config.node_name
    }

    duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
    meter = :opentelemetry_experimental.get_meter()
    ctx = :otel_ctx.get_current()

    :otel_counter.add(ctx, meter, :"http.server.requests", 1, attrs)
    :otel_histogram.record(ctx, meter, :"http.server.request.duration", duration_ms, attrs)
    :ok
  end

  def handle_http_metric([:phoenix, :endpoint, :start], _measurements, metadata, config) do
    conn = metadata.conn

    attrs = %{
      "http.request.method" => conn.method,
      "http.endpoint" => endpoint_name(conn),
      "node_name" => config.node_name
    }

    meter = :opentelemetry_experimental.get_meter()

    :otel_updown_counter.add(
      :otel_ctx.get_current(),
      meter,
      :"http.server.active_requests",
      1,
      attrs
    )

    :ok
  end

  def handle_http_metric([:phoenix, :endpoint, :stop], _measurements, metadata, config) do
    conn = metadata.conn

    attrs = %{
      "http.request.method" => conn.method,
      "http.endpoint" => endpoint_name(conn),
      "node_name" => config.node_name
    }

    meter = :opentelemetry_experimental.get_meter()

    :otel_updown_counter.add(
      :otel_ctx.get_current(),
      meter,
      :"http.server.active_requests",
      -1,
      attrs
    )

    :ok
  end

  # Bandit also reports exceptions that become a 4xx, such as an unknown route.
  def handle_http_metric([:bandit, :request, :exception], _measurements, metadata, config) do
    if metadata.exception |> Plug.Exception.status() |> Plug.Conn.Status.code() >= 500 do
      :otel_counter.add(
        :otel_ctx.get_current(),
        :opentelemetry_experimental.get_meter(),
        :"http.server.exceptions",
        1,
        %{
          "exception.type" => exception_type(metadata.exception),
          "node_name" => config.node_name
        }
      )
    end

    :ok
  end

  defp exception_type(%module{}), do: inspect(module)
  defp exception_type(_reason), do: "other"

  @doc false
  @spec handle_db_metric(list(), map(), map(), map()) :: :ok
  def handle_db_metric(event, measurements, _metadata, config) do
    attrs = %{
      "db.system" => "postgresql",
      "db.pool" => db_pool(event),
      "node_name" => config.node_name
    }

    record_db_duration(:"db.query.duration", measurements[:total_time], attrs)
    record_db_duration(:"db.query.queue_time", measurements[:queue_time], attrs)
  end

  defp db_pool([:portal, :repo, :query]), do: "main"
  defp db_pool([:portal, :repo, pool, :query]), do: to_string(pool)

  defp record_db_duration(histogram, duration, attrs) when is_integer(duration) do
    :otel_histogram.record(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      histogram,
      System.convert_time_unit(duration, :native, :millisecond),
      attrs
    )

    :ok
  end

  defp record_db_duration(_histogram, _duration, _attrs), do: :ok

  @doc false
  @spec handle_job_metric(list(), map(), map(), map()) :: :ok
  def handle_job_metric([:oban, :job, _event], measurements, metadata, config) do
    %{job: job, state: state} = metadata
    ctx = :otel_ctx.get_current()
    meter = :opentelemetry_experimental.get_meter()

    attrs = %{
      "oban.worker" => job.worker,
      "oban.queue" => job.queue,
      "node_name" => config.node_name
    }

    duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
    queue_time_ms = System.convert_time_unit(measurements.queue_time, :native, :millisecond)

    :otel_counter.add(ctx, meter, :"oban.jobs", 1, Map.put(attrs, "oban.state", to_string(state)))
    :otel_histogram.record(ctx, meter, :"oban.job.duration", duration_ms, attrs)
    :otel_histogram.record(ctx, meter, :"oban.job.queue_time", queue_time_ms, attrs)
    :ok
  end

  @doc false
  @spec handle_change_processing_metric(list(), map(), map(), map()) :: :ok
  def handle_change_processing_metric(
        [:portal, :change_processing, :writes_skipped],
        %{count: count},
        %{consumer: consumer, reason: reason},
        config
      ) do
    :otel_counter.add(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.change_processing.skipped_writes",
      count,
      %{
        "change_processing.consumer" => consumer,
        "change_processing.skip_reason" => to_string(reason),
        "node_name" => config.node_name
      }
    )

    :ok
  end

  @doc false
  @spec handle_batch_write_metric(list(), map(), map(), map()) :: :ok
  def handle_batch_write_metric(
        [:portal, :batch_writes, :failed],
        %{count: count},
        %{label: label},
        config
      ) do
    :otel_counter.add(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.batch_writes.failed",
      count,
      %{"batch.label" => label, "node_name" => config.node_name}
    )

    :ok
  end

  @doc false
  @spec handle_liveview_lifecycle_metric(list(), map(), map(), map()) :: :ok
  def handle_liveview_lifecycle_metric(
        [:phoenix, :live_view, :mount, :stop] = event,
        measurements,
        metadata,
        config
      ) do
    record_liveview_metric(
      event,
      measurements,
      metadata,
      config,
      :"phoenix.live_view.mounts",
      :"phoenix.live_view.mount.duration"
    )
  end

  def handle_liveview_lifecycle_metric(
        [:phoenix, :live_view, :handle_params, :stop] = event,
        measurements,
        metadata,
        config
      ) do
    record_liveview_metric(
      event,
      measurements,
      metadata,
      config,
      :"phoenix.live_view.handle_params",
      :"phoenix.live_view.handle_params.duration"
    )
  end

  @doc false
  @spec handle_liveview_event_metric(list(), map(), map(), map()) :: :ok
  def handle_liveview_event_metric(
        [:phoenix, :live_view, :handle_event, :stop] = event,
        measurements,
        metadata,
        config
      ) do
    record_liveview_metric(
      event,
      measurements,
      metadata,
      config,
      :"phoenix.live_view.handle_events",
      :"phoenix.live_view.handle_event.duration"
    )
  end

  def handle_liveview_event_metric(
        [:phoenix, :live_component, :handle_event, :stop] = event,
        measurements,
        metadata,
        config
      ) do
    record_liveview_metric(
      event,
      measurements,
      metadata,
      config,
      :"phoenix.live_component.handle_events",
      :"phoenix.live_component.handle_event.duration"
    )
  end

  defp record_liveview_metric(event, measurements, metadata, config, counter, histogram) do
    %{counter: counter_attrs, histogram: histogram_attrs} =
      liveview_metric_attributes(event, metadata, config)

    duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
    meter = :opentelemetry_experimental.get_meter()
    ctx = :otel_ctx.get_current()

    :otel_counter.add(ctx, meter, counter, 1, counter_attrs)
    :otel_histogram.record(ctx, meter, histogram, duration_ms, histogram_attrs)
    :ok
  end

  # The attributes recorded on a LiveView or LiveComponent metric's counter and on
  # its duration histogram.
  #
  # Page view counters (mounts and handle_params) also carry:
  #   * the signed-in account. The duration histograms leave it out: each histogram
  #     sample carries every bucket, so a per-account label would multiply their
  #     size many times over.
  #   * whether the render was connected. A full page load runs mount and
  #     handle_params twice, once for the static HTML and once when the WebSocket
  #     connects, while navigating within the portal only runs the connected one.
  #     Counting connected renders gives one per page view, and static renders
  #     that never connect are traffic that didn't open a WebSocket (bots, monitors).
  #
  # Event metrics carry the event's tab, when it has one.
  @doc false
  @spec liveview_metric_attributes(list(), map(), map()) :: %{
          counter: %{optional(String.t()) => String.t() | boolean()},
          histogram: %{optional(String.t()) => String.t()}
        }
  def liveview_metric_attributes([:phoenix, :live_view, kind, :stop], metadata, config)
      when kind in [:mount, :handle_params] do
    attrs = %{"live_view" => inspect(metadata.socket.view), "node_name" => config.node_name}

    counter =
      attrs
      |> Map.merge(account_attributes(metadata.socket))
      |> Map.put("connected", connected_render?(metadata.socket))

    %{counter: counter, histogram: attrs}
  end

  def liveview_metric_attributes([:phoenix, :live_view, :handle_event, :stop], metadata, config) do
    attrs =
      Map.merge(
        %{
          "live_view" => inspect(metadata.socket.view),
          "event" => metadata.event,
          "node_name" => config.node_name
        },
        event_tab_attributes(metadata[:params])
      )

    %{counter: attrs, histogram: attrs}
  end

  def liveview_metric_attributes(
        [:phoenix, :live_component, :handle_event, :stop],
        metadata,
        config
      ) do
    attrs =
      Map.merge(
        %{
          "component" => inspect(metadata.component),
          "event" => metadata.event,
          "node_name" => config.node_name
        },
        event_tab_attributes(metadata[:params])
      )

    %{counter: attrs, histogram: attrs}
  end

  @doc false
  @spec account_attributes(map()) :: %{optional(String.t()) => String.t()}
  def account_attributes(%{
        assigns: %{subject: %Portal.Authentication.Subject{account: %{id: id}}}
      }),
      do: %{"account_id" => id}

  def account_attributes(_socket), do: %{}

  # Same as `Phoenix.LiveView.connected?/1`, which only accepts a `%Socket{}`.
  defp connected_render?(%{transport_pid: pid}) when is_pid(pid), do: true
  defp connected_render?(_socket), do: false

  @doc false
  @spec event_tab_attributes(map() | nil) :: %{optional(String.t()) => String.t()}
  def event_tab_attributes(%{"tab" => tab}) when tab in @event_tabs, do: %{"tab" => tab}
  def event_tab_attributes(%{"tab" => _tab}), do: %{"tab" => "other"}
  def event_tab_attributes(_params), do: %{}

  @doc false
  @spec handle_channel_metric(list(), map(), map(), map()) :: :ok
  def handle_channel_metric([:phoenix, :channel_joined], measurements, metadata, config) do
    socket = metadata.socket

    attrs = %{
      "channel" => inspect(socket.channel),
      "transport" => to_string(socket.transport),
      "node_name" => config.node_name
    }

    duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
    meter = :opentelemetry_experimental.get_meter()
    ctx = :otel_ctx.get_current()

    :otel_counter.add(ctx, meter, :"phoenix.channel.joins", 1, attrs)
    :otel_histogram.record(ctx, meter, :"phoenix.channel.join.duration", duration_ms, attrs)
    :ok
  end

  def handle_channel_metric([:phoenix, :channel_handled_in], measurements, metadata, config) do
    socket = metadata.socket

    attrs = %{
      "channel" => inspect(socket.channel),
      "event" => metadata.event,
      "transport" => to_string(socket.transport),
      "node_name" => config.node_name
    }

    duration_ms = System.convert_time_unit(measurements.duration, :native, :millisecond)
    meter = :opentelemetry_experimental.get_meter()
    ctx = :otel_ctx.get_current()

    :otel_counter.add(ctx, meter, :"phoenix.channel.messages", 1, attrs)
    :otel_histogram.record(ctx, meter, :"phoenix.channel.message.duration", duration_ms, attrs)
    :ok
  end

  @doc false
  @spec handle_authorization_metric(list(), map(), map(), map()) :: :ok
  def handle_authorization_metric(
        [:portal, :authorization, :granted],
        measurements,
        metadata,
        config
      ) do
    %{
      receiver: receiver,
      iceless_feature_enabled: feature_enabled,
      initiator_iceless_capable: initiator_capable,
      receiver_iceless_capable: receiver_capable
    } = metadata

    attrs = %{
      "authorization.receiver" => to_string(receiver),
      "iceless.used" => feature_enabled and initiator_capable and receiver_capable,
      "iceless.feature_enabled" => feature_enabled,
      "iceless.initiator_capable" => initiator_capable,
      "iceless.receiver_capable" => receiver_capable,
      "node_name" => config.node_name
    }

    meter = :opentelemetry_experimental.get_meter()

    :otel_counter.add(
      :otel_ctx.get_current(),
      meter,
      :"portal.authorizations.granted",
      measurements.count,
      attrs
    )

    :ok
  end

  @doc false
  def handle_ice_candidates_metric(
        [:portal, :ice_candidates, :received],
        %{count: count},
        %{sender: sender},
        config
      ) do
    :otel_histogram.record(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.ice_candidates.per_message",
      count,
      %{"ice_candidates.sender" => to_string(sender), "node_name" => config.node_name}
    )

    :ok
  end

  def handle_ice_candidates_metric(
        [:portal, :ice_candidates, :dropped],
        %{count: count},
        %{sender: sender, reason: reason},
        config
      ) do
    :otel_counter.add(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.ice_candidates.dropped",
      count,
      %{
        "ice_candidates.sender" => to_string(sender),
        "ice_candidates.drop_reason" => to_string(reason),
        "node_name" => config.node_name
      }
    )

    :ok
  end

  @doc false
  def handle_flow_log_metric(
        [:portal, :flow_logs, :upload_denied],
        %{count: count},
        %{bucket: bucket, role: role},
        config
      ) do
    :otel_counter.add(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.flow_logs.uploads_denied",
      count,
      %{
        "flow_logs.bucket" => to_string(bucket),
        "flow_logs.role" => to_string(role),
        "node_name" => config.node_name
      }
    )

    :ok
  end

  def handle_flow_log_metric(
        [:portal, :flow_logs, :upload_unauthorized],
        %{count: count},
        %{reason: reason},
        config
      ) do
    :otel_counter.add(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.flow_logs.uploads_unauthorized",
      count,
      %{"flow_logs.reason" => to_string(reason), "node_name" => config.node_name}
    )

    :ok
  end

  @doc false
  @spec handle_getting_started_metric(list(), map(), map(), map()) :: :ok
  def handle_getting_started_metric(
        [:portal, :getting_started, :auto_opened],
        %{count: count},
        _metadata,
        config
      ) do
    :otel_counter.add(
      :otel_ctx.get_current(),
      :opentelemetry_experimental.get_meter(),
      :"portal.getting_started.auto_opens",
      count,
      %{"node_name" => config.node_name}
    )

    :ok
  end

  @spec enable_metrics(atom()) :: :ok | {:error, :already_enabled} | {:error, :unknown_group}
  def enable_metrics(group) do
    case Map.fetch(@metric_groups, group) do
      {:ok, %{handler_id: id, events: events}} ->
        node_name = System.get_env("NODE_NAME", to_string(node()))

        case :telemetry.attach_many(id, events, metric_group_handler(group), %{
               node_name: node_name
             }) do
          :ok -> :ok
          {:error, :already_exists} -> {:error, :already_enabled}
        end

      :error ->
        {:error, :unknown_group}
    end
  end

  @spec disable_metrics(atom()) :: :ok | {:error, :unknown_group}
  def disable_metrics(group) do
    case Map.fetch(@metric_groups, group) do
      {:ok, %{handler_id: id}} ->
        :telemetry.detach(id)
        :ok

      :error ->
        {:error, :unknown_group}
    end
  end

  @spec metrics_enabled?(atom()) :: boolean()
  def metrics_enabled?(group) do
    case Map.fetch(@metric_groups, group) do
      {:ok, %{handler_id: id, events: [first_event | _]}} ->
        :telemetry.list_handlers(first_event)
        |> Enum.any?(&(&1.id == id))

      :error ->
        false
    end
  end

  @spec enabled_metrics() :: [atom()]
  def enabled_metrics do
    Enum.filter(Map.keys(@metric_groups), &metrics_enabled?/1)
  end

  defp metric_group_handler(:sockets), do: &__MODULE__.handle_socket_metric/4
  defp metric_group_handler(:http), do: &__MODULE__.handle_http_metric/4
  defp metric_group_handler(:db), do: &__MODULE__.handle_db_metric/4
  defp metric_group_handler(:jobs), do: &__MODULE__.handle_job_metric/4
  defp metric_group_handler(:change_processing), do: &__MODULE__.handle_change_processing_metric/4
  defp metric_group_handler(:batch_writes), do: &__MODULE__.handle_batch_write_metric/4

  defp metric_group_handler(:liveview_lifecycle),
    do: &__MODULE__.handle_liveview_lifecycle_metric/4

  defp metric_group_handler(:liveview_events), do: &__MODULE__.handle_liveview_event_metric/4
  defp metric_group_handler(:channels), do: &__MODULE__.handle_channel_metric/4
  defp metric_group_handler(:authorizations), do: &__MODULE__.handle_authorization_metric/4
  defp metric_group_handler(:ice_candidates), do: &__MODULE__.handle_ice_candidates_metric/4
  defp metric_group_handler(:flow_logs), do: &__MODULE__.handle_flow_log_metric/4
  defp metric_group_handler(:getting_started), do: &__MODULE__.handle_getting_started_metric/4

  @doc false
  @spec endpoint_name(Plug.Conn.t()) :: String.t()
  def endpoint_name(conn) do
    case Map.get(conn.private, :phoenix_endpoint) do
      PortalWeb.Endpoint -> "web"
      PortalAPI.Endpoint -> "api"
      PortalOps.Endpoint -> "ops"
      nil -> "unknown"
      mod -> mod |> to_string() |> String.replace_prefix("Elixir.", "")
    end
  end
end
