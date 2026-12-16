defmodule PortalAPI.SocketsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias PortalAPI.Sockets

  describe "socket_versions/0" do
    test "maps every mounted socket to its type and version" do
      assert PortalAPI.Sockets.socket_versions() == %{
               PortalAPI.Client.Socket => {"client", "1"},
               PortalAPI.Client.V2.Socket => {"client", "2"},
               PortalAPI.Client.V3.Socket => {"client", "3"},
               PortalAPI.Client.V4.Socket => {"client", "4"},
               PortalAPI.Client.V5.Socket => {"client", "5"},
               PortalAPI.Gateway.Socket => {"gateway", "1"},
               PortalAPI.Gateway.V2.Socket => {"gateway", "2"},
               PortalAPI.Gateway.V3.Socket => {"gateway", "3"},
               PortalAPI.Gateway.V4.Socket => {"gateway", "4"},
               PortalAPI.Device.Socket => {"device", "6"},
               PortalAPI.Relay.Socket => {"relay", "1"},
               PortalAPI.Relay.V2.Socket => {"relay", "2"}
             }
    end
  end

  describe "protocol_version/1" do
    test "is the version in the path of every client and gateway socket" do
      for {"/" <> path, socket, _opts} <- PortalAPI.Endpoint.__sockets__(),
          [kind | version] = String.split(path, "/"),
          kind in ["client", "gateway"] do
        expected =
          case version do
            [] -> 1
            ["v" <> number] -> String.to_integer(number)
          end

        assert Sockets.protocol_version(socket) == expected, "/#{path}"
      end
    end

    test "is the version in the path of the device socket" do
      assert {"/device/v6", PortalAPI.Device.Socket, _opts} =
               List.keyfind(PortalAPI.Endpoint.__sockets__(), "/device/v6", 0)

      assert Sockets.protocol_version(PortalAPI.Device.V6.Channel) == 6
    end

    test "is above every client and gateway version for the unshipped device socket" do
      versions =
        for {"/" <> path, socket, _opts} <- PortalAPI.Endpoint.__sockets__(),
            [kind | _version] = String.split(path, "/"),
            kind in ["client", "gateway"],
            do: Sockets.protocol_version(socket)

      assert Sockets.protocol_version(PortalAPI.Device.V6.Channel) > Enum.max(versions)
    end

    test "is 1 for an unversioned module" do
      assert Sockets.protocol_version(PortalAPI.Client.Channel) == 1
    end
  end

  describe "extract_token/2" do
    test "returns token from x-authorization header with Bearer prefix" do
      params = %{}
      connect_info = %{x_headers: [{"x-authorization", "Bearer my-token-123"}]}

      assert Sockets.extract_token(params, connect_info) == {:ok, "my-token-123"}
    end

    test "returns token from params when header is missing" do
      params = %{"token" => "param-token-456"}
      connect_info = %{x_headers: []}

      assert Sockets.extract_token(params, connect_info) == {:ok, "param-token-456"}
    end

    test "returns token from params when x_headers key is missing" do
      params = %{"token" => "param-token-789"}
      connect_info = %{}

      assert Sockets.extract_token(params, connect_info) == {:ok, "param-token-789"}
    end

    test "header takes precedence over params" do
      params = %{"token" => "param-token"}
      connect_info = %{x_headers: [{"x-authorization", "Bearer header-token"}]}

      assert Sockets.extract_token(params, connect_info) == {:ok, "header-token"}
    end

    test "returns error when neither header nor param is present" do
      params = %{}
      connect_info = %{x_headers: []}

      assert Sockets.extract_token(params, connect_info) == {:error, :missing_token}
    end

    test "returns error when header exists but without Bearer prefix" do
      params = %{}
      connect_info = %{x_headers: [{"x-authorization", "my-token"}]}

      assert Sockets.extract_token(params, connect_info) == {:error, :missing_token}
    end

    test "returns error when header exists with wrong prefix" do
      params = %{}
      connect_info = %{x_headers: [{"x-authorization", "Basic my-token"}]}

      assert Sockets.extract_token(params, connect_info) == {:error, :missing_token}
    end

    test "handles multiple x_headers correctly" do
      params = %{}

      connect_info = %{
        x_headers: [
          {"x-forwarded-for", "192.168.1.1"},
          {"x-authorization", "Bearer correct-token"},
          {"x-custom", "value"}
        ]
      }

      assert Sockets.extract_token(params, connect_info) == {:ok, "correct-token"}
    end

    test "falls back to params when header value is empty" do
      params = %{"token" => "fallback-token"}
      connect_info = %{x_headers: [{"x-authorization", ""}]}

      assert Sockets.extract_token(params, connect_info) == {:ok, "fallback-token"}
    end
  end

  describe "handle_error/2" do
    test "returns 401 for invalid_token" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :invalid_token)

      assert result.status == 401
      assert json_body(result)["detail"] == "Invalid token"
      assert_problem_json(result, "invalid_token")
    end

    test "returns 401 for missing_token" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :missing_token)

      assert result.status == 401
      assert json_body(result)["detail"] == "Missing token"
      assert_problem_json(result, "missing_token")
    end

    test "returns 402 for seats_limit_exceeded" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :limits_exceeded)

      assert result.status == 402

      assert json_body(result)["detail"] ==
               "This account is temporarily suspended from client authentication " <>
                 "due to exceeding billing limits. Please contact your administrator to add more seats."

      assert_problem_json(result, "limits_exceeded")
    end

    test "returns 403 for account_disabled" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :account_disabled)

      assert result.status == 403
      assert json_body(result)["detail"] == "The account is disabled"
      assert_problem_json(result, "account_disabled")
    end

    test "returns 403 for unauthenticated" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :unauthenticated)

      assert result.status == 403
      assert json_body(result)["detail"] == "Forbidden"
      assert_problem_json(result, "unauthenticated")
    end

    test "returns 403 for device_untrusted" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :device_untrusted)

      assert result.status == 403
      assert json_body(result)["detail"] =~ "did not present a valid certificate"
      assert_problem_json(result, "device_untrusted")
    end

    test "returns 403 for certificate_revoked" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :certificate_revoked)

      assert result.status == 403
      assert json_body(result)["detail"] =~ "has been revoked"
      assert_problem_json(result, "certificate_revoked")
    end

    test "returns 409 for device_identity_conflict" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :device_identity_conflict)

      assert result.status == 409
      assert json_body(result)["detail"] =~ "reports different hardware"
      assert_problem_json(result, "device_identity_conflict")
    end

    test "returns problem details for device key errors" do
      for {reason, status} <- [
            device_certificate_invalid: 403,
            device_certificate_required: 403,
            device_key_conflict: 409,
            device_key_in_use: 409,
            device_in_use: 409,
            enrollment_limit_reached: 409
          ] do
        result = Sockets.handle_error(Plug.Test.conn(:get, "/"), reason)

        assert result.status == status
        assert_problem_json(result, Atom.to_string(reason))
      end
    end

    test "returns 409 for conflict" do
      conn = Plug.Test.conn(:get, "/")

      result = Sockets.handle_error(conn, :conflict)

      assert result.status == 409
      assert json_body(result)["detail"] == "A gateway with this ID is already connected"
      assert_problem_json(result, "gateway_already_connected")
    end

    test "registration throttling rounds Retry-After up" do
      result = Sockets.handle_error(rate_limit_conn("gateway/1.6.4"), {:rate_limit, 3_085_715})
      assert result.status == 429
      assert Plug.Conn.get_resp_header(result, "retry-after") == ["3086"]
      assert_problem_json(result, "rate_limit")
    end

    test "returns 429 with retry-after header for rate_limit" do
      result = Sockets.handle_error(rate_limit_conn("apple-client/1.5.20"), :rate_limit)

      assert result.status == 429
      assert json_body(result)["detail"] == "Too Many Requests"
      assert Plug.Conn.get_resp_header(result, "retry-after") == ["1"]
      assert_problem_json(result, "rate_limit")
    end

    test "returns 429 to every component version that retries a 429" do
      for product <-
            ~w[apple-client/1.5.20 android-client/1.5.9 gui-client/1.5.10 headless-client/1.5.6 gateway/1.5.0 relay/1.0.0] do
        assert Sockets.handle_error(rate_limit_conn(product), :rate_limit).status == 429
      end
    end

    test "returns 503 to versions that stop on a 429" do
      for product <-
            ~w[apple-client/1.5.19 android-client/1.5.8 gui-client/1.5.9 headless-client/1.5.5 gateway/1.4.19 connlib/1.5.30] do
        result = Sockets.handle_error(rate_limit_conn(product), :rate_limit)

        assert result.status == 503
        assert json_body(result)["detail"] == "Service Unavailable"
        assert_problem_json(result, "rate_limit")
      end
    end

    test "returns 503 when the user agent is missing or unparsable" do
      assert Sockets.handle_error(Plug.Test.conn(:get, "/"), :rate_limit).status == 503
      assert Sockets.handle_error(rate_limit_conn("gateway/nope"), :rate_limit).status == 503
    end

    test "returns 400 with changeset errors" do
      conn = Plug.Test.conn(:get, "/")

      changeset =
        {%{}, %{name: :string}}
        |> Ecto.Changeset.cast(%{}, [:name])
        |> Ecto.Changeset.validate_required([:name])

      result = Sockets.handle_error(conn, changeset)

      assert result.status == 400
      assert json_body(result)["detail"] =~ "name"
      assert_problem_json(result, "invalid_connect_params")
    end

    test "returns 500 and logs for an unhandled reason" do
      conn = Plug.Test.conn(:get, "/")

      {result, log} = with_log(fn -> Sockets.handle_error(conn, :some_new_reason) end)

      assert result.status == 500
      assert json_body(result)["detail"] == "An unexpected error occurred."
      assert_problem_json(result, "unhandled_connect_error")
      assert log =~ "Unhandled socket connect error"
      assert log =~ "some_new_reason"
    end
  end

  defp json_body(conn), do: JSON.decode!(conn.resp_body)

  defp rate_limit_conn(product) do
    Plug.Test.conn(:get, "/")
    |> Plug.Conn.put_req_header("user-agent", "Ubuntu/24.4.0 #{product} (x86_64; 6.8.0)")
  end

  defp assert_problem_json(conn, code) do
    [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
    assert content_type =~ "application/problem+json"
    body = json_body(conn)
    assert body["type"] == "about:blank"
    assert body["code"] == code
    assert body["status"] == conn.status
    assert is_binary(body["title"])
  end
end
