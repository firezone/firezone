defmodule PortalAPI.LogController do
  use PortalAPI, :controller
  use OpenApiSpex.ControllerSpecs
  alias PortalAPI.Pagination
  alias PortalAPI.JSON
  alias PortalAPI.Error
  alias PortalAPI.Filters
  alias PortalAPI.Schemas.ProblemDetails
  alias Portal.Types.LogId
  alias __MODULE__.Database

  # Default window when `begin` is omitted from a list request.
  @default_window_days 90

  @types %{
    "change" => :change,
    "session" => :session,
    "flow" => :flow,
    "api_request" => :api_request
  }

  # The log_id high nibble (its first hex character) identifies the stream
  # an entry belongs to, so show requests dispatch on it.
  @nibbles_to_types %{
    "c" => :change,
    "5" => :session,
    "f" => :flow,
    "a" => :api_request
  }

  tags(["Logs"])

  # coveralls-ignore-start - OpenApiSpex operation specs are compile-time, not executable
  operation(:index,
    summary: "List Logs",
    description: """
    Retrieves Firezone audit, session, network flow, or REST API request logs
    for the authenticated account. Use this to investigate configuration
    changes, review session activity, or troubleshoot network access and API
    requests. Returns a page of log entries, most recent first.

    - `change`: audit entries recording each insert, update, or delete event
      against an account-scoped object, most recent first.
    - `session`: one entry per Client, Gateway, or Portal session created,
      most recent first.
    - `flow`: one entry per network flow reported by Clients and Gateways,
      most recently started first.
    - `api_request`: one entry per authenticated REST API request, most
      recent first.

    Select one log stream with the required `type` argument. Narrow results
    with `begin` and `end` RFC 3339 timestamps, for example
    `2026-05-26T00:00:00Z`. The inclusive window applies to the entry's
    `timestamp`, or `flow_start` for flows. Non-UTC offsets are converted
    to UTC. The default window is the last 90 days; `begin` must not be
    later than `end`.

    Results can be further narrowed by `actor_id` (every type) or
    `actor_email` (`change`, `session`, and `flow`), which matches the
    email recorded when the entry was created. API requests are made by
    API clients, which have no email, so `actor_email` is not supported
    for `api_request`.

    Returns up to `limit` entries (default 50, maximum 100). Pass the
    `next_page` cursor from the response's `metadata` as `page_cursor`
    to retrieve the next page.
    """,
    parameters: [
      type: [
        in: :query,
        required: true,
        description:
          "The log stream to list. One of `change`, `session`, `flow`, or `api_request`.",
        type: :string,
        example: "change"
      ],
      limit: [
        in: :query,
        description: """
        Maximum number of Logs to return per page, from 1 to 100. Defaults to 50.
        """,
        schema: PortalAPI.Pagination.limit_schema(),
        example: 50
      ],
      page_cursor: [
        in: :query,
        description: "Next/Prev page cursor returned by a previous request.",
        type: :string
      ],
      begin: [
        in: :query,
        description: """
        Inclusive start of the time window. RFC 3339 timestamp; non-UTC
        offsets are accepted and converted to UTC. Defaults to 90 days
        before the current time when omitted.

        For `flow` entries the window applies to when the flow started.
        """,
        type: :string,
        example: "2026-02-25T00:00:00Z"
      ],
      end: [
        in: :query,
        description: """
        Inclusive end of the time window. RFC 3339 timestamp; non-UTC
        offsets are accepted and converted to UTC. Defaults to the current
        time when omitted.

        For `flow` entries the window applies to when the flow started.
        """,
        type: :string,
        example: "2026-05-26T00:00:00Z"
      ],
      actor_id: [
        in: :query,
        description: "Filter to entries whose actor matches.",
        type: :string,
        example: "84e7f82f-831a-4a9d-8f17-c66c2bb6e205"
      ],
      actor_email: [
        in: :query,
        description: """
        Filter to entries whose actor email matches the email recorded
        when the entry was created. Supported for `change`, `session`, and
        `flow` types.
        """,
        type: :string,
        example: "admin@example.com"
      ]
    ],
    responses:
      [ok: {"Logs Response", "application/json", PortalAPI.Schemas.Log.ListResponse}] ++
        ProblemDetails.responses([:bad_request, :unauthorized, :too_many_requests])
  )

  # coveralls-ignore-stop

  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, params) do
    with {:ok, pagination_opts} <- Pagination.params_to_list_opts(params),
         {:ok, type} <- parse_type(params),
         {:ok, filters} <- coerce_filters(type, params),
         {:ok, logs, metadata} <-
           Database.list_logs(
             type,
             conn.assigns.subject,
             Keyword.merge(pagination_opts, filter: filters, order_by_nulls: :natural)
           ) do
      json(conn, JSON.encode(logs, metadata, schema: &log_schema/1))
    else
      error -> Error.handle(conn, error)
    end
  end

  # coveralls-ignore-start - OpenApiSpex operation specs are compile-time, not executable
  operation(:show,
    summary: "Show Log",
    description: """
    Fetches a single Log entry by its `log_id`. The entry's type is
    determined from the `log_id` itself: its first character identifies
    the log stream (`c` change, `5` session, `f` flow, `a` api_request).
    """,
    parameters: [
      log_id: [
        in: :path,
        description:
          "Identifier of the Log entry. A 24-character lowercase hexadecimal string.",
        type: :string,
        example: "c00060db0c2c8eb400000000"
      ]
    ],
    responses:
      [ok: {"Log Response", "application/json", PortalAPI.Schemas.Log.Response}] ++
        ProblemDetails.responses([:bad_request, :unauthorized, :too_many_requests, :not_found])
  )

  # coveralls-ignore-stop

  @spec show(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show(conn, %{"log_id" => log_id}) do
    with {:ok, log_id} <- parse_log_id(log_id),
         {:ok, type} <- type_from_log_id(log_id),
         {:ok, log} <- Database.fetch_log(type, log_id, conn.assigns.subject) do
      json(conn, JSON.encode(log, schema: &log_schema/1))
    else
      error -> Error.handle(conn, error)
    end
  end

  defp parse_type(%{"type" => type}) when is_map_key(@types, type) do
    {:ok, Map.fetch!(@types, type)}
  end

  defp parse_type(%{"type" => _type}) do
    {:error, :bad_request,
     reason: "`type` must be one of: change, session, flow, api_request"}
  end

  defp parse_type(_params) do
    {:error, :bad_request,
     reason: "`type` is required and must be one of: change, session, flow, api_request"}
  end

  defp type_from_log_id(<<nibble::binary-size(1), _rest::binary>>)
       when is_map_key(@nibbles_to_types, nibble) do
    {:ok, Map.fetch!(@nibbles_to_types, nibble)}
  end

  # A well-formed log_id whose high nibble is not a known log stream cannot
  # reference anything.
  defp type_from_log_id(_log_id), do: {:error, :not_found}

  defp coerce_filters(type, params) do
    now = DateTime.utc_now()
    default_begin = DateTime.add(now, -@default_window_days * 24 * 60 * 60, :second)

    with {:ok, begin_at} <- parse_timestamp(params["begin"], "begin", default_begin),
         {:ok, end_at} <- parse_timestamp(params["end"], "end", now),
         :ok <- validate_window(begin_at, end_at),
         {:ok, actor_id} <- parse_uuid(params["actor_id"], "actor_id"),
         {:ok, actor_email} <- parse_string(params["actor_email"], "actor_email"),
         :ok <- validate_type_filters(type, actor_email) do
      filters =
        [begin: begin_at, end: end_at]
        |> Filters.maybe_append(:actor_id, actor_id)
        |> Filters.maybe_append(:actor_email, actor_email)

      {:ok, filters}
    end
  end

  # API requests are made by API clients, which have no email, so the filter
  # could never match anything; reject it instead of returning empty pages.
  defp validate_type_filters(:api_request, actor_email) when not is_nil(actor_email) do
    {:error, :bad_request, reason: "`actor_email` is not supported for `type=api_request`"}
  end

  defp validate_type_filters(_type, _actor_email), do: :ok

  defp parse_timestamp(nil, _name, default), do: {:ok, default}
  defp parse_timestamp("", _name, default), do: {:ok, default}

  defp parse_timestamp(value, name, _default) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      {:error, _reason} ->
        {:error, :bad_request,
         reason: "`#{name}` must be an RFC 3339 timestamp (e.g. `2026-05-26T00:00:00Z`)"}
    end
  end

  defp parse_timestamp(_value, name, _default) do
    {:error, :bad_request, reason: "`#{name}` must be a string"}
  end

  defp parse_uuid(nil, _name), do: {:ok, nil}
  defp parse_uuid("", _name), do: {:ok, nil}

  defp parse_uuid(value, name) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} when byte_size(value) == 36 -> {:ok, uuid}
      _ -> {:error, :bad_request, reason: "`#{name}` must be a UUID"}
    end
  end

  defp parse_uuid(_value, name) do
    {:error, :bad_request, reason: "`#{name}` must be a string"}
  end

  defp parse_string(nil, _name), do: {:ok, nil}
  defp parse_string("", _name), do: {:ok, nil}
  defp parse_string(value, _name) when is_binary(value), do: {:ok, value}

  defp parse_string(_value, name) do
    {:error, :bad_request, reason: "`#{name}` must be a string"}
  end

  defp parse_log_id(value) do
    case LogId.parse(value) do
      {:ok, log_id} -> {:ok, log_id}
      :error -> {:error, :bad_request, reason: "`log_id` must be a 24-char hex string"}
    end
  end

  defp validate_window(begin_at, end_at) do
    if DateTime.compare(begin_at, end_at) in [:lt, :eq] do
      :ok
    else
      {:error, :bad_request, reason: "`begin` must be less than or equal to `end`"}
    end
  end

  defp log_schema(%Portal.ChangeLog{}), do: PortalAPI.Schemas.Log.Change
  defp log_schema(%Portal.SessionLog{}), do: PortalAPI.Schemas.Log.Session
  defp log_schema(%Portal.FlowLog{}), do: PortalAPI.Schemas.Log.Flow
  defp log_schema(%Portal.APIRequestLog{}), do: PortalAPI.Schemas.Log.APIRequest

  defmodule Database do
    import Ecto.Query
    alias Portal.APIRequestLog
    alias Portal.ChangeLog
    alias Portal.FlowLog
    alias Portal.Safe
    alias Portal.SessionLog

    def list_logs(:change, subject, opts) do
      from(cl in ChangeLog, as: :logs)
      |> Safe.scoped(subject)
      |> Safe.list(__MODULE__.Change, opts)
    end

    def list_logs(:session, subject, opts) do
      from(sl in SessionLog, as: :logs)
      |> Safe.scoped(subject)
      |> Safe.list(__MODULE__.Session, opts)
    end

    def list_logs(:flow, subject, opts) do
      from(fl in FlowLog, as: :logs)
      |> Safe.scoped(subject)
      |> Safe.list(__MODULE__.Flow, opts)
    end

    def list_logs(:api_request, subject, opts) do
      from(arl in APIRequestLog, as: :logs)
      |> Safe.scoped(subject)
      |> Safe.list(__MODULE__.APIRequest, opts)
    end

    def fetch_log(type, log_id, subject) do
      result =
        type
        |> by_log_id_query(log_id)
        |> Safe.scoped(subject)
        |> Safe.one()

      case result do
        nil -> {:error, :not_found}
        {:error, :unauthorized} -> {:error, :unauthorized}
        log -> {:ok, log}
      end
    end

    defp by_log_id_query(:change, log_id) do
      from(cl in ChangeLog, as: :logs, where: cl.log_id == ^log_id)
    end

    defp by_log_id_query(:session, log_id) do
      from(sl in SessionLog, as: :logs, where: sl.log_id == ^log_id)
    end

    defp by_log_id_query(:flow, log_id) do
      from(fl in FlowLog, as: :logs, where: fl.log_id == ^log_id)
    end

    defp by_log_id_query(:api_request, log_id) do
      from(arl in APIRequestLog, as: :logs, where: arl.log_id == ^log_id)
    end

    defmodule Change do
      import Ecto.Query

      # change_log log_ids encode commit order, so they are the cursor.
      def cursor_fields do
        [{:logs, :desc, :log_id}]
      end

      def filters do
        [
          %Portal.Repo.Filter{name: :begin, type: :datetime, fun: &filter_by_begin/2},
          %Portal.Repo.Filter{name: :end, type: :datetime, fun: &filter_by_end/2},
          %Portal.Repo.Filter{
            name: :actor_id,
            type: {:string, :uuid},
            fun: &filter_by_actor_id/2
          },
          %Portal.Repo.Filter{
            name: :actor_email,
            type: {:string, :email},
            fun: &filter_by_actor_email/2
          }
        ]
      end

      defp filter_by_begin(queryable, %DateTime{} = begin_at) do
        {queryable, dynamic([logs: l], l.timestamp >= ^begin_at)}
      end

      defp filter_by_end(queryable, %DateTime{} = end_at) do
        {queryable, dynamic([logs: l], l.timestamp <= ^end_at)}
      end

      defp filter_by_actor_id(queryable, actor_id) do
        {queryable, dynamic([logs: l], fragment("?->>'actor_id' = ?", l.subject, ^actor_id))}
      end

      defp filter_by_actor_email(queryable, actor_email) do
        {queryable,
         dynamic([logs: l], fragment("?->>'actor_email' = ?", l.subject, ^actor_email))}
      end
    end

    defmodule Session do
      import Ecto.Query

      # session_log log_ids are random, so order by timestamp with the
      # log_id as a unique tie-breaker.
      def cursor_fields do
        [{:logs, :desc, :timestamp}, {:logs, :desc, :log_id}]
      end

      def filters do
        [
          %Portal.Repo.Filter{name: :begin, type: :datetime, fun: &filter_by_begin/2},
          %Portal.Repo.Filter{name: :end, type: :datetime, fun: &filter_by_end/2},
          %Portal.Repo.Filter{
            name: :actor_id,
            type: {:string, :uuid},
            fun: &filter_by_actor_id/2
          },
          %Portal.Repo.Filter{
            name: :actor_email,
            type: {:string, :email},
            fun: &filter_by_actor_email/2
          }
        ]
      end

      defp filter_by_begin(queryable, %DateTime{} = begin_at) do
        {queryable, dynamic([logs: l], l.timestamp >= ^begin_at)}
      end

      defp filter_by_end(queryable, %DateTime{} = end_at) do
        {queryable, dynamic([logs: l], l.timestamp <= ^end_at)}
      end

      defp filter_by_actor_id(queryable, actor_id) do
        {queryable, dynamic([logs: l], fragment("?->>'actor_id' = ?", l.subject, ^actor_id))}
      end

      # Matches the email snapshot taken at session creation, like change
      # and flow logs, so it survives actor deletion and email changes.
      defp filter_by_actor_email(queryable, actor_email) do
        {queryable,
         dynamic([logs: l], fragment("?->>'actor_email' = ?", l.subject, ^actor_email))}
      end
    end

    defmodule Flow do
      import Ecto.Query

      # flow_log log_ids are random, so order by when the flow started,
      # with the log_id as a unique tie-breaker.
      def cursor_fields do
        [{:logs, :desc, :flow_start}, {:logs, :desc, :log_id}]
      end

      def filters do
        [
          %Portal.Repo.Filter{name: :begin, type: :datetime, fun: &filter_by_begin/2},
          %Portal.Repo.Filter{name: :end, type: :datetime, fun: &filter_by_end/2},
          %Portal.Repo.Filter{
            name: :actor_id,
            type: {:string, :uuid},
            fun: &filter_by_actor_id/2
          },
          %Portal.Repo.Filter{
            name: :actor_email,
            type: {:string, :email},
            fun: &filter_by_actor_email/2
          }
        ]
      end

      # The window is a plain range over flow_start, the same way the other log
      # types filter on their one timestamp. flow_end is reported by the
      # gateway from its own clock and is never queried, so a flow whose
      # reported end precedes its start is listed like any other.
      #
      # flow_start is also the partition key, so both bounds prune.
      defp filter_by_begin(queryable, %DateTime{} = begin_at) do
        {queryable, dynamic([logs: l], l.flow_start >= ^begin_at)}
      end

      defp filter_by_end(queryable, %DateTime{} = end_at) do
        {queryable, dynamic([logs: l], l.flow_start <= ^end_at)}
      end

      # The `actor_id` / `actor_email` filter names are shared across all four
      # log types. A flow log only ever records the initiating Client's actor,
      # so matching them against the initiator columns is unambiguous.
      defp filter_by_actor_id(queryable, actor_id) do
        {queryable, dynamic([logs: l], l.initiator_actor_id == ^actor_id)}
      end

      # Flow logs snapshot the actor email at authorization time, so the filter
      # matches the email at flow time and survives actor deletion.
      defp filter_by_actor_email(queryable, actor_email) do
        {queryable, dynamic([logs: l], l.initiator_actor_email == ^actor_email)}
      end
    end

    defmodule APIRequest do
      import Ecto.Query

      # api_request_log log_ids are random, so order by insertion time with
      # the log_id as a unique tie-breaker.
      def cursor_fields do
        [{:logs, :desc, :inserted_at}, {:logs, :desc, :log_id}]
      end

      def filters do
        [
          %Portal.Repo.Filter{name: :begin, type: :datetime, fun: &filter_by_begin/2},
          %Portal.Repo.Filter{name: :end, type: :datetime, fun: &filter_by_end/2},
          %Portal.Repo.Filter{
            name: :actor_id,
            type: {:string, :uuid},
            fun: &filter_by_actor_id/2
          }
        ]
      end

      defp filter_by_begin(queryable, %DateTime{} = begin_at) do
        {queryable, dynamic([logs: l], l.inserted_at >= ^begin_at)}
      end

      defp filter_by_end(queryable, %DateTime{} = end_at) do
        {queryable, dynamic([logs: l], l.inserted_at <= ^end_at)}
      end

      defp filter_by_actor_id(queryable, actor_id) do
        {queryable, dynamic([logs: l], l.actor_id == ^actor_id)}
      end
    end
  end
end
