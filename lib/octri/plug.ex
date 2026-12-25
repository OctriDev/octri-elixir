if Code.ensure_loaded?(Plug) do
  defmodule Octri.Plug do
    @moduledoc """
    Watches every request of a Phoenix endpoint or a `Plug.Router`.

        defmodule ShopWeb.Endpoint do
          use Phoenix.Endpoint, otp_app: :shop
          use Octri.Plug
          # ...
        end

    Each request becomes a span under the trace its `traceparent` header names.
    A failure is reported with the request's method, path and `x-request-id`, and
    then raised again, so error pages and logs stay as they were.

    A failure that stands for a status below 500, such as
    `Phoenix.Router.NoRouteError`, is the caller's and is not reported. That
    status is the one `Plug.Exception` gives it.

    It wraps the whole module rather than taking a place in the pipeline, because
    a plug never learns what became of the plugs after it. Put it in the endpoint
    only: a router underneath would report the same request a second time.
    """

    alias Octri.Failure
    alias Octri.Tracing

    @doc false
    defmacro __using__(_options) do
      quote do
        @before_compile Octri.Plug
      end
    end

    @doc false
    defmacro __before_compile__(_env) do
      quote do
        defoverridable call: 2

        def call(conn, options) do
          Octri.Plug.watch(conn, fn -> super(conn, options) end)
        end
      end
    end

    @doc false
    @spec watch(Plug.Conn.t(), (-> Plug.Conn.t())) :: Plug.Conn.t()
    def watch(conn, handle) do
      if Octri.enabled?(), do: watch_request(conn, handle), else: handle.()
    end

    defp watch_request(conn, handle) do
      trace = conn |> header("traceparent") |> Octri.trace_from_header()
      span_id = Octri.new_span_id()
      started = DateTime.utc_now()

      # One process can serve many requests of a connection.
      previous = Tracing.put(%{trace_id: trace.trace_id, span_id: span_id})

      try do
        handled = handle.()

        finish(
          conn,
          trace,
          span_id,
          started,
          if((handled.status || 200) >= 500, do: :error, else: :ok)
        )

        handled
      catch
        kind, reason ->
          {actual_kind, actual_reason, stacktrace} = Failure.unwrap(kind, reason, __STACKTRACE__)
          failed? = Failure.server_error?(actual_kind, actual_reason)

          if failed? do
            Octri.capture_error(actual_reason,
              kind: actual_kind,
              stacktrace: stacktrace,
              method: conn.method,
              path: conn.request_path,
              status_code: 500,
              request_id: request_id(conn, reason),
              trace: trace
            )
          end

          finish(conn, trace, span_id, started, if(failed?, do: :error, else: :ok))
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        Tracing.put(previous)
      end
    end

    defp finish(conn, trace, span_id, started, status) do
      Octri.capture_span(
        trace_id: trace.trace_id,
        span_id: span_id,
        parent_span_id: trace.parent_span_id,
        name: conn.method <> " " <> conn.request_path,
        start_time: started,
        end_time: DateTime.utc_now(),
        status: status
      )
    end

    # `Plug.RequestId` answers with an id of its own when the caller sent none.
    defp request_id(conn, reason) do
      header(conn, "x-request-id") || response_header(reason, "x-request-id") ||
        Logger.metadata()[:request_id]
    end

    defp header(conn, name), do: conn |> Plug.Conn.get_req_header(name) |> List.first()

    defp response_header(%Plug.Conn.WrapperError{conn: conn}, name) do
      conn |> Plug.Conn.get_resp_header(name) |> List.first()
    end

    defp response_header(_reason, _name), do: nil
  end
end
