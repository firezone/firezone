defmodule PortalWeb.Settings.LogSinksTest do
  use PortalWeb.ConnCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Phoenix.LiveViewTest
  import Portal.AccountFixtures
  import Portal.ActorFixtures
  import Portal.LogSinkFixtures

  alias Portal.LogSinkCursor
  alias Portal.Splunk

  setup do
    account = account_fixture(features: %{log_sinks: true})
    actor = admin_actor_fixture(account: account)
    %{account: account, actor: actor}
  end

  defp reload_sink(sink) do
    Repo.get_by!(Splunk.LogSink, account_id: sink.account_id, id: sink.id)
  end

  # The Sentinel tenant has no input; it only ever arrives from the admin
  # consent tenant proof.
  defp verify_sentinel_tenant(lv, tenant_id) do
    lv |> element("#sentinel-consent-link") |> render_click()
    assert_push_event(lv, "open_url", %{url: consent_url})

    {:ok, %{verification_ref: verification_ref}} =
      consent_url
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("state")
      |> PortalWeb.OIDC.verify_verification_state()

    send(lv.pid, {:sentinel_log_sink_complete, tenant_id, verification_ref})
    render(lv)

    tenant_id
  end

  defp maybe_verify_tenant(lv, "sentinel"), do: verify_sentinel_tenant(lv, Ecto.UUID.generate())
  defp maybe_verify_tenant(_lv, _type), do: :ok

  defp sink_fixture(sink_type, attrs) do
    apply(Portal.LogSinkFixtures, sink_type.fixture, [attrs])
  end

  defp name_field_error(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s([data-validation-error-for="log_sink[name]"]))
    |> Floki.text()
  end

  defp form_error_count(html, field) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s([data-validation-error-for="log_sink[#{field}]"]))
    |> length()
  end

  # Changes one field the way a browser does: inputs the admin has not touched
  # carry an _unused_ marker, which keeps their errors hidden.
  defp change_field(lv, sink, target, params, untouched) do
    params =
      untouched
      |> Enum.reduce(params, &Map.put(&2, "_unused_#{&1}", ""))
      |> Map.put_new("enabled_streams", sink.enabled_streams)

    render_change(lv, "validate", %{"_target" => ["log_sink", target], "log_sink" => params})
  end

  defp submit_button_disabled?(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("button[form=log-sink-form][type=submit]")
    |> Floki.attribute("disabled")
    |> Enum.any?()
  end

  defp open_sink_actions(lv, sink_id) do
    lv
    |> element("button[phx-click='toggle_sink_actions'][phx-value-id='#{sink_id}']")
    |> render_click()
  end

  defp request_confirm(lv, action, sink_id) do
    open_sink_actions(lv, sink_id)

    lv
    |> element(
      "button[phx-click='request_confirm'][phx-value-action='#{action}'][phx-value-id='#{sink_id}']"
    )
    |> render_click()
  end

  defp has_sink_action_button?(html, action, sink_id) do
    html
    |> Floki.parse_fragment!()
    |> Floki.find(
      "button[phx-click='request_confirm'][phx-value-action='#{action}'][phx-value-id='#{sink_id}']"
    )
    |> Enum.any?()
  end

  describe "unauthorized" do
    test "redirects to sign-in when not authenticated", %{conn: conn, account: account} do
      path = ~p"/#{account}/settings/log_sinks"

      assert live(conn, path) ==
               {:error,
                {:redirect,
                 %{
                   to: ~p"/#{account}/sign_in?#{%{redirect_to: path}}",
                   flash: %{"error" => "You must sign in to access that page."}
                 }}}
    end
  end

  describe "index" do
    test "loads the log sinks only after the socket connects", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      conn = authorize_conn(conn, actor)

      static = conn |> get(~p"/#{account}/settings/log_sinks") |> html_response(200)
      assert static =~ ~s(id="log-sinks-skeleton")
      refute static =~ "No log sinks yet"

      {:ok, _lv, html} = live(conn, ~p"/#{account}/settings/log_sinks")
      assert html =~ "No log sinks yet"
      refute html =~ ~s(id="log-sinks-skeleton")
    end

    test "renders empty state when no log sinks exist", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      assert html =~ "Log Sinks"
      assert html =~ "No log sinks yet"
      assert html =~ "Add a log sink"
    end

    test "renders log sinks with status and delivery stats", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink =
        splunk_log_sink_fixture(
          account: account,
          name: "SOC Splunk",
          retroactive: true
        )

      now = DateTime.utc_now()

      Repo.insert_all(LogSinkCursor, [
        %{
          account_id: account.id,
          log_sink_id: sink.id,
          stream: :session,
          phase: :live,
          cursor: 100,
          synced_count: 42,
          last_synced_at: now,
          inserted_at: now,
          updated_at: now
        },
        %{
          account_id: account.id,
          log_sink_id: sink.id,
          stream: :session,
          phase: :backfill,
          cursor: 50,
          until_seq: 100,
          synced_count: 50,
          backfill_total: 100,
          inserted_at: now,
          updated_at: now
        }
      ])

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      assert html =~ "SOC Splunk"
      assert html =~ "Active"
      assert html =~ "92"
      assert html =~ "50%"
    end

    test "renders error status for sinks disabled by delivery errors", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      splunk_log_sink_fixture(
        account: account,
        is_disabled: true,
        disabled_reason: "Sync error",
        error_message: "Splunk HEC returned HTTP 403: Invalid token",
        errored_at: DateTime.utc_now()
      )

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      assert html =~ "Error"
      assert html =~ "Invalid token"
      assert html =~ "Edit and Save this log sink to enable it."
    end

    test "shows upgrade prompt when the feature is disabled", %{conn: conn} do
      account = account_fixture(features: %{log_sinks: false})
      actor = admin_actor_fixture(account: account)

      {:ok, _lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      assert html =~ "Upgrade to Unlock"
      refute html =~ "No log sinks yet"
    end
  end

  describe "create" do
    test "creates a Splunk log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/new")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Splunk",
            collector_url: "https://http-inputs-acme.splunkcloud.com/services/collector/event",
            hec_token: "test-hec-token",
            enabled_streams: ["", "session", "flow"],
            retroactive: "true"
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Splunk.LogSink, account_id: account.id, name: "SOC Splunk")
      assert sink.collector_url == "https://http-inputs-acme.splunkcloud.com"
      assert sink.hec_token == "test-hec-token"
      assert sink.enabled_streams == [:session, :flow]
      assert sink.retroactive

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :splunk
    end

    test "creates a Datadog log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/datadog/new")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Datadog",
            site: "datadoghq.eu",
            api_key: "dd-test-key",
            tags: " env:dev , team:secops ",
            enabled_streams: ["", "change"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.Datadog.LogSink, account_id: account.id)
      assert sink.name == "SOC Datadog"
      assert sink.site == "datadoghq.eu"
      assert sink.api_key == "dd-test-key"
      assert sink.tags == "env:dev,team:secops"
      assert sink.enabled_streams == [:change]

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :datadog
    end

    test "tags longer than the column used to hold are still accepted", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/datadog/new")

      # Two individually valid tags totalling over 255 chars overflowed the
      # previous varchar(255) column after passing per-tag validation.
      long_tags = "env:#{String.duplicate("a", 150)},team:#{String.duplicate("b", 150)}"

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Datadog",
            site: "datadoghq.eu",
            api_key: "dd-test-key",
            tags: long_tags,
            enabled_streams: ["", "change"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.Datadog.LogSink, account_id: account.id)
      assert sink.tags == long_tags
    end

    test "tags over the 2000 character cap render a validation error", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/datadog/new")

      long_tags = Enum.map_join(1..11, ",", fn i -> "tag#{i}:#{String.duplicate("a", 190)}" end)

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Datadog",
            site: "datadoghq.eu",
            api_key: "dd-test-key",
            tags: long_tags,
            enabled_streams: ["", "change"]
          }
        )

      render_change(form)
      html = render_submit(form)

      assert html =~ "should be at most 2000 character"
      refute Repo.get_by(Portal.Datadog.LogSink, account_id: account.id)
    end

    test "creates a New Relic log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/newrelic/new")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC New Relic",
            region: "EU",
            license_key: "nr-test-key",
            enabled_streams: ["", "session"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.NewRelic.LogSink, account_id: account.id)
      assert sink.name == "SOC New Relic"
      assert sink.region == "EU"
      assert sink.license_key == "nr-test-key"
      assert sink.enabled_streams == [:session]

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :newrelic
    end

    test "creates an Elastic log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/elastic/new")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Elastic",
            endpoint_url: "https://acme.es.us-east-1.aws.elastic-cloud.com/_bulk",
            api_key: "es-test-key",
            data_stream: "logs-firezone-default",
            enabled_streams: ["", "session"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.Elastic.LogSink, account_id: account.id)
      assert sink.name == "SOC Elastic"
      assert sink.endpoint_url == "https://acme.es.us-east-1.aws.elastic-cloud.com"
      assert sink.api_key == "es-test-key"
      assert sink.data_stream == "logs-firezone-default"

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :elastic
    end

    test "creates a Microsoft Sentinel log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      tenant_id = verify_sentinel_tenant(lv, Ecto.UUID.generate())

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Sentinel",
            ingestion_endpoint: "https://dce.eastus-1.ingest.monitor.azure.com/",
            dcr_immutable_id: "dcr-0123456789abcdef0123456789abcdef",
            stream_name: "Custom-FirezoneLogs_CL",
            enabled_streams: ["", "session"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.Sentinel.LogSink, account_id: account.id)
      assert sink.name == "SOC Sentinel"
      assert sink.tenant_id == tenant_id
      assert sink.ingestion_endpoint == "https://dce.eastus-1.ingest.monitor.azure.com"
      assert sink.dcr_immutable_id == "dcr-0123456789abcdef0123456789abcdef"
      assert sink.stream_name == "Custom-FirezoneLogs_CL"
      assert sink.enabled_streams == [:session]

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :sentinel
    end

    test "opens the Sentinel admin consent link for the entered tenant", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      assert html =~ "Monitoring Metrics Publisher"

      lv |> element("#sentinel-consent-link") |> render_click()
      assert_push_event(lv, "open_url", %{url: consent_url})

      assert consent_url =~
               "https://login.microsoftonline.com/organizations/v2.0/adminconsent?"

      params = consent_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert params["client_id"] == "test_sentinel_client_id"
      assert params["redirect_uri"] == url(~p"/auth/sentinel/consent")
      assert params["scope"] == "https://graph.microsoft.com/.default"

      assert {:ok, %{type: "sentinel-log-sink", verification_ref: verification_ref}} =
               PortalWeb.OIDC.verify_verification_state(params["state"])

      tenant_id = Ecto.UUID.generate()
      send(lv.pid, {:sentinel_log_sink_complete, tenant_id, verification_ref})

      assert render(lv) =~ tenant_id
    end

    test "ignores a consent result for a stale verification", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      lv |> element("#sentinel-consent-link") |> render_click()
      assert_push_event(lv, "open_url", %{url: _consent_url})

      tenant_id = Ecto.UUID.generate()
      send(lv.pid, {:sentinel_log_sink_complete, tenant_id, Ecto.UUID.generate()})

      refute render(lv) =~ tenant_id
    end

    test "renders the Sentinel setup tabs with prefilled snippets", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      assert html =~ "/downloads/firezone-sentinel-sample.json"
      assert html =~ "New custom log (DCR-based)"

      sample_conn = get(conn, ~p"/downloads/firezone-sentinel-sample.json")
      assert [record | _] = JSON.decode!(sample_conn.resp_body)
      assert Map.keys(record) == ["Firezone", "Message", "Stream", "TimeGenerated"]

      html =
        lv
        |> element("button[phx-value-tab=cli]")
        |> render_click()

      assert html =~ "az monitor data-collection rule create"
      assert html =~ "az ad sp show --id test_sentinel_client_id"

      html =
        lv
        |> element("button[phx-value-tab=terraform]")
        |> render_click()

      assert html =~ "azurerm_monitor_data_collection_rule"
      assert html =~ "azuread_service_principal"
      assert html =~ "test_sentinel_client_id"
    end

    test "renders validation errors for an invalid DCR immutable ID", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC Sentinel",
            ingestion_endpoint: "https://dce.eastus-1.ingest.monitor.azure.com",
            dcr_immutable_id: "not-a-dcr-id"
          }
        )
        |> render_change()

      assert html =~ "must look like dcr-"

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{ingestion_endpoint: "https://attacker.example.com"}
        )
        |> render_change()

      assert html =~ "must be an Azure Monitor endpoint"
      assert Repo.all(Portal.Sentinel.LogSink) == []
    end

    test "renders the S3 setup tabs with prefilled snippets", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/s3/new")

      assert html =~ "Custom trust policy"
      assert html =~ "s3:PutObject"

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{bucket: "acme-logs", key_prefix: "firezone/logs"}
        )
        |> render_change()

      assert html =~ "arn:aws:s3:::acme-logs/firezone/logs/*"

      html =
        lv
        |> element("button[phx-value-tab=cli]")
        |> render_click()

      assert html =~ "aws iam create-role"
      assert html =~ "arn:aws:iam::123456789012:root"
      assert html =~ "acme-logs"
      assert html =~ "$BUCKET/firezone/logs/*"

      html =
        lv
        |> element("button[phx-value-tab=terraform]")
        |> render_click()

      assert html =~ "aws_iam_role_policy"
      assert html =~ "arn:aws:iam::123456789012:root"
      assert html =~ "firezone_logs.arn}/firezone/logs/*"
    end

    test "creates an Amazon S3 log sink with a generated external id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/s3/new")

      assert html =~ "sts:ExternalId"
      assert html =~ "sts:AssumeRole"

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC S3",
            bucket: "acme-firezone-logs",
            region: "us-west-2",
            role_arn: "arn:aws:iam::123456789012:role/firezone-logs",
            key_prefix: "/firezone/logs/",
            enabled_streams: ["", "session"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.S3.LogSink, account_id: account.id)
      assert sink.name == "SOC S3"
      assert sink.bucket == "acme-firezone-logs"
      assert sink.region == "us-west-2"
      assert sink.role_arn == "arn:aws:iam::123456789012:role/firezone-logs"
      assert sink.key_prefix == "firezone/logs"
      assert sink.external_id
      assert html =~ sink.external_id
      assert sink.enabled_streams == [:session]

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :s3
    end

    test "rejects an invalid role ARN", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/s3/new")

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC S3",
            bucket: "acme-firezone-logs",
            region: "us-west-2",
            role_arn: "arn:aws:iam::123:user/not-a-role"
          }
        )
        |> render_change()

      assert html =~ "must be an IAM role ARN"

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{role_arn: "arn:aws-us-gov:iam::123456789012:role/firezone-logs"}
        )
        |> render_change()

      assert html =~ "must be an IAM role ARN"

      html =
        lv
        |> form("#log-sink-form", log_sink: %{bucket: "logs.example.com"})
        |> render_change()

      assert html =~ "must be a valid S3 bucket name"

      html =
        lv
        |> form("#log-sink-form", log_sink: %{key_prefix: "firezone/*"})
        |> render_change()

      assert html =~ "may contain only letters, numbers, dots, underscores"
      assert Repo.all(Portal.S3.LogSink) == []
    end

    test "creates an IBM QRadar log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/qradar/new")

      assert html =~ "HTTP Receiver"
      assert html =~ "Message Pattern"

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC QRadar",
            endpoint_url: "https://qradar.example.com:12469/",
            auth_header: "Bearer test-shared-secret",
            enabled_streams: ["", "session"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.QRadar.LogSink, account_id: account.id)
      assert sink.name == "SOC QRadar"
      assert sink.endpoint_url == "https://qradar.example.com:12469"
      assert sink.auth_header == "Bearer test-shared-secret"
      assert sink.enabled_streams == [:session]

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :qradar
    end

    test "rejects plaintext and private-address QRadar endpoint URLs", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/qradar/new")

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC QRadar",
            endpoint_url: "http://qradar.internal.example:12469"
          }
        )
        |> render_change()

      assert html =~ "only https schemes are supported"

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{endpoint_url: "https://169.254.169.254:12469"}
        )
        |> render_change()

      assert html =~ "must not be a private or reserved IP address"
      assert Repo.all(Portal.QRadar.LogSink) == []
    end

    test "creates an HTTP log sink with its base row", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/http/new")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Webhook",
            endpoint_url: "https://logs.acme.example/firezone/",
            bearer_token: "http-secret-token",
            batch_max_events: "250",
            enabled_streams: ["", "session"]
          }
        )

      render_change(form)
      render_submit(form)

      assert sink = Repo.get_by(Portal.HTTP.LogSink, account_id: account.id)
      assert sink.name == "SOC Webhook"
      assert sink.endpoint_url == "https://logs.acme.example/firezone/"
      assert sink.bearer_token == "http-secret-token"
      assert sink.batch_max_events == 250
      assert sink.enabled_streams == [:session]

      assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
      assert base.type == :http
    end

    test "rejects an insecure, private, or out-of-range HTTP sink", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/http/new")

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC Webhook",
            endpoint_url: "http://logs.acme.example/firezone"
          }
        )
        |> render_change()

      assert html =~ "only https schemes are supported"

      html =
        lv
        |> form("#log-sink-form", log_sink: %{endpoint_url: "https://10.0.0.1/logs"})
        |> render_change()

      assert html =~ "must not be a private or reserved IP address"

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            endpoint_url: "https://logs.acme.example/firezone",
            batch_max_events: "5000"
          }
        )
        |> render_change()

      assert html =~ "is invalid"
      assert Repo.all(Portal.HTTP.LogSink) == []
    end

    test "renders validation errors for an invalid HEC URL", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/new")

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC Splunk",
            collector_url: "not a url",
            hec_token: "test-hec-token"
          }
        )
        |> render_change()

      assert html =~ "is invalid"
      assert Repo.all(Splunk.LogSink) == []
    end

    test "rejects plaintext and private-address HEC URLs", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/new")

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC Splunk",
            collector_url: "http://splunk.internal.example:8088",
            hec_token: "test-hec-token"
          }
        )
        |> render_change()

      assert html =~ "only https schemes are supported"

      html =
        lv
        |> form("#log-sink-form",
          log_sink: %{
            name: "SOC Splunk",
            collector_url: "https://169.254.169.254:8088",
            hec_token: "test-hec-token"
          }
        )
        |> render_change()

      assert html =~ "must not be a private or reserved IP address"
      assert Repo.all(Splunk.LogSink) == []
    end
  end

  describe "edit" do
    test "updates the sink without resubmitting the token", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/#{sink.id}/edit")

      form = form(lv, "#log-sink-form", log_sink: %{name: "Renamed Sink"})
      render_change(form)
      render_submit(form)

      updated = reload_sink(sink)
      assert updated.name == "Renamed Sink"
      assert updated.hec_token == sink.hec_token
    end

    test "keeps the stored token when the box is left blank", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/#{sink.id}/edit")

      form = form(lv, "#log-sink-form", log_sink: %{name: "Renamed Sink", hec_token: ""})
      render_change(form)
      render_submit(form)

      updated = reload_sink(sink)
      assert updated.name == "Renamed Sink"
      assert updated.hec_token == sink.hec_token
    end

    for {type, fixture, secret} <- [
          {"splunk", :splunk_log_sink_fixture, :hec_token},
          {"datadog", :datadog_log_sink_fixture, :api_key},
          {"newrelic", :newrelic_log_sink_fixture, :license_key},
          {"elastic", :elastic_log_sink_fixture, :api_key},
          {"qradar", :qradar_log_sink_fixture, :auth_header},
          {"http", :http_log_sink_fixture, :bearer_token}
        ] do
      test "never renders the stored #{type} #{secret}", %{
        conn: conn,
        account: account,
        actor: actor
      } do
        secret = unquote(secret)
        stored = "stored-secret-#{System.unique_integer([:positive])}"

        sink =
          apply(Portal.LogSinkFixtures, unquote(fixture), [
            %{:account => account, secret => stored}
          ])

        {:ok, lv, html} =
          conn
          |> authorize_conn(actor)
          |> live(~p"/#{account}/settings/log_sinks/#{unquote(type)}/#{sink.id}/edit")

        refute html =~ stored
        assert html =~ "Leave blank to keep the current"

        html =
          lv
          |> form("#log-sink-form", log_sink: %{name: "Renamed Sink"})
          |> render_change()

        refute html =~ stored
      end
    end

    test "resets the token when the HEC URL changes", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/#{sink.id}/edit")

      html =
        change_field(
          lv,
          sink,
          "collector_url",
          %{"collector_url" => "https://attacker.example", "hec_token" => ""},
          ["hec_token"]
        )

      refute html =~ "Leave blank to keep the current value"

      lv
      |> form("#log-sink-form",
        log_sink: %{collector_url: "https://attacker.example", hec_token: ""}
      )
      |> render_submit()

      assert has_element?(
               lv,
               ~s([data-validation-error-for="log_sink[hec_token]"]),
               "Required for the new HEC URL."
             )

      updated = reload_sink(sink)
      assert updated.collector_url == sink.collector_url
      assert updated.hec_token == sink.hec_token
    end

    test "accepts a new HEC URL when the token is entered again", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/#{sink.id}/edit")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{collector_url: "https://new-collector.example", hec_token: sink.hec_token}
        )

      render_change(form)
      render_submit(form)

      updated = reload_sink(sink)
      assert updated.collector_url == "https://new-collector.example"
      assert updated.hec_token == sink.hec_token
    end

    test "resets the API key when the Datadog site changes", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = datadog_log_sink_fixture(account: account, site: "datadoghq.com")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/datadog/#{sink.id}/edit")

      lv
      |> form("#log-sink-form", log_sink: %{site: "datadoghq.eu", api_key: ""})
      |> render_submit()

      assert has_element?(
               lv,
               ~s([data-validation-error-for="log_sink[api_key]"]),
               "Required for the new site."
             )

      updated = Repo.get_by!(Portal.Datadog.LogSink, account_id: account.id, id: sink.id)
      assert updated.site == "datadoghq.com"
      assert updated.api_key == sink.api_key
    end

    test "asks for the bearer token again when the endpoint changes", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = http_log_sink_fixture(account: account)
      assert sink.bearer_token

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/http/#{sink.id}/edit")

      lv
      |> form("#log-sink-form",
        log_sink: %{endpoint_url: "https://new-endpoint.example/ingest", bearer_token: ""}
      )
      |> render_submit()

      assert has_element?(
               lv,
               ~s([data-validation-error-for="log_sink[bearer_token]"]),
               "Enter it again, or remove it, for the new endpoint URL."
             )

      updated = Repo.get_by!(Portal.HTTP.LogSink, account_id: account.id, id: sink.id)
      assert updated.endpoint_url == sink.endpoint_url
      assert updated.bearer_token == sink.bearer_token
    end

    test "removes the bearer token with the endpoint change when asked", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = http_log_sink_fixture(account: account)
      assert sink.bearer_token

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/http/#{sink.id}/edit")

      lv
      |> form("#log-sink-form",
        log_sink: %{
          endpoint_url: "https://new-endpoint.example/ingest",
          bearer_token: "",
          remove_secret: "true"
        }
      )
      |> render_submit()

      updated = Repo.get_by!(Portal.HTTP.LogSink, account_id: account.id, id: sink.id)
      assert updated.endpoint_url == "https://new-endpoint.example/ingest"
      assert updated.bearer_token == nil
    end

    test "removes the stored QRadar header when asked", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = qradar_log_sink_fixture(account: account, auth_header: "Bearer stored")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/qradar/#{sink.id}/edit")

      lv
      |> form("#log-sink-form", log_sink: %{auth_header: "", remove_secret: "true"})
      |> render_submit()

      updated = Repo.get_by!(Portal.QRadar.LogSink, account_id: account.id, id: sink.id)
      assert updated.auth_header == nil
      assert updated.endpoint_url == sink.endpoint_url
    end

    test "offers no removal when no header is stored", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = qradar_log_sink_fixture(account: account, auth_header: nil)

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/qradar/#{sink.id}/edit")

      refute html =~ "Remove the current header"

      lv
      |> form("#log-sink-form",
        log_sink: %{endpoint_url: "https://new-qradar.example:12469", auth_header: ""}
      )
      |> render_submit()

      updated = Repo.get_by!(Portal.QRadar.LogSink, account_id: account.id, id: sink.id)
      assert updated.endpoint_url == "https://new-qradar.example:12469"
      assert updated.auth_header == nil
    end

    test "editing an Amazon S3 sink keeps its external id", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = s3_log_sink_fixture(account: account)

      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/s3/#{sink.id}/edit")

      assert html =~ sink.external_id

      form = form(lv, "#log-sink-form", log_sink: %{name: "Renamed S3 Sink"})
      render_change(form)
      render_submit(form)

      updated = Repo.get_by!(Portal.S3.LogSink, account_id: account.id, id: sink.id)
      assert updated.name == "Renamed S3 Sink"
      assert updated.external_id == sink.external_id
    end

    test "saving a sink disabled by a delivery error unchanged re-enables it", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink =
        splunk_log_sink_fixture(
          account: account,
          is_disabled: true,
          disabled_reason: "Sync error",
          error_message: "Splunk HEC returned HTTP 403: Invalid token",
          errored_at: DateTime.utc_now()
        )

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/#{sink.id}/edit")

      refute has_element?(lv, "button[type=submit][disabled]")

      lv
      |> form("#log-sink-form")
      |> render_submit()

      updated = reload_sink(sink)
      refute updated.is_disabled
      refute updated.disabled_reason
      refute updated.error_message
      refute updated.errored_at
      assert updated.hec_token == sink.hec_token
    end
  end

  describe "actions" do
    test "deletes the sink and everything under it", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = splunk_log_sink_fixture(account: account)
      now = DateTime.utc_now()

      Repo.insert_all(LogSinkCursor, [
        %{
          account_id: account.id,
          log_sink_id: sink.id,
          stream: :session,
          phase: :live,
          cursor: 0,
          inserted_at: now,
          updated_at: now
        }
      ])

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      html = request_confirm(lv, "delete", sink.id)
      assert html =~ "Delete this log sink?"

      lv
      |> element("button[phx-click='delete_sink'][phx-value-id='#{sink.id}']")
      |> render_click()

      assert Repo.all(Splunk.LogSink) == []
      assert Repo.all(Portal.LogSink) == []
      assert Repo.all(LogSinkCursor) == []
    end

    test "disables and re-enables a sink", %{conn: conn, account: account, actor: actor} do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      html = request_confirm(lv, "toggle", sink.id)
      assert html =~ "Disable this log sink?"

      lv
      |> element("button[phx-click='toggle_sink'][phx-value-id='#{sink.id}']")
      |> render_click()

      updated = reload_sink(sink)
      assert updated.is_disabled
      assert updated.disabled_reason == "Disabled by admin"

      html = request_confirm(lv, "toggle", sink.id)
      assert html =~ "Enable this log sink?"

      lv
      |> element("button[phx-click='toggle_sink'][phx-value-id='#{sink.id}']")
      |> render_click()

      updated = reload_sink(sink)
      refute updated.is_disabled
      refute updated.disabled_reason
    end

    test "an error-disabled sink has no enable action", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink =
        splunk_log_sink_fixture(
          account: account,
          is_disabled: true,
          disabled_reason: "Sync error",
          error_message: "Splunk HEC returned HTTP 403: Invalid token (code 4)",
          errored_at: DateTime.utc_now()
        )

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      html = open_sink_actions(lv, sink.id)

      refute has_sink_action_button?(html, "toggle", sink.id)
      assert has_sink_action_button?(html, "delete", sink.id)
    end

    test "cancelling a confirmation keeps the sink", %{conn: conn, account: account, actor: actor} do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      for action <- ["delete", "toggle"] do
        request_confirm(lv, action, sink.id)

        html =
          lv
          |> element("button[phx-click='cancel_confirm']")
          |> render_click()

        refute html =~ "this log sink?"
        assert html =~ sink.name
      end

      updated = reload_sink(sink)
      refute updated.is_disabled
    end

    test "confirming one sink does not affect other rows", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sink = splunk_log_sink_fixture(account: account)
      other = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      html = request_confirm(lv, "delete", sink.id)

      assert has_element?(lv, "button[phx-click='delete_sink'][phx-value-id='#{sink.id}']")
      refute has_element?(lv, "button[phx-click='delete_sink'][phx-value-id='#{other.id}']")
      assert html =~ other.name
    end

    test "deliver now enqueues a sync job", %{conn: conn, account: account, actor: actor} do
      sink = splunk_log_sink_fixture(account: account)

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      open_sink_actions(lv, sink.id)

      lv
      |> element("button[phx-click='sync_sink'][phx-value-id='#{sink.id}']")
      |> render_click()

      assert_enqueued(
        worker: Splunk.Sync,
        args: %{account_id: sink.account_id, log_sink_id: sink.id}
      )
    end

    test "deliver now rejects sinks from other accounts", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      other_sink = splunk_log_sink_fixture()

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks")

      html = render_click(lv, "sync_sink", %{"id" => other_sink.id})

      assert html =~ "Failed to queue log sink delivery."
      refute_enqueued(worker: Splunk.Sync)
    end
  end

  describe "submit errors" do
    @sink_types [
      %{
        type: "splunk",
        base_type: :splunk,
        schema: Portal.Splunk.LogSink,
        fixture: :splunk_log_sink_fixture,
        label: "Splunk",
        params: %{
          collector_url: "https://http-inputs-acme.splunkcloud.com/services/collector/event",
          hec_token: "test-hec-token",
          enabled_streams: ["", "session"]
        }
      },
      %{
        type: "datadog",
        base_type: :datadog,
        schema: Portal.Datadog.LogSink,
        fixture: :datadog_log_sink_fixture,
        label: "Datadog",
        params: %{
          site: "datadoghq.eu",
          api_key: "dd-test-key",
          enabled_streams: ["", "change"]
        }
      },
      %{
        type: "newrelic",
        base_type: :newrelic,
        schema: Portal.NewRelic.LogSink,
        fixture: :newrelic_log_sink_fixture,
        label: "New Relic",
        params: %{
          region: "EU",
          license_key: "nr-test-key",
          enabled_streams: ["", "session"]
        }
      },
      %{
        type: "elastic",
        base_type: :elastic,
        schema: Portal.Elastic.LogSink,
        fixture: :elastic_log_sink_fixture,
        label: "Elastic",
        params: %{
          endpoint_url: "https://acme.es.us-east-1.aws.elastic-cloud.com/_bulk",
          api_key: "es-test-key",
          data_stream: "logs-firezone-default",
          enabled_streams: ["", "session"]
        }
      },
      %{
        type: "sentinel",
        base_type: :sentinel,
        schema: Portal.Sentinel.LogSink,
        fixture: :sentinel_log_sink_fixture,
        label: "Microsoft Sentinel",
        params: %{
          ingestion_endpoint: "https://dce.eastus-1.ingest.monitor.azure.com/",
          dcr_immutable_id: "dcr-0123456789abcdef0123456789abcdef",
          stream_name: "Custom-FirezoneLogs_CL",
          enabled_streams: ["", "session"]
        }
      },
      %{
        type: "s3",
        base_type: :s3,
        schema: Portal.S3.LogSink,
        fixture: :s3_log_sink_fixture,
        label: "S3",
        params: %{
          bucket: "acme-firezone-logs",
          region: "us-west-2",
          role_arn: "arn:aws:iam::123456789012:role/firezone-logs",
          enabled_streams: ["", "session"]
        }
      },
      %{
        type: "qradar",
        base_type: :qradar,
        schema: Portal.QRadar.LogSink,
        fixture: :qradar_log_sink_fixture,
        label: "QRadar",
        params: %{
          endpoint_url: "https://qradar.example.com:12469/",
          auth_header: "Bearer test-shared-secret",
          enabled_streams: ["", "session"]
        }
      },
      %{
        type: "http",
        base_type: :http,
        schema: Portal.HTTP.LogSink,
        fixture: :http_log_sink_fixture,
        label: "HTTP",
        params: %{
          endpoint_url: "https://logs.acme.example/firezone/",
          bearer_token: "http-secret-token",
          batch_max_events: "250",
          enabled_streams: ["", "session"]
        }
      }
    ]

    for sink_type <- @sink_types do
      @sink_type sink_type

      test "#{sink_type.label}: a duplicate name is reported on the form and in a flash", %{
        conn: conn,
        account: account,
        actor: actor
      } do
        taken = "Taken #{@sink_type.label}"
        sink_fixture(@sink_type, account: account, name: taken)

        {:ok, lv, _html} =
          conn
          |> authorize_conn(actor)
          |> live(~p"/#{account}/settings/log_sinks/#{@sink_type.type}/new")

        maybe_verify_tenant(lv, @sink_type.type)

        form = form(lv, "#log-sink-form", log_sink: Map.put(@sink_type.params, :name, taken))

        render_change(form)
        html = render_submit(form)

        assert html =~ "with this name already exists"
        assert form_error_count(html, "name") == 1
        assert html =~ "Errors prevented this form from being saved"
        assert submit_button_disabled?(html)
        assert Repo.aggregate(@sink_type.schema, :count) == 1
      end

      test "#{sink_type.label}: renaming after a rejected submit saves the sink", %{
        conn: conn,
        account: account,
        actor: actor
      } do
        taken = "Taken #{@sink_type.label}"
        sink_fixture(@sink_type, account: account, name: taken)

        {:ok, lv, _html} =
          conn
          |> authorize_conn(actor)
          |> live(~p"/#{account}/settings/log_sinks/#{@sink_type.type}/new")

        maybe_verify_tenant(lv, @sink_type.type)

        form = form(lv, "#log-sink-form", log_sink: Map.put(@sink_type.params, :name, taken))
        render_change(form)
        render_submit(form)

        free = "Free #{@sink_type.label}"
        retry = form(lv, "#log-sink-form", log_sink: Map.put(@sink_type.params, :name, free))
        render_change(retry)
        render_submit(retry)

        assert sink = Repo.get_by(@sink_type.schema, account_id: account.id, name: free)
        assert base = Repo.get_by(Portal.LogSink, account_id: account.id, id: sink.id)
        assert base.type == @sink_type.base_type
      end

      test "#{sink_type.label}: renaming an existing sink onto a taken name is reported", %{
        conn: conn,
        account: account,
        actor: actor
      } do
        taken = "Taken #{@sink_type.label}"
        sink_fixture(@sink_type, account: account, name: taken)
        sink = sink_fixture(@sink_type, account: account, name: "Other #{@sink_type.label}")

        {:ok, lv, _html} =
          conn
          |> authorize_conn(actor)
          |> live(~p"/#{account}/settings/log_sinks/#{@sink_type.type}/#{sink.id}/edit")

        form = form(lv, "#log-sink-form", log_sink: %{name: taken})
        render_change(form)
        html = render_submit(form)

        assert html =~ "with this name already exists"
        assert submit_button_disabled?(html)

        renamed = "Renamed #{@sink_type.label}"
        retry = form(lv, "#log-sink-form", log_sink: %{name: renamed})
        render_change(retry)
        render_submit(retry)

        assert Repo.get_by(@sink_type.schema, account_id: account.id, id: sink.id).name == renamed
      end
    end
  end

  describe "Sentinel tenant" do
    test "has no input and shows the tenant only once consent is verified", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      refute html =~ ~s(name="log_sink[tenant_id]")
      assert html =~ "Awaiting verification"

      tenant_id = verify_sentinel_tenant(lv, Ecto.UUID.generate())

      html = render(lv)
      refute html =~ ~s(name="log_sink[tenant_id]")
      assert html =~ tenant_id
      refute html =~ "Awaiting verification"
    end

    test "cannot be saved before the tenant is verified", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Sentinel",
            ingestion_endpoint: "https://dce.eastus-1.ingest.monitor.azure.com/",
            dcr_immutable_id: "dcr-0123456789abcdef0123456789abcdef"
          }
        )

      html = render_change(form)

      assert submit_button_disabled?(html)
      refute Repo.get_by(Portal.Sentinel.LogSink, account_id: account.id)
    end

    test "ignores a tenant posted by the browser", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      verified = verify_sentinel_tenant(lv, Ecto.UUID.generate())
      forged = Ecto.UUID.generate()

      lv
      |> element("#log-sink-form")
      |> render_change(%{
        "log_sink" => %{
          "name" => "SOC Sentinel",
          "tenant_id" => forged,
          "ingestion_endpoint" => "https://dce.eastus-1.ingest.monitor.azure.com/",
          "dcr_immutable_id" => "dcr-0123456789abcdef0123456789abcdef",
          "stream_name" => "Custom-FirezoneLogs_CL",
          "enabled_streams" => ["", "session"]
        }
      })

      lv |> element("#log-sink-form") |> render_submit()

      assert sink = Repo.get_by(Portal.Sentinel.LogSink, account_id: account.id)
      assert sink.tenant_id == verified
      refute sink.tenant_id == forged
    end
  end

  describe "untouched field errors" do
    test "reports a duplicate name under the Name field", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      sentinel_log_sink_fixture(account: account, name: "Microsoft Sentinel")

      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/sentinel/new")

      verify_sentinel_tenant(lv, Ecto.UUID.generate())

      # The operator never touches Name, so the browser marks it unused.
      lv
      |> element("#log-sink-form")
      |> render_change(%{
        "log_sink" => %{
          "name" => "Microsoft Sentinel",
          "_unused_name" => "",
          "ingestion_endpoint" => "https://dce.eastus-1.ingest.monitor.azure.com/",
          "dcr_immutable_id" => "dcr-0123456789abcdef0123456789abcdef",
          "stream_name" => "Custom-FirezoneLogs_CL",
          "enabled_streams" => ["", "session"]
        }
      })

      html =
        lv
        |> element("#log-sink-form")
        |> render_submit(%{
          "log_sink" => %{
            "name" => "Microsoft Sentinel",
            "ingestion_endpoint" => "https://dce.eastus-1.ingest.monitor.azure.com/",
            "dcr_immutable_id" => "dcr-0123456789abcdef0123456789abcdef",
            "stream_name" => "Custom-FirezoneLogs_CL",
            "enabled_streams" => ["", "session"]
          }
        })

      assert form_error_count(html, "name") == 1
      assert name_field_error(html) =~ "already exists"
      assert html =~ "Errors prevented this form from being saved"
    end

    test "keeps a change-only validation error across repeated change events", %{
      conn: conn,
      account: account,
      actor: actor
    } do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/datadog/new")

      long_tags = Enum.map_join(1..11, ",", fn i -> "tag#{i}:#{String.duplicate("a", 190)}" end)

      form =
        form(lv, "#log-sink-form",
          log_sink: %{
            name: "SOC Datadog",
            site: "datadoghq.eu",
            api_key: "dd-test-key",
            tags: long_tags,
            enabled_streams: ["", "change"]
          }
        )

      assert render_change(form) =~ "should be at most 2000 character"
      assert render_change(form) =~ "should be at most 2000 character"
      assert submit_button_disabled?(render_change(form))
    end
  end

  describe "events queued after the panel closes" do
    test "ignores submit_sink", %{conn: conn, account: account, actor: actor} do
      {:ok, lv, _html} =
        conn
        |> authorize_conn(actor)
        |> live(~p"/#{account}/settings/log_sinks/splunk/new")

      render_click(lv, "close_panel")
      assert_patch(lv, ~p"/#{account}/settings/log_sinks")

      render_click(lv, "submit_sink", %{"log_sink" => %{"name" => "Late"}})

      assert render(lv) =~ "Log Sinks"
    end

    for event <- ["delete_sink", "toggle_sink"] do
      test "ignores #{event} for a deleted sink", %{conn: conn, account: account, actor: actor} do
        sink = splunk_log_sink_fixture(account: account)

        {:ok, lv, _html} =
          conn
          |> authorize_conn(actor)
          |> live(~p"/#{account}/settings/log_sinks")

        render_click(lv, "delete_sink", %{"id" => sink.id})
        render_click(lv, unquote(event), %{"id" => sink.id})

        refute render(lv) =~ sink.name
      end
    end
  end
end
