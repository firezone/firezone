defmodule Portal.TelemetryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @config %{node_name: "test"}

  describe "metrics/0" do
    test "returns a non-empty list of metric definitions" do
      metrics = Portal.Telemetry.metrics()
      assert is_list(metrics)
      assert length(metrics) > 0
    end

    test "includes database metrics" do
      metric_names = metric_names()

      assert [:portal, :repo, :query, :total_time] in metric_names
      assert [:portal, :repo, :query, :decode_time] in metric_names
      assert [:portal, :repo, :query, :query_time] in metric_names
      assert [:portal, :repo, :query, :queue_time] in metric_names
      assert [:portal, :repo, :query, :idle_time] in metric_names
    end

    test "includes phoenix metrics" do
      metric_names = metric_names()

      assert [:phoenix, :endpoint, :start, :system_time] in metric_names
      assert [:phoenix, :endpoint, :stop, :duration] in metric_names
      assert [:phoenix, :router_dispatch, :stop, :duration] in metric_names
      assert [:phoenix, :socket_connected, :duration] in metric_names
      assert [:phoenix, :channel_join, :duration] in metric_names
    end

    test "includes VM metrics" do
      metric_names = metric_names()

      assert [:vm, :memory, :total] in metric_names
      assert [:vm, :total_run_queue_lengths, :total] in metric_names
      assert [:vm, :total_run_queue_lengths, :cpu] in metric_names
      assert [:vm, :total_run_queue_lengths, :io] in metric_names
    end

    test "includes enhanced BEAM health metrics" do
      metric_names = metric_names()

      assert [:vm, :process_count, :total] in metric_names
      assert [:vm, :process_count, :limit] in metric_names
      assert [:vm, :process_count, :utilization_percent] in metric_names
      assert [:vm, :atom_count, :count] in metric_names
      assert [:vm, :atom_count, :limit] in metric_names
      assert [:vm, :port_count, :count] in metric_names
      assert [:vm, :ets, :count] in metric_names
    end

    test "includes detailed memory breakdown metrics" do
      metric_names = metric_names()

      assert [:vm, :memory, :detailed, :processes] in metric_names
      assert [:vm, :memory, :detailed, :system] in metric_names
      assert [:vm, :memory, :detailed, :atom] in metric_names
      assert [:vm, :memory, :detailed, :binary] in metric_names
      assert [:vm, :memory, :detailed, :code] in metric_names
      assert [:vm, :memory, :detailed, :ets] in metric_names
    end

    test "includes scheduler metrics" do
      metric_names = metric_names()

      assert [:vm, :scheduler_utilization, :total_run_queue] in metric_names
      assert [:vm, :scheduler_utilization, :max_run_queue] in metric_names
      assert [:vm, :scheduler_utilization, :avg_run_queue] in metric_names
      assert [:vm, :scheduler_utilization, :scheduler_count] in metric_names
    end

    test "includes application metrics" do
      metric_names = metric_names()

      assert [:portal, :relays, :online_relays_count] in metric_names
      assert [:portal, :cluster, :discovered_nodes_count] in metric_names
    end

    test "includes directory sync metrics" do
      metric_names = metric_names()

      assert [:portal, :directory_sync, :data_fetch_total_time] in metric_names
      assert [:portal, :directory_sync, :db_operations_total_time] in metric_names
      assert [:portal, :directory_sync, :total_time] in metric_names
    end
  end

  describe "emit_relay_metrics/1" do
    setup :attach_handler

    @tag event: [:portal, :relays]
    test "emits the number of listed relays" do
      relays = %{"relay-1" => %{metas: []}, "relay-2" => %{metas: []}}

      assert Portal.Telemetry.emit_relay_metrics(fn -> relays end) == :ok
      assert_receive {[:portal, :relays], %{online_relays_count: 2}}
    end

    @tag event: [:portal, :relays]
    test "logs and returns :ok when the lookup exits" do
      log =
        capture_log(fn ->
          assert Portal.Telemetry.emit_relay_metrics(fn -> exit(:timeout) end) == :ok
        end)

      assert log =~ "Error in emit_relay_metrics"
      refute_received {[:portal, :relays], _measurements}
    end
  end

  describe "emit_cluster_metrics/1" do
    setup :attach_handler

    @tag event: [:portal, :cluster]
    test "emits the number of listed nodes" do
      assert Portal.Telemetry.emit_cluster_metrics(fn -> [:a@node, :b@node] end) == :ok
      assert_receive {[:portal, :cluster], %{discovered_nodes_count: 2}}
    end
  end

  describe "emit_beam_health_metrics/0" do
    test "emits process count telemetry" do
      test_pid = self()
      handler_id = "test-beam-process-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :process_count],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:process_count, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_beam_health_metrics()

        assert_receive {:process_count, measurements}
        assert is_integer(measurements.total)
        assert measurements.total > 0
        assert is_integer(measurements.limit)
        assert measurements.limit > measurements.total
        assert is_float(measurements.utilization_percent)
      after
        :telemetry.detach(handler_id)
      end
    end

    test "emits atom count telemetry" do
      test_pid = self()
      handler_id = "test-beam-atom-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :atom_count],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:atom_count, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_beam_health_metrics()

        assert_receive {:atom_count, measurements}
        assert is_integer(measurements.count)
        assert measurements.count > 0
        assert is_integer(measurements.limit)
        assert is_float(measurements.utilization_percent)
      after
        :telemetry.detach(handler_id)
      end
    end

    test "emits port count telemetry" do
      test_pid = self()
      handler_id = "test-beam-port-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :port_count],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:port_count, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_beam_health_metrics()

        assert_receive {:port_count, measurements}
        assert is_integer(measurements.count)
        assert is_integer(measurements.limit)
        assert is_float(measurements.utilization_percent)
      after
        :telemetry.detach(handler_id)
      end
    end

    test "emits ETS count telemetry" do
      test_pid = self()
      handler_id = "test-beam-ets-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :ets],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:ets, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_beam_health_metrics()

        assert_receive {:ets, measurements}
        assert is_integer(measurements.count)
        assert measurements.count > 0
      after
        :telemetry.detach(handler_id)
      end
    end

    test "emits detailed memory breakdown telemetry" do
      test_pid = self()
      handler_id = "test-beam-memory-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :memory, :detailed],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:memory, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_beam_health_metrics()

        assert_receive {:memory, measurements}
        assert is_integer(measurements.processes)
        assert is_integer(measurements.system)
        assert is_integer(measurements.atom)
        assert is_integer(measurements.binary)
        assert is_integer(measurements.code)
        assert is_integer(measurements.ets)
      after
        :telemetry.detach(handler_id)
      end
    end
  end

  describe "emit_gc_metrics/0" do
    test "emits garbage collection telemetry" do
      test_pid = self()
      handler_id = "test-gc-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :gc],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:gc, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_gc_metrics()

        assert_receive {:gc, measurements}
        assert is_integer(measurements.collections_count)
        assert measurements.collections_count >= 0
        assert is_integer(measurements.words_reclaimed)
        assert measurements.words_reclaimed >= 0
      after
        :telemetry.detach(handler_id)
      end
    end
  end

  describe "emit_scheduler_metrics/0" do
    test "emits scheduler utilization telemetry" do
      test_pid = self()
      handler_id = "test-scheduler-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:vm, :scheduler_utilization],
        fn _event, measurements, _meta, _config ->
          send(test_pid, {:scheduler, measurements})
        end,
        nil
      )

      try do
        Portal.Telemetry.emit_scheduler_metrics()

        assert_receive {:scheduler, measurements}
        assert is_integer(measurements.total_run_queue)
        assert measurements.total_run_queue >= 0
        assert is_integer(measurements.max_run_queue)
        assert is_float(measurements.avg_run_queue)
        assert is_integer(measurements.scheduler_count)
        assert measurements.scheduler_count > 0
      after
        :telemetry.detach(handler_id)
      end
    end
  end

  describe "handle_http_metric/4" do
    test "returns :ok for a routed request" do
      conn = %Plug.Conn{method: "GET", status: 200, request_path: "/users/abc-123"}
      metadata = %{conn: conn, route: "/users/:id"}

      assert :ok =
               Portal.Telemetry.handle_http_metric(
                 [:phoenix, :router_dispatch, :stop],
                 %{duration: 1_000},
                 metadata,
                 @config
               )
    end

    test "falls back to (unrouted) when route metadata is absent" do
      conn = %Plug.Conn{method: "GET", status: 404, request_path: "/unknown-path"}
      metadata = %{conn: conn}

      assert :ok =
               Portal.Telemetry.handle_http_metric(
                 [:phoenix, :router_dispatch, :stop],
                 %{duration: 500},
                 metadata,
                 @config
               )
    end

    test "handles nil conn status" do
      conn = %Plug.Conn{method: "POST", status: nil, request_path: "/sign_in"}
      metadata = %{conn: conn, route: "/sign_in"}

      assert :ok =
               Portal.Telemetry.handle_http_metric(
                 [:phoenix, :router_dispatch, :stop],
                 %{duration: 2_000},
                 metadata,
                 @config
               )
    end

    test "returns :ok for endpoint start" do
      conn = %Plug.Conn{method: "GET", request_path: "/users"}

      assert :ok =
               Portal.Telemetry.handle_http_metric(
                 [:phoenix, :endpoint, :start],
                 %{system_time: System.system_time()},
                 %{conn: conn},
                 @config
               )
    end

    test "returns :ok for endpoint stop" do
      conn = %Plug.Conn{method: "GET", status: 200, request_path: "/users"}

      assert :ok =
               Portal.Telemetry.handle_http_metric(
                 [:phoenix, :endpoint, :stop],
                 %{duration: 1_000},
                 %{conn: conn},
                 @config
               )
    end
  end

  describe "handle_db_metric/4" do
    test "returns :ok for a normal query" do
      assert :ok =
               Portal.Telemetry.handle_db_metric(
                 [:portal, :repo, :query],
                 %{total_time: 500_000, query_time: 400_000, queue_time: 100_000},
                 %{},
                 @config
               )
    end

    test "returns :ok when total_time is nil" do
      assert :ok =
               Portal.Telemetry.handle_db_metric(
                 [:portal, :repo, :query],
                 %{total_time: nil},
                 %{},
                 @config
               )
    end

    test "handles isolated pool repo event" do
      assert :ok =
               Portal.Telemetry.handle_db_metric(
                 [:portal, :repo, :web, :query],
                 %{total_time: 200_000},
                 %{},
                 @config
               )
    end
  end

  describe "handle_liveview_lifecycle_metric/4" do
    test "returns :ok for a LiveView mount" do
      socket = %{view: PortalWeb.SignInLive}

      assert :ok =
               Portal.Telemetry.handle_liveview_lifecycle_metric(
                 [:phoenix, :live_view, :mount, :stop],
                 %{duration: 5_000},
                 %{socket: socket, params: %{}, session: %{}, uri: "https://example.com"},
                 @config
               )
    end

    test "returns :ok for handle_params" do
      socket = %{view: PortalWeb.SignInLive}

      assert :ok =
               Portal.Telemetry.handle_liveview_lifecycle_metric(
                 [:phoenix, :live_view, :handle_params, :stop],
                 %{duration: 1_000},
                 %{socket: socket, params: %{}, uri: "https://example.com"},
                 @config
               )
    end
  end

  describe "account_attributes/1" do
    test "tags a signed-in page view with its account" do
      account_id = Ecto.UUID.generate()

      assert Portal.Telemetry.account_attributes(%{assigns: %{subject: subject(account_id)}}) ==
               %{"account_id" => account_id}
    end

    test "adds nothing to a page view without a signed-in subject" do
      assert Portal.Telemetry.account_attributes(%{assigns: %{}}) == %{}
      assert Portal.Telemetry.account_attributes(%{assigns: %{subject: nil}}) == %{}
    end

    test "page view counters accept a signed-in socket" do
      socket = %{view: PortalWeb.Sites, assigns: %{subject: subject(Ecto.UUID.generate())}}

      for event <- [
            [:phoenix, :live_view, :mount, :stop],
            [:phoenix, :live_view, :handle_params, :stop]
          ] do
        assert :ok =
                 Portal.Telemetry.handle_liveview_lifecycle_metric(
                   event,
                   %{duration: 1_000},
                   %{socket: socket, params: %{}, session: %{}, uri: "https://example.com"},
                   @config
                 )
      end
    end
  end

  describe "liveview_metric_attributes/3" do
    for kind <- [:mount, :handle_params] do
      test "puts the account on the #{kind} counter but not its histogram" do
        account_id = Ecto.UUID.generate()

        socket = %{
          view: PortalWeb.Sites,
          transport_pid: self(),
          assigns: %{subject: subject(account_id)}
        }

        assert Portal.Telemetry.liveview_metric_attributes(
                 [:phoenix, :live_view, unquote(kind), :stop],
                 %{socket: socket, params: %{}},
                 @config
               ) == %{
                 counter: %{
                   "live_view" => "PortalWeb.Sites",
                   "node_name" => "test",
                   "account_id" => account_id,
                   "connected" => true
                 },
                 histogram: %{"live_view" => "PortalWeb.Sites", "node_name" => "test"}
               }
      end

      test "leaves the account off a signed-out #{kind}" do
        socket = %{view: PortalWeb.SignUp, transport_pid: self(), assigns: %{}}
        attrs = %{"live_view" => "PortalWeb.SignUp", "node_name" => "test"}

        assert Portal.Telemetry.liveview_metric_attributes(
                 [:phoenix, :live_view, unquote(kind), :stop],
                 %{socket: socket, params: %{}},
                 @config
               ) == %{counter: Map.put(attrs, "connected", true), histogram: attrs}
      end

      test "marks a static #{kind} render as not connected, on the counter only" do
        socket = %{view: PortalWeb.SignUp, transport_pid: nil, assigns: %{}}
        attrs = %{"live_view" => "PortalWeb.SignUp", "node_name" => "test"}

        assert Portal.Telemetry.liveview_metric_attributes(
                 [:phoenix, :live_view, unquote(kind), :stop],
                 %{socket: socket, params: %{}},
                 @config
               ) == %{counter: Map.put(attrs, "connected", false), histogram: attrs}
      end
    end

    test "puts the tab on a LiveView event" do
      attrs = %{
        "live_view" => "PortalWeb.Actors",
        "event" => "change_tab",
        "node_name" => "test",
        "tab" => "groups"
      }

      assert Portal.Telemetry.liveview_metric_attributes(
               [:phoenix, :live_view, :handle_event, :stop],
               %{
                 socket: %{view: PortalWeb.Actors},
                 event: "change_tab",
                 params: %{"tab" => "groups"}
               },
               @config
             ) == %{counter: attrs, histogram: attrs}
    end

    test "puts the tab on a LiveComponent event" do
      attrs = %{
        "component" => "PortalWeb.GettingStarted",
        "event" => "client_tab",
        "node_name" => "test",
        "tab" => "macos"
      }

      assert Portal.Telemetry.liveview_metric_attributes(
               [:phoenix, :live_component, :handle_event, :stop],
               %{
                 component: PortalWeb.GettingStarted,
                 event: "client_tab",
                 params: %{"tab" => "macos"}
               },
               @config
             ) == %{counter: attrs, histogram: attrs}
    end

    test "leaves the tab off an event without one" do
      attrs = %{"live_view" => "PortalWeb.Actors", "event" => "save", "node_name" => "test"}

      assert Portal.Telemetry.liveview_metric_attributes(
               [:phoenix, :live_view, :handle_event, :stop],
               %{socket: %{view: PortalWeb.Actors}, event: "save", params: %{"name" => "x"}},
               @config
             ) == %{counter: attrs, histogram: attrs}
    end
  end

  describe "handle_liveview_event_metric/4" do
    test "returns :ok for a LiveView handle_event" do
      socket = %{view: PortalWeb.SignInLive}

      assert :ok =
               Portal.Telemetry.handle_liveview_event_metric(
                 [:phoenix, :live_view, :handle_event, :stop],
                 %{duration: 2_000},
                 %{socket: socket, event: "save", params: %{}},
                 @config
               )
    end

    test "returns :ok for a LiveComponent handle_event" do
      assert :ok =
               Portal.Telemetry.handle_liveview_event_metric(
                 [:phoenix, :live_component, :handle_event, :stop],
                 %{duration: 1_500},
                 %{component: PortalWeb.Components.ResourceForm, event: "save", params: %{}},
                 @config
               )
    end

    test "returns :ok for tab events from a LiveView and a LiveComponent" do
      assert :ok =
               Portal.Telemetry.handle_liveview_event_metric(
                 [:phoenix, :live_view, :handle_event, :stop],
                 %{duration: 1_000},
                 %{
                   socket: %{view: PortalWeb.Actors},
                   event: "change_tab",
                   params: %{"tab" => "groups"}
                 },
                 @config
               )

      assert :ok =
               Portal.Telemetry.handle_liveview_event_metric(
                 [:phoenix, :live_component, :handle_event, :stop],
                 %{duration: 1_000},
                 %{
                   component: PortalWeb.GettingStarted,
                   event: "client_tab",
                   params: %{"tab" => "macos"}
                 },
                 @config
               )
    end
  end

  describe "event_tab_attributes/1" do
    test "tags a known tab" do
      assert Portal.Telemetry.event_tab_attributes(%{"tab" => "groups"}) == %{"tab" => "groups"}
    end

    test "records an unknown or non-string tab as other" do
      assert Portal.Telemetry.event_tab_attributes(%{"tab" => "<script>"}) == %{"tab" => "other"}

      assert Portal.Telemetry.event_tab_attributes(%{"tab" => String.duplicate("a", 500)}) == %{
               "tab" => "other"
             }

      assert Portal.Telemetry.event_tab_attributes(%{"tab" => %{"nested" => "groups"}}) == %{
               "tab" => "other"
             }
    end

    test "adds nothing when the event has no tab" do
      assert Portal.Telemetry.event_tab_attributes(%{"id" => "123"}) == %{}
      assert Portal.Telemetry.event_tab_attributes(%{}) == %{}
      assert Portal.Telemetry.event_tab_attributes(nil) == %{}
    end

    # Tabs named in templates are the common case; dynamic tab lists (Getting
    # started, setup instructions) are covered by the allowlist directly.
    test "knows every tab named in a portal template" do
      tabs =
        Path.expand("../../lib/portal_web/**/*.ex", __DIR__)
        |> Path.wildcard()
        |> Enum.flat_map(fn path ->
          Regex.scan(~r/(?:phx-value-tab|\btab)="([^"]+)"/, File.read!(path),
            capture: :all_but_first
          )
        end)
        |> List.flatten()
        |> Enum.uniq()

      assert tabs != []

      for tab <- tabs do
        assert Portal.Telemetry.event_tab_attributes(%{"tab" => tab}) == %{"tab" => tab},
               "tab #{inspect(tab)} is used in a template but missing from Portal.Telemetry's @event_tabs"
      end
    end
  end

  describe "handle_channel_metric/4" do
    test "returns :ok for a channel join" do
      socket = %{channel: PortalAPI.Client.Channel, transport: :websocket}

      assert :ok =
               Portal.Telemetry.handle_channel_metric(
                 [:phoenix, :channel_joined],
                 %{duration: 5_000},
                 %{socket: socket, result: :ok, params: %{}},
                 @config
               )
    end

    test "returns :ok for a channel message" do
      socket = %{channel: PortalAPI.Client.Channel, transport: :websocket}

      assert :ok =
               Portal.Telemetry.handle_channel_metric(
                 [:phoenix, :channel_handled_in],
                 %{duration: 1_000},
                 %{socket: socket, event: "update_resource", params: %{}, ref: "1"},
                 @config
               )
    end
  end

  describe "authorization_granted/2" do
    setup do
      test_pid = self()
      handler_id = "test-authorization-granted-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :authorization, :granted],
        fn _event, measurements, metadata, _config ->
          # The handler is attached globally, so other async tests emitting the
          # same event land in this mailbox too. Tag with the emitting pid so
          # each test can ignore them.
          send(test_pid, {:authorization_granted, self(), measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      %{test_pid: test_pid}
    end

    test "emits the event with a count of one", %{test_pid: test_pid} do
      assert :ok =
               Portal.Telemetry.authorization_granted(:gateway,
                 iceless_feature_enabled: true,
                 initiator_iceless_capable: true,
                 receiver_iceless_capable: true
               )

      assert_receive {:authorization_granted, ^test_pid, measurements, metadata}

      assert measurements == %{count: 1}

      assert metadata == %{
               receiver: :gateway,
               iceless_feature_enabled: true,
               initiator_iceless_capable: true,
               receiver_iceless_capable: true
             }
    end

    test "keeps the three iceless inputs apart", %{test_pid: test_pid} do
      assert :ok =
               Portal.Telemetry.authorization_granted(:client,
                 iceless_feature_enabled: false,
                 initiator_iceless_capable: true,
                 receiver_iceless_capable: false
               )

      assert_receive {:authorization_granted, ^test_pid, _measurements, metadata}

      assert metadata == %{
               receiver: :client,
               iceless_feature_enabled: false,
               initiator_iceless_capable: true,
               receiver_iceless_capable: false
             }
    end

    test "coerces non-boolean inputs so callers can pass assigns as-is", %{test_pid: test_pid} do
      assert :ok =
               Portal.Telemetry.authorization_granted(:gateway,
                 iceless_feature_enabled: nil,
                 initiator_iceless_capable: "yes",
                 receiver_iceless_capable: true
               )

      assert_receive {:authorization_granted, ^test_pid, _measurements, metadata}

      assert metadata.iceless_feature_enabled == false
      assert metadata.initiator_iceless_capable == false
      assert metadata.receiver_iceless_capable == true
    end

    test "raises when an iceless input is missing" do
      assert_raise KeyError, fn ->
        Portal.Telemetry.authorization_granted(:gateway,
          iceless_feature_enabled: true,
          initiator_iceless_capable: true
        )
      end
    end
  end

  describe "handle_authorization_metric/4" do
    test "returns :ok for an ICE-less authorization" do
      assert :ok =
               Portal.Telemetry.handle_authorization_metric(
                 [:portal, :authorization, :granted],
                 %{count: 1},
                 %{
                   receiver: :gateway,
                   iceless_feature_enabled: true,
                   initiator_iceless_capable: true,
                   receiver_iceless_capable: true
                 },
                 @config
               )
    end

    test "returns :ok when the account feature flag is off" do
      assert :ok =
               Portal.Telemetry.handle_authorization_metric(
                 [:portal, :authorization, :granted],
                 %{count: 1},
                 %{
                   receiver: :client,
                   iceless_feature_enabled: false,
                   initiator_iceless_capable: true,
                   receiver_iceless_capable: true
                 },
                 @config
               )
    end
  end

  describe "ice_candidates_received/2 and ice_candidates_dropped/3" do
    setup do
      test_pid = self()
      handler_id = "test-ice-candidates-#{System.unique_integer([:positive])}"

      :telemetry.attach_many(
        handler_id,
        [[:portal, :ice_candidates, :received], [:portal, :ice_candidates, :dropped]],
        fn event, measurements, metadata, _config ->
          send(test_pid, {event, self(), measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      %{test_pid: test_pid}
    end

    test "emits the number of candidates in a message", %{test_pid: test_pid} do
      assert :ok = Portal.Telemetry.ice_candidates_received(:gateway, 3)

      assert_receive {[:portal, :ice_candidates, :received], ^test_pid, %{count: 3},
                      %{sender: :gateway}}
    end

    test "emits dropped candidates with the reason", %{test_pid: test_pid} do
      assert :ok = Portal.Telemetry.ice_candidates_dropped(:client, :unauthorized, 2)

      assert_receive {[:portal, :ice_candidates, :dropped], ^test_pid, %{count: 2},
                      %{sender: :client, reason: :unauthorized}}
    end

    test "emits nothing when no candidates were dropped", %{test_pid: test_pid} do
      assert :ok = Portal.Telemetry.ice_candidates_dropped(:client, :oversized, 0)

      refute_receive {[:portal, :ice_candidates, :dropped], ^test_pid, _, _}
    end
  end

  describe "flow_log_upload_denied/2" do
    test "emits the bucket and the reporter role" do
      test_pid = self()
      handler_id = "test-flow-logs-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :flow_logs, :upload_denied],
        fn event, measurements, metadata, _config ->
          send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok = Portal.Telemetry.flow_log_upload_denied(:account, :responder)

      assert_receive {[:portal, :flow_logs, :upload_denied], %{count: 1},
                      %{bucket: :account, role: :responder}}
    end

    test "accepts an IP denial only with an unknown role" do
      assert :ok = Portal.Telemetry.flow_log_upload_denied(:ip, :unknown)

      assert_raise FunctionClauseError, fn ->
        Portal.Telemetry.flow_log_upload_denied(:ip, :initiator)
      end

      assert_raise FunctionClauseError, fn ->
        Portal.Telemetry.flow_log_upload_denied(:device, :unknown)
      end
    end
  end

  describe "flow_log_upload_unauthorized/1" do
    test "emits the reason" do
      test_pid = self()
      handler_id = "test-flow-logs-unauthorized-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :flow_logs, :upload_unauthorized],
        fn event, measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok = Portal.Telemetry.flow_log_upload_unauthorized(:unknown_account)

      assert_receive {[:portal, :flow_logs, :upload_unauthorized], %{count: 1},
                      %{reason: :unknown_account}}
    end
  end

  describe "getting_started_auto_opened/0" do
    test "emits a count of one" do
      test_pid = self()
      handler_id = "test-getting-started-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:portal, :getting_started, :auto_opened],
        fn event, measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      assert :ok = Portal.Telemetry.getting_started_auto_opened()

      assert_receive {[:portal, :getting_started, :auto_opened], %{count: 1}, %{}}
    end
  end

  describe "handle_getting_started_metric/4" do
    test "returns :ok for an automatic open" do
      assert :ok =
               Portal.Telemetry.handle_getting_started_metric(
                 [:portal, :getting_started, :auto_opened],
                 %{count: 1},
                 %{},
                 @config
               )
    end
  end

  describe "handle_flow_log_metric/4" do
    test "returns :ok for an unauthorized upload" do
      assert :ok =
               Portal.Telemetry.handle_flow_log_metric(
                 [:portal, :flow_logs, :upload_unauthorized],
                 %{count: 1},
                 %{reason: :expired},
                 @config
               )
    end

    test "returns :ok for a denied upload" do
      assert :ok =
               Portal.Telemetry.handle_flow_log_metric(
                 [:portal, :flow_logs, :upload_denied],
                 %{count: 1},
                 %{bucket: :device, role: :initiator},
                 @config
               )
    end
  end

  describe "handle_http_metric/4 for crashed requests" do
    test "returns :ok for a server error, a client error and an exit" do
      for exception <- [
            %RuntimeError{message: "boom"},
            %Phoenix.NotAcceptableError{message: "no", accepts: []},
            :killed
          ] do
        assert :ok =
                 Portal.Telemetry.handle_http_metric(
                   [:bandit, :request, :exception],
                   %{},
                   %{exception: exception},
                   @config
                 )
      end
    end
  end

  describe "handle_job_metric/4" do
    test "returns :ok for finished and failed jobs" do
      for {event, state} <- [stop: :success, stop: :snoozed, exception: :discard] do
        assert :ok =
                 Portal.Telemetry.handle_job_metric(
                   [:oban, :job, event],
                   %{duration: 1_000_000, queue_time: 500_000},
                   %{job: %Oban.Job{worker: "Portal.SomeWorker", queue: "default"}, state: state},
                   @config
                 )
      end
    end
  end

  describe "handle_db_metric/4 for failed queries" do
    test "returns :ok for every kind of error" do
      for error <- [
            %Postgrex.Error{postgres: %{code: :unique_violation, pg_code: "23505"}},
            %DBConnection.ConnectionError{message: "timeout"}
          ] do
        assert :ok =
                 Portal.Telemetry.handle_db_metric(
                   [:portal, :repo, :job, :query],
                   %{total_time: 1_000_000},
                   %{result: {:error, error}, query: "INSERT INTO x", source: nil},
                   @config
                 )
      end
    end

    test "tells rejected data apart from a failing database" do
      type = &Portal.Telemetry.db_error_type/1

      assert type.(%Postgrex.Error{postgres: %{code: :unique_violation, pg_code: "23505"}}) ==
               "rejected_data"

      assert type.(%Postgrex.Error{postgres: %{code: :disk_full, pg_code: "53100"}}) ==
               "disk_full"

      assert type.(%DBConnection.ConnectionError{message: "timeout"}) == "connection"
      assert type.(:closed) == "other"
    end

    test "names only known operations" do
      assert Portal.Telemetry.db_operation("INSERT INTO x VALUES ($1)") == "insert"
      assert Portal.Telemetry.db_operation("  select 1") == "select"
      assert Portal.Telemetry.db_operation("WITH x AS (SELECT 1) DELETE FROM y") == "other"
      assert Portal.Telemetry.db_operation("begin") == "other"
    end
  end

  describe "missing_cluster_nodes/2" do
    test "counts expected nodes that are not connected" do
      config = [adapter_config: [node_count: 5]]
      assert Portal.Telemetry.missing_cluster_nodes(config, [:a@test]) == [3]
      assert Portal.Telemetry.missing_cluster_nodes(config, List.duplicate(:a@test, 6)) == [0]
    end

    test "reports nothing without an expected count" do
      assert Portal.Telemetry.missing_cluster_nodes([adapter_config: []], []) == []
      assert Portal.Telemetry.missing_cluster_nodes([adapter: nil], []) == []
    end
  end

  describe "handle_ice_candidates_metric/4" do
    test "returns :ok for a received event" do
      assert :ok =
               Portal.Telemetry.handle_ice_candidates_metric(
                 [:portal, :ice_candidates, :received],
                 %{count: 4},
                 %{sender: :client},
                 @config
               )
    end

    test "returns :ok for a dropped event" do
      assert :ok =
               Portal.Telemetry.handle_ice_candidates_metric(
                 [:portal, :ice_candidates, :dropped],
                 %{count: 1},
                 %{sender: :gateway, reason: :unauthorized},
                 @config
               )
    end
  end

  defp metric_names do
    Enum.map(Portal.Telemetry.metrics(), & &1.name)
  end

  defp subject(account_id) do
    %Portal.Authentication.Subject{
      actor: nil,
      account: %Portal.Account{id: account_id},
      credential: nil,
      expires_at: nil,
      context: nil
    }
  end

  defp attach_handler(%{event: event}) do
    test_pid = self()
    handler_id = "test-#{inspect(event)}-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      event,
      fn event, measurements, _meta, _config -> send(test_pid, {event, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end
end
