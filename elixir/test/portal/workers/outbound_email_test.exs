defmodule Portal.Workers.OutboundEmailTest do
  use Portal.DataCase, async: true
  use Oban.Testing, repo: Portal.Repo

  import Portal.AccountFixtures

  alias Portal.Workers.OutboundEmail, as: Worker

  describe "perform/1" do
    test "delivers a queued job and inserts a running tracked row" do
      account = account_fixture()
      configure_acs_secondary()

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/emails:send"

        conn
        |> Plug.Conn.put_status(202)
        |> Req.Test.json(%{"id" => "acs-message-123", "status" => "Running"})
      end)

      assert :ok = perform_job(Worker, queued_args(account.id))

      db_entry =
        Repo.get_by!(Portal.OutboundEmail, account_id: account.id, message_id: "acs-message-123")

      assert db_entry.subject == "Test Subject"
      assert db_entry.recipients == ["to@test.com"]
    end

    test "sends the reply-to address from the queued request" do
      account = account_fixture()
      configure_acs_secondary()
      test_pid = self()

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:acs_body, JSON.decode!(body)})

        conn
        |> Plug.Conn.put_status(202)
        |> Req.Test.json(%{"id" => "acs-message-reply", "status" => "Running"})
      end)

      args =
        put_in(queued_args(account.id), ["request", "reply_to"], [
          %{"name" => "", "address" => "support@firezone.dev"}
        ])

      assert :ok = perform_job(Worker, args)

      assert_received {:acs_body, %{"replyTo" => [%{"address" => "support@firezone.dev"}]}}
    end

    test "skips delivery when the recipient was suppressed after enqueue" do
      account = account_fixture()
      configure_acs_secondary()
      test_pid = self()

      Repo.insert!(%Portal.EmailSuppression{
        email: Portal.EmailSuppression.normalize_email("to@test.com")
      })

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        send(test_pid, :acs_request_sent)

        conn
        |> Plug.Conn.put_status(202)
        |> Req.Test.json(%{"id" => "acs-should-not-send", "status" => "Running"})
      end)

      assert :ok = perform_job(Worker, queued_args(account.id))

      refute_received :acs_request_sent
      assert Repo.aggregate(Portal.OutboundEmail, :count, :message_id) == 0
    end

    test "tracks only recipients delivered after suppressions change" do
      account = account_fixture()
      configure_acs_secondary()

      Repo.insert!(%Portal.EmailSuppression{
        email: Portal.EmailSuppression.normalize_email("suppressed@test.com")
      })

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        conn
        |> Plug.Conn.put_status(202)
        |> Req.Test.json(%{"id" => "acs-partial-send", "status" => "Running"})
      end)

      args =
        put_in(queued_args(account.id), ["request", "to"], [
          %{"name" => "", "address" => "to@test.com"},
          %{"name" => "", "address" => "suppressed@test.com"}
        ])

      assert :ok = perform_job(Worker, args)

      db_entry = Repo.get!(Portal.OutboundEmail, "acs-partial-send")
      assert db_entry.recipients == ["to@test.com"]
    end

    test "returns error on HTTP delivery failures without tracking a row" do
      account = account_fixture()
      configure_acs_secondary()

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/emails:send"

        conn
        |> Plug.Conn.put_status(422)
        |> Req.Test.json(%{"error" => %{"message" => "invalid recipient"}})
      end)

      assert {:error, {422, _body}} = perform_job(Worker, queued_args(account.id))
      assert Repo.aggregate(Portal.OutboundEmail, :count, :message_id) == 0
    end

    test "returns error for 401 so Oban retries" do
      account = account_fixture()
      configure_acs_secondary()

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/emails:send"

        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{"error" => %{"message" => "Unauthorized"}})
      end)

      assert {:error, {401, _body}} = perform_job(Worker, queued_args(account.id))
      assert Repo.aggregate(Portal.OutboundEmail, :count, :message_id) == 0
    end

    test "returns error for 403 so Oban retries" do
      account = account_fixture()
      configure_acs_secondary()

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/emails:send"

        conn
        |> Plug.Conn.put_status(403)
        |> Req.Test.json(%{"error" => %{"message" => "Forbidden"}})
      end)

      assert {:error, {403, _body}} = perform_job(Worker, queued_args(account.id))
      assert Repo.aggregate(Portal.OutboundEmail, :count, :message_id) == 0
    end

    test "respects ACS 429 retry-after with a fresh HMAC signature" do
      account = account_fixture()

      Portal.Config.put_env_override(:portal, Portal.Mailer.Secondary,
        adapter: Swoosh.Adapters.AzureCommunicationServices,
        endpoint: "https://acs.example.com",
        access_key: Base.encode64("acs-secret"),
        req_opts: [
          plug: {Req.Test, Portal.AzureCommunicationServices},
          retry: :transient,
          max_retries: 1
        ]
      )

      test_pid = self()
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        attempt = Agent.get_and_update(attempts, fn attempt -> {attempt, attempt + 1} end)
        send(test_pid, {:acs_attempt, attempt, acs_auth_headers(conn)})

        case attempt do
          0 ->
            conn
            |> Plug.Conn.put_resp_header("retry-after", "1")
            |> Plug.Conn.put_status(429)
            |> Req.Test.json(%{"error" => %{"message" => "rate limited"}})

          _ ->
            conn
            |> Plug.Conn.put_status(202)
            |> Req.Test.json(%{"id" => "acs-message-429", "status" => "Running"})
        end
      end)

      assert :ok = perform_job(Worker, queued_args(account.id))
      assert_received {:acs_attempt, 0, first_headers}
      assert_received {:acs_attempt, 1, second_headers}
      assert first_headers.x_ms_date != second_headers.x_ms_date
      assert first_headers.authorization != second_headers.authorization

      db_entry =
        Repo.get_by!(Portal.OutboundEmail, account_id: account.id, message_id: "acs-message-429")

      assert db_entry.subject == "Test Subject"
    end

    test "sets deterministic Operation-Id header derived from job id" do
      account = account_fixture()
      configure_acs_secondary()

      test_pid = self()

      Req.Test.stub(Portal.AzureCommunicationServices, fn conn ->
        operation_id =
          Enum.find_value(conn.req_headers, fn
            {"operation-id", value} -> value
            _ -> nil
          end)

        send(test_pid, {:operation_id, operation_id})

        conn
        |> Plug.Conn.put_status(202)
        |> Req.Test.json(%{"id" => "acs-msg-opid", "status" => "Running"})
      end)

      job = %Oban.Job{id: 42, args: queued_args(account.id)}
      assert :ok = Worker.perform(job)

      assert_received {:operation_id, "00000000-0000-0000-0000-00000000002a"}
    end

    test "delivers through Resend with an idempotency key derived from job id" do
      account = account_fixture()
      configure_resend_secondary()
      test_pid = self()

      Req.Test.stub(Swoosh.Adapters.Resend, fn conn ->
        send(
          test_pid,
          {:resend_request, conn.request_path, request_header(conn, "idempotency-key")}
        )

        Req.Test.json(conn, %{"id" => "resend-message-42"})
      end)

      job = %Oban.Job{id: 42, args: queued_args(account.id)}
      assert :ok = Worker.perform(job)

      assert_received {:resend_request, "/emails", "00000000-0000-0000-0000-00000000002a"}

      assert Repo.get_by!(Portal.OutboundEmail,
               account_id: account.id,
               message_id: "resend-message-42"
             )
    end

    test "sends a bcc-only email through Resend as one email per recipient" do
      account = account_fixture()
      configure_resend_secondary()
      test_pid = self()

      Req.Test.stub(Swoosh.Adapters.Resend, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        emails = JSON.decode!(body)

        send(
          test_pid,
          {:resend_batch, conn.request_path, request_header(conn, "idempotency-key"), emails}
        )

        Req.Test.json(conn, %{
          "data" => Enum.map(emails, fn %{"to" => [to]} -> %{"id" => "resend-#{to}"} end)
        })
      end)

      args = bcc_only_args(account.id, ["a@test.com", "b@test.com"])
      assert :ok = Worker.perform(%Oban.Job{id: 42, args: args})

      assert_received {:resend_batch, "/emails/batch", "00000000-0000-0000-0000-00000000002a",
                       emails}

      assert [
               %{"to" => ["a@test.com"], "subject" => "Test Subject"} = first,
               %{"to" => ["b@test.com"]} = second
             ] = emails

      refute Map.has_key?(first, "bcc")
      refute Map.has_key?(second, "bcc")

      for address <- ["a@test.com", "b@test.com"] do
        entry =
          Repo.get_by!(Portal.OutboundEmail,
            account_id: account.id,
            message_id: "resend-#{address}"
          )

        assert entry.recipients == [address]
      end
    end

    test "splits more than 100 bcc recipients into batches with distinct idempotency keys" do
      account = account_fixture()
      configure_resend_secondary()
      test_pid = self()

      Req.Test.stub(Swoosh.Adapters.Resend, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        emails = JSON.decode!(body)
        send(test_pid, {:resend_batch, request_header(conn, "idempotency-key"), length(emails)})

        Req.Test.json(conn, %{
          "data" => Enum.map(emails, fn %{"to" => [to]} -> %{"id" => "resend-#{to}"} end)
        })
      end)

      addresses = Enum.map(1..101, &"user#{&1}@test.com")
      args = bcc_only_args(account.id, addresses)
      assert :ok = Worker.perform(%Oban.Job{id: 42, args: args})

      assert_received {:resend_batch, "00000000-0000-0000-0000-00000000002a", 100}
      assert_received {:resend_batch, "00000000-0000-0000-0000-00000000002a-1", 1}

      assert Repo.get_by!(Portal.OutboundEmail,
               account_id: account.id,
               message_id: "resend-user101@test.com"
             )
    end
  end

  defp bcc_only_args(account_id, addresses) do
    bcc = Enum.map(addresses, &%{"name" => "", "address" => &1})

    account_id
    |> queued_args()
    |> put_in(["request", "to"], [])
    |> put_in(["request", "bcc"], bcc)
  end

  defp configure_resend_secondary do
    Portal.Config.put_env_override(:portal, Portal.Mailer.Secondary,
      adapter: Swoosh.Adapters.Resend,
      api_key: "re_test",
      req_opts: [plug: {Req.Test, Swoosh.Adapters.Resend}, retry: false]
    )
  end

  defp queued_args(account_id) do
    %{
      "account_id" => account_id,
      "request" => %{
        "to" => [%{"name" => "", "address" => "to@test.com"}],
        "cc" => [],
        "bcc" => [],
        "from" => %{"name" => "", "address" => "from@test.com"},
        "subject" => "Test Subject",
        "html_body" => nil,
        "text_body" => "hello"
      }
    }
  end

  defp configure_acs_secondary(
         req_opts \\ [
           plug: {Req.Test, Portal.AzureCommunicationServices},
           retry: false
         ]
       ) do
    Portal.Config.put_env_override(:portal, Portal.Mailer.Secondary,
      adapter: Swoosh.Adapters.AzureCommunicationServices,
      endpoint: "https://acs.example.com",
      auth: "acs-token",
      req_opts: req_opts
    )
  end

  defp acs_auth_headers(conn) do
    %{
      authorization: request_header(conn, "authorization"),
      x_ms_date: request_header(conn, "x-ms-date")
    }
  end

  defp request_header(conn, name) do
    name = String.downcase(name)

    Enum.find_value(conn.req_headers, fn {header_name, value} ->
      if String.downcase(header_name) == name, do: value
    end)
  end
end
