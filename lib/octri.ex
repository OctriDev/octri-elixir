defmodule Octri do
  @moduledoc """
  Error and performance monitoring for Elixir applications.

  Configure it once, in `config/runtime.exs` or with `init/1`. Every other
  function does nothing until then.

      config :octri,
        url: "https://monitoring.example.com",
        token: System.get_env("OCTRI_TOKEN"),
        environment: "<your project id>",
        release: System.get_env("GIT_SHA")

  Reporting is best effort. No function here raises, waits for the network, or
  changes what your application does when monitoring is unreachable.

  `Octri.Plug` watches the requests of a Phoenix endpoint or a `Plug.Router`.
  """

  alias Octri.Config
  alias Octri.Delivery
  alias Octri.Failure
  alias Octri.Ids
  alias Octri.JSON
  alias Octri.Payload
  alias Octri.Redactor
  alias Octri.Span
  alias Octri.Stacktrace
  alias Octri.Tracing

  @max_request_id_length 200
  @default_flush_ms 5_000
  @levels ~w(debug info warning error fatal)
  @traceparent_length 55

  @typedoc "How serious an event is."
  @type level :: :debug | :info | :warning | :error | :fatal

  @typedoc "The trace a request belongs to, and the caller's span in it."
  @type trace_context :: %{
          required(:trace_id) => String.t(),
          optional(:parent_span_id) => String.t() | nil
        }

  @typedoc "The span that work started now belongs under."
  @type span_context :: %{trace_id: String.t(), span_id: String.t()}

  @typedoc "Options of `init/1`, also read from `config :octri`."
  @type config_option ::
          {:url, String.t() | nil}
          | {:token, String.t() | nil}
          | {:environment, String.t() | nil}
          | {:release, String.t() | nil}
          | {:in_app, [atom()]}
          | {:max_queue_size, pos_integer()}
          | {:http_client, http_client()}

  @typedoc """
  Sends one request: `fn url, headers, body -> {:ok, status} | {:error, reason} end`.
  """
  @type http_client ::
          (String.t(), [{String.t(), String.t()}], binary() ->
             {:ok, pos_integer()} | {:error, term()})

  @type event_option ::
          {:event_id, String.t()}
          | {:timestamp, DateTime.t() | NaiveDateTime.t() | String.t()}
          | {:level, level()}
          | {:operation_id, String.t()}
          | {:method, String.t()}
          | {:path, String.t()}
          | {:status_code, integer()}
          | {:latency_ms, number()}
          | {:attempt, integer()}
          | {:request_id, String.t()}
          | {:user, map() | keyword()}
          | {:tags, map() | keyword()}
          | {:context, map() | keyword()}
          | {:breadcrumbs, [map() | keyword()]}
          | {:fingerprint, String.t()}
          | {:trace, trace_context()}
          | {:span_id, String.t()}

  @type error_option ::
          {:stacktrace, Exception.stacktrace()}
          | {:kind, :error | :throw | :exit}
          | {:level, level()}
          | {:operation_id, String.t()}
          | {:method, String.t()}
          | {:path, String.t()}
          | {:status_code, integer()}
          | {:request_id, String.t()}
          | {:trace, trace_context()}

  @type span_option ::
          {:trace_id, String.t()}
          | {:span_id, String.t()}
          | {:parent_span_id, String.t() | nil}
          | {:name, String.t()}
          | {:service, String.t()}
          | {:operation_id, String.t()}
          | {:start_time, DateTime.t() | NaiveDateTime.t() | String.t()}
          | {:end_time, DateTime.t() | NaiveDateTime.t() | String.t()}
          | {:status, :ok | :error}

  # ── Setup ──────────────────────────────────────────────────────────────────

  @doc """
  Configures the reporter. Not needed when `config :octri` has a `:url`.

    * `:url` - base URL of the monitoring service. Monitoring stays off when it
      is missing or is not an HTTP address; `enabled?/0` tells.
    * `:token` - project ingest token. Leave it out only for an open self-hosted
      endpoint.
    * `:environment` - the dashboard project id that reports are filed under.
    * `:release` - the release this node is running, such as a commit SHA.
    * `:in_app` - your own applications, such as `[:shop, :shop_web]`. Their
      frames are the ones an error is grouped by. Worked out when left out; see
      the README for when to set it.
    * `:max_queue_size` - how many payloads may wait to be sent before new ones
      are dropped. Defaults to 1000.
    * `:http_client` - a function that sends the requests, for a proxy or a
      client you already run.
  """
  @doc group: :setup
  @spec init([config_option()] | map()) :: :ok
  def init(options) do
    Config.put(options)
  catch
    _kind, _reason -> Config.clear()
  end

  @doc "Whether reports are being sent."
  @doc group: :setup
  @spec enabled?() :: boolean()
  def enabled?, do: Config.get() != nil

  # ── Reporting ──────────────────────────────────────────────────────────────

  @doc """
  Logs an application event. A generated Octri SDK is not needed.

      Octri.capture_event("checkout.completed",
        user: %{id: customer.id},
        tags: %{region: "eu-west", plan: "growth"},
        context: %{order_id: order.id, total: order.total}
      )

  Set `:event_id` to make a retried delivery idempotent. Breadcrumbs are maps with
  `:timestamp`, `:type`, `:category`, `:level`, `:message` and `:data`.
  """
  @doc group: :reporting
  @spec capture_event(String.t(), [event_option()] | map()) :: :ok
  def capture_event(message, options \\ []) do
    safely(fn config ->
      options = Map.new(options)
      event_id = Ids.event_id(options[:event_id])
      tags = Map.merge(%{"octri.origin" => "standalone"}, string_keys(options[:tags]))

      send_payload(config, "/ingest", event_id, %{
        "eventId" => event_id,
        "timestamp" => Payload.timestamp(options[:timestamp]),
        "level" => level(options[:level], "info"),
        "message" => message |> to_string() |> String.replace_invalid(),
        "operationId" => options[:operation_id],
        "method" => options[:method],
        "path" => options[:path],
        "statusCode" => options[:status_code],
        "latencyMs" => options[:latency_ms],
        "attempt" => options[:attempt],
        "requestId" => options[:request_id],
        "environment" => config.environment,
        "release" => config.release,
        "user" => fields(options[:user]),
        "tags" => tags,
        "context" => fields(options[:context]),
        "breadcrumbs" => breadcrumbs(options[:breadcrumbs]),
        "fingerprint" => options[:fingerprint],
        "traceId" => options[:trace][:trace_id],
        "spanId" => options[:span_id]
      })
    end)
  end

  @doc """
  Reports a failure with its stack, tagged `octri.origin=server` and linked to the
  active request's trace.

      try do
        Payments.charge!(order)
      rescue
        error ->
          Octri.capture_error(error, stacktrace: __STACKTRACE__, method: "POST", path: "/orders")
          reraise error, __STACKTRACE__
      end

  Elixir only hands out the stacktrace inside `rescue` and `catch`, so pass it.
  Without it the report shows where this function was called.

  Anything else that describes a failure is accepted as well, such as the
  `reason` of an `{:error, reason}`. Give `kind: :throw` or `kind: :exit` with what
  a `catch` caught.
  """
  @doc group: :reporting
  @spec capture_error(term(), [error_option()] | map()) :: :ok
  def capture_error(reason, options \\ [])
  def capture_error(nil, _options), do: :ok

  def capture_error(reason, options) do
    safely(fn config ->
      options = Map.new(options)
      reason = if is_binary(reason), do: RuntimeError.exception(reason), else: reason
      stacktrace = options[:stacktrace] || Stacktrace.current()
      {kind, reason, stacktrace} = Failure.unwrap(options[:kind] || :error, reason, stacktrace)
      event_id = Ids.trace_id()

      send_payload(config, "/ingest", event_id, %{
        "eventId" => event_id,
        "timestamp" => Payload.timestamp(nil),
        "level" => level(options[:level], "error"),
        "method" => options[:method],
        "path" => options[:path],
        "operationId" => options[:operation_id],
        "statusCode" => options[:status_code],
        "requestId" => request_id_from_header(options[:request_id]),
        "environment" => config.environment,
        "release" => config.release,
        "traceId" => trace_id(options[:trace]),
        "spanId" => Ids.span_id(),
        "tags" => %{"octri.origin" => "server"},
        "error" => Failure.describe(kind, reason, stacktrace)
      })
    end)
  end

  @doc """
  Reports one finished span. Spans that share a trace id line up as one request
  waterfall.

  A span needs `:trace_id`, `:span_id`, `:name` and `:start_time`, and is ignored
  without them. `:service` defaults to `"server"` and `:status` to `:ok`.
  """
  @doc group: :reporting
  @spec capture_span([span_option()] | map()) :: :ok
  def capture_span(span) do
    safely(fn config ->
      span = Map.new(span)

      if reportable?(span) do
        send_payload(config, "/traces", span.trace_id <> ":" <> span.span_id, %{
          "service" => span[:service] || "server",
          "environment" => config.environment,
          "traceId" => span.trace_id,
          "spanId" => span.span_id,
          "parentSpanId" => span[:parent_span_id],
          "name" => span.name,
          "operationId" => span[:operation_id],
          "startTime" => Payload.timestamp(span.start_time),
          "endTime" => span[:end_time] && Payload.timestamp(span.end_time),
          "status" => if(span[:status] in [:error, "error"], do: "error", else: "ok")
        })
      end
    end)
  end

  # ── Tracing ────────────────────────────────────────────────────────────────

  @doc """
  Reads the trace from a `traceparent` header, or starts a new one.

      iex> Octri.trace_from_header("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01")
      %{trace_id: "4bf92f3577b34da6a3ce929d0e0e4736", parent_span_id: "00f067aa0ba902b7"}
  """
  @doc group: :tracing
  @spec trace_from_header(String.t() | nil) :: %{
          trace_id: String.t(),
          parent_span_id: String.t() | nil
        }
  def trace_from_header(header) do
    with true <- is_binary(header) and String.valid?(header),
         header = header |> String.trim() |> String.downcase(:ascii),
         true <- byte_size(header) == @traceparent_length,
         <<"00-", trace_id::binary-size(32), "-", span_id::binary-size(16), "-",
           flags::binary-size(2)>> <- header,
         true <-
           hex?(trace_id <> span_id <> flags) and not Ids.zero?(trace_id) and
             not Ids.zero?(span_id) do
      %{trace_id: trace_id, parent_span_id: span_id}
    else
      _invalid -> %{trace_id: Ids.trace_id(), parent_span_id: nil}
    end
  end

  @doc """
  The id a load balancer, a gateway or your own code put on the request, from
  `x-request-id`. Pass it to `capture_error/2` so the error can be found by the id
  the caller was given. Trimmed, cut to 200 characters, `nil` when blank.
  """
  @doc group: :tracing
  @spec request_id_from_header(String.t() | nil) :: String.t() | nil
  def request_id_from_header(value) when is_binary(value) do
    case value |> String.replace_invalid() |> String.trim() do
      "" -> nil
      id -> String.slice(id, 0, @max_request_id_length)
    end
  end

  def request_id_from_header(_value), do: nil

  @doc """
  The path of a request URL, without its query or fragment. Query strings carry
  reset tokens and API keys, so they do not belong in a report.

      iex> Octri.request_path("/reset?token=secret")
      "/reset"
  """
  @doc group: :tracing
  @spec request_path(String.t() | nil) :: String.t()
  def request_path(nil), do: ""
  def request_path(url) when is_binary(url), do: url |> String.split(["?", "#"], parts: 2) |> hd()

  @doc "A new span id: 16 hexadecimal characters."
  @doc group: :tracing
  @spec new_span_id() :: String.t()
  def new_span_id, do: Ids.span_id()

  @doc """
  The active span, or `nil` outside a request. A `Task` sees the span of the
  process that started it.
  """
  @doc group: :tracing
  @spec current_span_context() :: span_context() | nil
  def current_span_context, do: Tracing.current()

  @doc """
  Runs `fun` with `context` as the active span. `Octri.Plug` does this for each
  request. Call it yourself in a message consumer or a job, or to carry a span into
  a process you started with `spawn/1`.
  """
  @doc group: :tracing
  @spec run_with_span_context(span_context(), (-> result)) :: result when result: var
  def run_with_span_context(context, fun) when is_function(fun, 0) do
    previous = Tracing.put(context)

    try do
      fun.()
    after
      Tracing.put(previous)
    end
  end

  @doc """
  Opens a sub-span under the active span. Hand it to `finish_span/2` when the work
  is done. `with_span/3` does both, and nests what runs inside.

  `:op` colours the bar in the waterfall: `"db"`, `"cache"`, `"http"` and so on.
  Outside a request there is nothing to nest under, so nothing is reported.
  """
  @doc group: :tracing
  @spec start_span(String.t(), op: String.t()) :: Span.t()
  def start_span(name, options \\ []) do
    %Span{
      name: name,
      op: options[:op],
      parent: Tracing.current(),
      span_id: Ids.span_id(),
      start_time: DateTime.utc_now()
    }
  end

  @doc "Reports a span from `start_span/2`."
  @doc group: :tracing
  @spec finish_span(Span.t(), :ok | :error) :: :ok
  def finish_span(span, status \\ :ok)
  def finish_span(%Span{parent: nil}, _status), do: :ok

  def finish_span(%Span{} = span, status) do
    capture_span(
      trace_id: span.parent.trace_id,
      span_id: span.span_id,
      parent_span_id: span.parent.span_id,
      name: span.name,
      service: span.op,
      start_time: span.start_time,
      end_time: DateTime.utc_now(),
      status: status
    )
  end

  @doc """
  Times `fun` as a sub-span and returns what it returned.

      Octri.with_span("orders.list", [op: "db"], fn -> Orders.list() end)

  The span is an error when `fun` raises, throws or exits, and when it returns
  `:error` or an `{:error, _}` tuple.
  """
  @doc group: :tracing
  @spec with_span(String.t(), [op: String.t()], (-> result)) :: result when result: var
  def with_span(name, options \\ [], fun) when is_function(fun, 0) do
    case start_span(name, options) do
      %Span{parent: nil} ->
        fun.()

      span ->
        try do
          run_with_span_context(%{trace_id: span.parent.trace_id, span_id: span.span_id}, fun)
        catch
          kind, reason ->
            finish_span(span, :error)
            :erlang.raise(kind, reason, __STACKTRACE__)
        else
          result ->
            finish_span(span, outcome(result))
            result
        end
    end
  end

  # ── Instrumentation ────────────────────────────────────────────────────────

  @doc """
  Traces the outbound calls made during a request, with no change to the code that
  makes them. Call it once, when your application starts.

    * `:http` - requests made with Finch, and so with Req.
    * `:db` - Ecto queries of every repo, and Redix commands.
    * `:live_view` - reports exceptions raised in a connected LiveView, which no
      request leads to.

  All are on by default. They listen to the `:telemetry` events these libraries
  publish, so one that is not installed costs nothing.
  """
  @doc group: :instrumentation
  @spec auto_instrument(http: boolean(), db: boolean(), live_view: boolean()) :: :ok
  def auto_instrument(options \\ []) do
    Octri.Telemetry.auto_instrument(options)
  catch
    _kind, _reason -> :ok
  end

  @doc """
  Turns a `:telemetry.span/3` event into a sub-span.

      Octri.instrument([:shop, :catalog, :lookup], op: "cache")

  `:name` labels the bar: a string, or a function of the event's metadata. It
  defaults to the event's own name.
  """
  @doc group: :instrumentation
  @spec instrument([atom(), ...], op: String.t(), name: String.t() | (map() -> String.t())) :: :ok
  def instrument(event_prefix, options \\ []) do
    Octri.Telemetry.instrument(event_prefix, options)
  catch
    _kind, _reason -> :ok
  end

  @doc """
  Wraps a function of up to four arguments so that each call becomes a sub-span.

      load = Octri.instrument_function(&Orders.load/1, "orders.load", op: "db")
  """
  @doc group: :instrumentation
  @spec instrument_function(fun, String.t(), op: String.t()) :: fun when fun: function()
  def instrument_function(fun, name, options \\ [])

  def instrument_function(fun, name, options) when is_function(fun, 0) do
    fn -> with_span(name, options, fun) end
  end

  def instrument_function(fun, name, options) when is_function(fun, 1) do
    fn a -> with_span(name, options, fn -> fun.(a) end) end
  end

  def instrument_function(fun, name, options) when is_function(fun, 2) do
    fn a, b -> with_span(name, options, fn -> fun.(a, b) end) end
  end

  def instrument_function(fun, name, options) when is_function(fun, 3) do
    fn a, b, c -> with_span(name, options, fn -> fun.(a, b, c) end) end
  end

  def instrument_function(fun, name, options) when is_function(fun, 4) do
    fn a, b, c, d -> with_span(name, options, fn -> fun.(a, b, c, d) end) end
  end

  def instrument_function(fun, _name, _options), do: fun

  # ── Redaction ──────────────────────────────────────────────────────────────

  @doc """
  Redacts more key names, on top of the built-in list. Matching ignores case and
  separators and is a substring test, so `:account` also covers `:account_number`.

      Octri.add_scrub_fields([:account_number, "otp"])
  """
  @doc group: :redaction
  @spec add_scrub_fields([atom() | String.t()] | atom() | String.t()) :: :ok
  def add_scrub_fields(fields), do: fields |> List.wrap() |> Redactor.add_keys()

  @doc """
  Runs a function on every payload just before it is sent. Return the payload to
  send it, or `nil` to drop it. Pass `nil` to remove the function.

      Octri.set_before_send(fn payload ->
        if payload["path"] == "/health", do: nil, else: payload
      end)

  The payload is a map with string keys all the way down, named as they are sent.
  Redaction runs afterwards, so the function cannot leak a credential by accident.
  A payload whose function raises is dropped.
  """
  @doc group: :redaction
  @spec set_before_send((map() -> map() | nil) | nil) :: :ok
  def set_before_send(hook), do: Config.put_before_send(hook)

  # ── Delivery ───────────────────────────────────────────────────────────────

  @doc """
  Waits until everything captured so far was sent, for at most `timeout`
  milliseconds. Returns `false` when that was not enough.
  """
  @doc group: :delivery
  @spec flush(timeout()) :: boolean()
  def flush(timeout \\ @default_flush_ms), do: Delivery.flush(timeout)

  @doc """
  Stops accepting reports, then waits for the queued ones as `flush/1` does.
  `init/1` turns reporting back on.

  Your application does not have to call this: what is queued is sent when the
  `:octri` application stops, for up to two seconds.
  """
  @doc group: :delivery
  @spec shutdown(timeout()) :: boolean()
  def shutdown(timeout \\ @default_flush_ms) do
    Config.clear()
    flush(timeout)
  end

  # ── Internals ──────────────────────────────────────────────────────────────

  @doc false
  @spec record_span(String.t(), String.t() | nil, [span_option()]) :: :ok
  def record_span(name, op, options) do
    case Tracing.current() do
      nil ->
        :ok

      parent ->
        capture_span(
          [
            trace_id: parent.trace_id,
            span_id: Ids.span_id(),
            parent_span_id: parent.span_id,
            name: name,
            service: op
          ] ++ options
        )
    end
  end

  # Whatever goes wrong while describing something stays in here.
  defp safely(report) do
    case Config.get() do
      nil ->
        :ok

      config ->
        _result = Delivery.full?(config) or report.(config)
        :ok
    end
  catch
    _kind, _reason -> :ok
  end

  # The last thing every payload passes through. Both the hook and the redaction
  # live here rather than in the capture functions, so nothing can be reported
  # around them.
  defp send_payload(config, path, key, payload) do
    if Ids.idempotency_key?(key) and (config.token == nil or Ids.header_safe?(config.token)) do
      payload = Map.reject(payload, fn {_name, value} -> value == nil end)

      case before_send(Config.before_send(), payload) do
        nil ->
          :dropped

        payload ->
          body = payload |> Payload.scrub() |> JSON.encode() |> IO.iodata_to_binary()
          Delivery.add(config, path, body, key)
      end
    end
  end

  defp before_send(nil, payload), do: payload

  defp before_send(hook, payload) do
    case hook.(Payload.snapshot(payload)) do
      payload when is_map(payload) -> payload
      _dropped -> nil
    end
  end

  defp reportable?(span) do
    Enum.all?([:trace_id, :span_id, :name], &present?(span[&1])) and span[:start_time] != nil and
      not (byte_size(span.trace_id) == 32 and Ids.zero?(span.trace_id)) and
      not (byte_size(span.span_id) == 16 and Ids.zero?(span.span_id))
  end

  defp present?(value), do: is_binary(value) and String.valid?(value) and String.trim(value) != ""

  defp trace_id(%{trace_id: trace_id}), do: trace_id

  defp trace_id(_none) do
    case Tracing.current() do
      nil -> Ids.trace_id()
      context -> context.trace_id
    end
  end

  defp level(level, default) do
    name = to_string(level)
    if name in @levels, do: name, else: default
  end

  defp outcome(:error), do: :error

  defp outcome(result)
       when is_tuple(result) and tuple_size(result) > 0 and elem(result, 0) == :error, do: :error

  defp outcome(_result), do: :ok

  defp hex?(text),
    do: for(<<byte <- text>>, byte not in ?0..?9 and byte not in ?a..?f, do: byte) == []

  defp fields(nil), do: nil
  defp fields(fields), do: string_keys(fields)

  defp string_keys(nil), do: %{}
  defp string_keys(%_struct{} = struct), do: struct
  defp string_keys(fields), do: Map.new(fields, fn {key, value} -> {Payload.key(key), value} end)

  defp breadcrumbs(nil), do: nil

  defp breadcrumbs(breadcrumbs) do
    Enum.map(breadcrumbs, fn breadcrumb ->
      breadcrumb = string_keys(breadcrumb)

      case breadcrumb do
        %{"timestamp" => timestamp} -> %{breadcrumb | "timestamp" => Payload.timestamp(timestamp)}
        _untimed -> breadcrumb
      end
    end)
  end
end
