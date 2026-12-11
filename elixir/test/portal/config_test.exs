defmodule Portal.ConfigTest do
  use Portal.DataCase, async: true
  import Portal.Config
  import Portal.AccountFixtures

  defmodule Test do
    use Portal.Config.Definition
    alias Portal.Types

    defconfig(:required, Types.IP)

    defconfig(:optional_generated, Types.IP, default: fn -> "1.1.1.1" end)

    defconfig(:one_of, {:one_of, [:string, :integer]},
      changeset: fn
        :integer, changeset, key ->
          Ecto.Changeset.validate_number(changeset, key,
            greater_than_or_equal_to: 0,
            less_than_or_equal_to: 2
          )

        :string, changeset, key ->
          Ecto.Changeset.validate_inclusion(changeset, key, ~w[a b])
      end
    )

    defconfig(:integer, :integer)

    defconfig(:invalid_with_validation, :integer,
      default: -1,
      changeset: fn changeset, key ->
        Ecto.Changeset.validate_number(changeset, key,
          greater_than_or_equal_to: 0,
          less_than_or_equal_to: 2
        )
      end
    )

    defconfig(:array, {:array, ",", :integer},
      default: [1, 2, 3],
      changeset: fn changeset, key ->
        Ecto.Changeset.validate_number(changeset, key,
          greater_than_or_equal_to: 0,
          less_than_or_equal_to: 2
        )
      end
    )

    defconfig(:json_array, {:json_array, :map})

    defconfig(:json, :map,
      dump: fn value ->
        for {k, v} <- value, do: {String.to_atom(k), v}
      end
    )

    defconfig(:boolean, :boolean)

    defconfig(:sensitive, :map, default: %{}, sensitive: true)

    defconfig(:url, :string,
      changeset: fn changeset, key ->
        changeset
        |> Portal.Changeset.validate_uri(key)
        |> Portal.Changeset.normalize_url(key)
      end
    )

    defconfig(
      :enum,
      Ecto.ParameterizedType.init(Ecto.Enum, values: [:value1, :value2, __MODULE__]),
      default: :value1,
      dump: fn
        :value1 -> :foo
        :value2 -> __MODULE__
        other -> other
      end
    )
  end

  describe "fetch_resolved_configs!/1" do
    setup do
      account = account_fixture()
      %{account: account}
    end

    test "returns source and config values", %{account: account} do
      assert fetch_resolved_configs!(account.id, [:outbound_email_adapter, :docker_registry]) ==
               %{
                 outbound_email_adapter: nil,
                 docker_registry: "ghcr.io/firezone"
               }
    end

    test "raises an error when value is missing", %{account: account} do
      message = """
      Missing required configuration value for 'secret_key_base'.

      ## How to fix?

      ### Using environment variables

      You can set this configuration with an environment variable:

          SECRET_KEY_BASE=YOUR_VALUE


      ## Documentation

      Primary secret key base for the Phoenix application.

      """

      assert_raise RuntimeError, message, fn ->
        fetch_resolved_configs!(account.id, [:secret_key_base])
      end
    end
  end

  describe "fetch_resolved_configs_with_sources!/1" do
    setup do
      account = account_fixture()
      %{account: account}
    end

    test "returns source and config values", %{account: account} do
      assert fetch_resolved_configs_with_sources!(account.id, [
               :outbound_email_adapter,
               :docker_registry
             ]) ==
               %{
                 outbound_email_adapter: {:default, nil},
                 docker_registry: {:default, "ghcr.io/firezone"}
               }
    end

    test "raises an error when value is missing", %{account: account} do
      message = """
      Missing required configuration value for 'secret_key_base'.

      ## How to fix?

      ### Using environment variables

      You can set this configuration with an environment variable:

          SECRET_KEY_BASE=YOUR_VALUE


      ## Documentation

      Primary secret key base for the Phoenix application.

      """

      assert_raise RuntimeError, message, fn ->
        fetch_resolved_configs_with_sources!(account.id, [:secret_key_base])
      end
    end

    test "raises an error when value is invalid", %{account: account} do
      put_system_env_override(:web_external_url, "https://example.com/vpn")

      message = """
      Invalid configuration for 'web_external_url' retrieved from environment variable WEB_EXTERNAL_URL.

      Errors:

       - `"https://example.com/vpn"`: does not end with a trailing slash

      ## Documentation

      The external URL the UI will be accessible at.

      Plain HTTP URLs are served directly by the Web endpoint for local development.
      HTTPS URLs are served by the public endpoint and dispatched by hostname.

      """

      assert_raise RuntimeError, message, fn ->
        fetch_resolved_configs_with_sources!(account.id, [:web_external_url])
      end
    end
  end

  describe "env_var_to_config!/1" do
    test "reads the device PSK switches" do
      for key <- [:device_psk_disabled, :device_psk_all_accounts] do
        refute env_var_to_config!(Portal.Config.Definitions, key, %{})
        env = key |> Atom.to_string() |> String.upcase()
        assert env_var_to_config!(Portal.Config.Definitions, key, %{env => "true"})
      end
    end

    test "reads the device PSK blocked versions as JSON" do
      assert env_var_to_config!(Portal.Config.Definitions, :device_psk_blocked_versions, %{}) == %{}

      assert env_var_to_config!(Portal.Config.Definitions, :device_psk_blocked_versions, %{
               "DEVICE_PSK_BLOCKED_VERSIONS" => ~s({"apple": ["1.6.2"], "gateway": ["1.5.0", "1.5.1"]})
             }) == %{"apple" => ["1.6.2"], "gateway" => ["1.5.0", "1.5.1"]}
    end

    test "rejects device PSK blocked versions of the wrong shape" do
      for json <- [~s({"ios": ["1.6.2"]}), ~s({"apple": "1.6.2"}), ~s({"apple": [162]})] do
        assert_raise RuntimeError, ~r/DEVICE_PSK_BLOCKED_VERSIONS/, fn ->
          env_var_to_config!(Portal.Config.Definitions, :device_psk_blocked_versions, %{
            "DEVICE_PSK_BLOCKED_VERSIONS" => json
          })
        end
      end
    end

    test "returns nil for a missing or blank Sentry DSN" do
      assert env_var_to_config!(Portal.Config.Definitions, :sentry_dsn, %{}) == nil

      assert env_var_to_config!(Portal.Config.Definitions, :sentry_dsn, %{"SENTRY_DSN" => ""}) ==
               nil

      assert env_var_to_config!(Portal.Config.Definitions, :sentry_dsn, %{
               "SENTRY_DSN" => "  \n"
             }) == nil
    end

    test "returns the configured Sentry DSN" do
      dsn = "https://public-key@example.com/1"

      assert env_var_to_config!(Portal.Config.Definitions, :sentry_dsn, %{
               "SENTRY_DSN" => dsn
             }) == dsn
    end

    test "returns nil for a missing or blank PostHog project API key" do
      assert env_var_to_config!(Portal.Config.Definitions, :posthog_project_api_key, %{}) == nil

      assert env_var_to_config!(Portal.Config.Definitions, :posthog_project_api_key, %{
               "POSTHOG_PROJECT_API_KEY" => "  \n"
             }) == nil
    end

    test "returns the configured PostHog project API key" do
      project_api_key = "phc_test"

      assert env_var_to_config!(Portal.Config.Definitions, :posthog_project_api_key, %{
               "POSTHOG_PROJECT_API_KEY" => project_api_key
             }) == project_api_key
    end

    test "returns nil for a missing or blank PostHog host" do
      assert env_var_to_config!(Portal.Config.Definitions, :posthog_host, %{}) == nil

      assert env_var_to_config!(Portal.Config.Definitions, :posthog_host, %{
               "POSTHOG_HOST" => "  \n"
             }) == nil
    end

    test "returns the configured PostHog host" do
      assert env_var_to_config!(Portal.Config.Definitions, :posthog_host, %{
               "POSTHOG_HOST" => "https://posthog.example.com"
             }) == "https://posthog.example.com"
    end

    test "rejects a non-HTTPS PostHog host" do
      assert_raise RuntimeError, ~r/only https schemes are supported/, fn ->
        env_var_to_config!(Portal.Config.Definitions, :posthog_host, %{
          "POSTHOG_HOST" => "http://posthog.example.com"
        })
      end
    end

    test "returns the configured OTLP metrics endpoint" do
      assert env_var_to_config!(Portal.Config.Definitions, :otlp_metrics_endpoint, %{}) == nil

      for endpoint <- ["https://otlp.example.com/v1/metrics", "http://10.0.0.5:4318/v1/metrics"] do
        assert env_var_to_config!(Portal.Config.Definitions, :otlp_metrics_endpoint, %{
                 "OTLP_METRICS_ENDPOINT" => endpoint
               }) == endpoint
      end
    end

    test "rejects an OTLP metrics endpoint that is not a full HTTP(S) URL" do
      for endpoint <- ["ftp://otlp.example.com/v1/metrics", "https:///v1/metrics", "otlp.example.com"] do
        assert_raise RuntimeError, ~r/OTLP_METRICS_ENDPOINT/, fn ->
          env_var_to_config!(Portal.Config.Definitions, :otlp_metrics_endpoint, %{
            "OTLP_METRICS_ENDPOINT" => endpoint
          })
        end
      end
    end

    test "returns the configured OTLP traces endpoint and rejects a non-HTTP(S) one" do
      for endpoint <- ["https://otlp.example.com/v1/traces", "http://10.0.0.5:4318/v1/traces"] do
        assert env_var_to_config!(Portal.Config.Definitions, :otlp_traces_endpoint, %{
                 "OTLP_TRACES_ENDPOINT" => endpoint
               }) == endpoint
      end

      assert_raise RuntimeError, ~r/OTLP_TRACES_ENDPOINT/, fn ->
        env_var_to_config!(Portal.Config.Definitions, :otlp_traces_endpoint, %{
          "OTLP_TRACES_ENDPOINT" => "ftp://otlp.example.com/v1/traces"
        })
      end
    end

    test "accepts azure-managed-identity as the only OTLP auth" do
      assert env_var_to_config!(Portal.Config.Definitions, :otlp_auth, %{}) == nil

      assert env_var_to_config!(Portal.Config.Definitions, :otlp_auth, %{
               "OTLP_AUTH" => "azure-managed-identity"
             }) == :azure_managed_identity

      assert_raise RuntimeError, ~r/OTLP_AUTH/, fn ->
        env_var_to_config!(Portal.Config.Definitions, :otlp_auth, %{"OTLP_AUTH" => "bearer"})
      end
    end

    test "parses and percent-decodes the OTLP headers" do
      assert env_var_to_config!(Portal.Config.Definitions, :otel_exporter_otlp_headers, %{}) == []

      assert env_var_to_config!(Portal.Config.Definitions, :otel_exporter_otlp_headers, %{
               "OTEL_EXPORTER_OTLP_HEADERS" => " api-key = a%2Cb%3Dc , x-tenant=1"
             }) == [{"api-key", "a,b=c"}, {"x-tenant", "1"}]
    end

    test "parses the sign-up review approvers" do
      assert env_var_to_config!(Portal.Config.Definitions, :sign_up_review_approvers, %{}) == []

      assert env_var_to_config!(Portal.Config.Definitions, :sign_up_review_approvers, %{
               "SIGN_UP_REVIEW_APPROVERS" => "alice@example.com,bob@example.com"
             }) == ["alice@example.com", "bob@example.com"]

      assert_raise RuntimeError, ~r/SIGN_UP_REVIEW_APPROVERS/, fn ->
        env_var_to_config!(Portal.Config.Definitions, :sign_up_review_approvers, %{
          "SIGN_UP_REVIEW_APPROVERS" => "alice@example.com,not-an-email"
        })
      end
    end

    test "rejects malformed OTLP headers without leaking their values" do
      for headers <- ["api-key", "=s3cr3t", "api-key=a,s3cr3t", "api-key=s3cr3t%zz"] do
        error =
          assert_raise RuntimeError, ~r/OTEL_EXPORTER_OTLP_HEADERS/, fn ->
            env_var_to_config!(Portal.Config.Definitions, :otel_exporter_otlp_headers, %{
              "OTEL_EXPORTER_OTLP_HEADERS" => headers
            })
          end

        refute error.message =~ "s3cr3t"
      end
    end

    test "returns config value" do
      assert env_var_to_config!(Test, :optional_generated) ==
               %Postgrex.INET{address: {1, 1, 1, 1}, netmask: nil}
    end

    test "raises an error when value is missing" do
      message = """
      Missing required configuration value for 'required'.

      ## How to fix?

      ### Using environment variables

      You can set this configuration with an environment variable:

          REQUIRED=YOUR_VALUE
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :required)
      end
    end

    test "raises an error when value cannot be casted" do
      message = """
      Invalid configuration for 'integer' retrieved from environment variable INTEGER.

      Errors:

       - `"123a"`: cannot be cast to an integer, got a reminder a after an integer value 123\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :integer, %{"INTEGER" => "123a"})
      end
    end

    test "raises an error when value is invalid" do
      message = """
      Invalid configuration for 'required' retrieved from environment variable REQUIRED.

      Errors:

       - `\"a.b.c.d\"`: a.b.c.d is invalid: einval\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :required, %{"REQUIRED" => "a.b.c.d"})
      end

      message = """
      Invalid configuration for 'one_of' retrieved from environment variable ONE_OF.

      Errors:

       - `"X"`: must be one of: string, integer\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :one_of, %{"ONE_OF" => "X"})
      end

      message = """
      Invalid configuration for 'array' retrieved from environment variable ARRAY.

      Errors:

       - `-2`: must be greater than or equal to 0
       - `-100`: must be greater than or equal to 0
       - `-1`: must be greater than or equal to 0\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :array, %{"ARRAY" => "1,-1,0,2,-100,-2"})
      end

      message = """
      Invalid configuration for 'url' retrieved from environment variable URL.

      Errors:

       - `"foo.bar/baz"`: does not contain a scheme or a host\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :url, %{"URL" => "foo.bar/baz"})
      end
    end

    test "does not print sensitive values" do
      message = """
      Invalid configuration for 'sensitive' retrieved from environment variable SENSITIVE.

      Errors:

       - `**SENSITIVE-VALUE-REDACTED**`: {:unexpected_end, 3}\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :sensitive, %{"SENSITIVE" => "foo"})
      end
    end

    test "returns error on invalid enum values" do
      message = """
      Invalid configuration for 'enum' retrieved from environment variable ENUM.

      Errors:

       - `"foo"`: is invalid\
      """

      assert_raise RuntimeError, message, fn ->
        env_var_to_config!(Test, :enum, %{"ENUM" => "foo"})
      end
    end

    test "casts module name enums" do
      assert env_var_to_config!(Test, :enum, %{"ENUM" => "value1"}) == :foo
      assert env_var_to_config!(Test, :enum, %{"ENUM" => "value2"}) == Portal.ConfigTest.Test

      assert env_var_to_config!(Test, :enum, %{"ENUM" => "Elixir.Portal.ConfigTest.Test"}) ==
               Portal.ConfigTest.Test
    end
  end

  describe "source/0" do
    test "returns the environment variables with the environment adapter" do
      assert Portal.Config.source() == System.get_env()
    end

    test "requires the store endpoint with the azure adapter" do
      put_system_env_override(:config_adapter, "azure")
      put_system_env_override(:azure_app_configuration_endpoint, nil)

      assert_raise RuntimeError,
                   "AZURE_APP_CONFIGURATION_ENDPOINT must be set when CONFIG_ADAPTER is azure",
                   fn -> Portal.Config.source() end
    end
  end

  describe "load_azure_settings!/2" do
    @tag :tmp_dir
    test "boots from the cache when the store cannot be read", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "settings.json")
      cached = %{"LOG_LEVEL" => %{value: "info", mode: :boot}}
      Portal.Config.Azure.write_cache!(path, cached)

      assert ExUnit.CaptureIO.capture_io(:stderr, fn ->
               assert Portal.Config.load_azure_settings!(fn -> raise "HTTP 503" end, path) ==
                        cached
             end) =~ "App Configuration unavailable"
    end

    @tag :tmp_dir
    test "fails when the store cannot be read and there is no cache", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "settings.json")

      assert_raise RuntimeError, "HTTP 503", fn ->
        Portal.Config.load_azure_settings!(fn -> raise "HTTP 503" end, path)
      end
    end

    test "uses the store when it can be read" do
      settings = %{"LOG_LEVEL" => %{value: "debug", mode: :boot}}
      assert Portal.Config.load_azure_settings!(fn -> settings end, nil) == settings
    end
  end

  describe "merge_env_override/3 and delete_env_override/3" do
    @client Portal.Google.APIClient

    test "merging keeps configured entries of a nested list" do
      configured = Portal.Config.fetch_env!(:portal, @client)[:req_opts]
      assert Keyword.has_key?(configured, :receive_timeout)

      Portal.Config.merge_env_override(:portal, @client, req_opts: [retry_delay: 0])

      req_opts = Portal.Config.fetch_env!(:portal, @client)[:req_opts]
      assert req_opts[:retry_delay] == 0
      assert req_opts[:receive_timeout] == configured[:receive_timeout]
      assert req_opts[:plug] == configured[:plug]
    end

    test "merging leaves unrelated top-level keys alone" do
      endpoint = Portal.Config.fetch_env!(:portal, @client)[:endpoint]
      Portal.Config.merge_env_override(:portal, @client, req_opts: [retry_delay: 0])
      assert Portal.Config.fetch_env!(:portal, @client)[:endpoint] == endpoint
    end

    test "merging accumulates across calls" do
      Portal.Config.merge_env_override(:portal, @client, req_opts: [retry_delay: 0])
      Portal.Config.merge_env_override(:portal, @client, req_opts: [max_retries: 1])

      req_opts = Portal.Config.fetch_env!(:portal, @client)[:req_opts]
      assert req_opts[:retry_delay] == 0
      assert req_opts[:max_retries] == 1
    end

    test "deleting removes a nested key and keeps the rest" do
      assert Portal.Config.fetch_env!(:portal, @client)[:req_opts]
             |> Keyword.has_key?(:retry)

      Portal.Config.delete_env_override(:portal, @client, [:req_opts, :retry])

      req_opts = Portal.Config.fetch_env!(:portal, @client)[:req_opts]
      refute Keyword.has_key?(req_opts, :retry)
      assert Keyword.has_key?(req_opts, :receive_timeout)
    end

    test "deleting a missing key is a no-op" do
      before = Portal.Config.fetch_env!(:portal, @client)[:req_opts]
      Portal.Config.delete_env_override(:portal, @client, [:req_opts, :nope])
      assert Portal.Config.fetch_env!(:portal, @client)[:req_opts] == before
    end

    test "deleting without a path restores the configured value" do
      configured = Portal.Config.fetch_env!(:portal, @client)
      Portal.Config.merge_env_override(:portal, @client, req_opts: [retry_delay: 0])
      Portal.Config.delete_env_override(:portal, @client)
      assert Portal.Config.fetch_env!(:portal, @client) == configured
    end
  end
end
