defmodule OctriTest do
  use ExUnit.Case, async: false

  alias Octri.Receiver

  doctest Octri, only: [trace_from_header: 1, request_path: 1]

  @trace_id "4bf92f3577b34da6a3ce929d0e0e4736"
  @span_id "00f067aa0ba902b7"
  @request %{trace_id: @trace_id, span_id: @span_id}

  setup context do
    %{receiver: Receiver.start(Map.get(context, :config, []))}
  end

  defmodule Hostile do
    defexception [:x]
    @impl Exception
    def message(_), do: raise("no message")
  end

  # ── Events, errors and spans ───────────────────────────────────────────────

  test "capture_event sends a standalone idempotent event", %{receiver: receiver} do
    Octri.capture_event("checkout.completed",
      event_id: "event-123",
      tags: %{plan: "growth"},
      context: %{order_id: "order-1"}
    )

    assert [request] = Receiver.requests(receiver)
    assert request.url == "https://monitoring.example.com/ingest"

    assert request.headers == %{
             "content-type" => "application/json",
             "idempotency-key" => "event-123",
             "user-agent" => "octri-elixir/1.0.0"
           }

    assert {:ok, _time, 0} = DateTime.from_iso8601(request.body["timestamp"])

    assert Map.delete(request.body, "timestamp") == %{
             "eventId" => "event-123",
             "level" => "info",
             "message" => "checkout.completed",
             "environment" => "project-1",
             "tags" => %{"octri.origin" => "standalone", "plan" => "growth"},
             "context" => %{"order_id" => "order-1"}
           }
  end

  @tag config: [token: "ingest-token", release: "abc123"]
  test "capture_event sends every option", %{receiver: receiver} do
    Octri.capture_event("retrying", %{
      event_id: "e1",
      timestamp: ~U[2026-12-22 10:00:00Z],
      level: :warning,
      operation_id: "createOrder",
      method: "POST",
      path: "/orders",
      status_code: 503,
      latency_ms: 12.5,
      attempt: 2,
      request_id: "req_1",
      user: %{id: "u_1"},
      breadcrumbs: [
        [timestamp: ~N[2026-12-22 09:59:00], type: "http", level: :debug, data: %{host: "pay"}]
      ],
      fingerprint: "retry",
      trace: %{trace_id: @trace_id},
      span_id: @span_id
    })

    assert [request] = Receiver.requests(receiver)
    assert request.headers["authorization"] == "Bearer ingest-token"

    assert request.raw ==
             ~s({"attempt":2,"breadcrumbs":[{"data":{"host":"pay"},"level":"debug","timestamp":"2026-12-22T09:59:00.000Z","type":"http"}],) <>
               ~s("environment":"project-1","eventId":"e1","fingerprint":"retry","latencyMs":12.5,"level":"warning","message":"retrying",) <>
               ~s("method":"POST","operationId":"createOrder","path":"/orders","release":"abc123","requestId":"req_1",) <>
               ~s("spanId":"#{@span_id}","statusCode":503,"tags":{"octri.origin":"standalone"},"timestamp":"2026-12-22T10:00:00.000Z",) <>
               ~s("traceId":"#{@trace_id}","user":{"id":"u_1"}})
  end

  test "capture_error describes the failure and joins the active trace", %{receiver: receiver} do
    Octri.run_with_span_context(@request, fn ->
      Octri.capture_error(%KeyError{key: :id, term: %{}},
        method: "GET",
        path: "/orders",
        status_code: 500,
        request_id: " req_42 "
      )
    end)

    assert [report] = Receiver.payloads(receiver)
    assert report["traceId"] == @trace_id
    assert report["spanId"] =~ ~r/^[0-9a-f]{16}$/
    assert report["level"] == "error"
    assert report["requestId"] == "req_42"
    assert report["statusCode"] == 500
    assert report["tags"] == %{"octri.origin" => "server"}
    assert report["error"]["name"] == "KeyError"
    assert report["error"]["message"] =~ "key :id not found in"
    assert report["error"]["stack"] =~ "** (KeyError) key :id not found"
    refute Map.has_key?(report, "parentSpanId")
  end

  test "anything can be a failure", %{receiver: receiver} do
    Octri.capture_error("payments are down")
    Octri.capture_error({:error, :timeout})
    Octri.capture_error(:badarith)
    Octri.capture_error(:oops, kind: :throw)
    Octri.capture_error({:shutdown, :gone}, kind: :exit)
    Octri.capture_error(nil)
    Octri.capture_error(%Hostile{})

    errors =
      for %{"error" => error} <- Receiver.payloads(receiver),
          do: {error["name"], error["message"]}

    assert [
             {"RuntimeError", "payments are down"},
             {"ErlangError", "Erlang error: {:error, :timeout}"},
             {"ArithmeticError", "bad argument in arithmetic expression"},
             {"throw", ":oops"},
             {"exit", "shutdown: :gone"},
             {"OctriTest.Hostile", _whatever_elixir_says}
           ] = errors
  end

  test "invalid spans are suppressed", %{receiver: receiver} do
    now = DateTime.utc_now()
    span = [trace_id: "trace-1", span_id: "span-1", name: "test", start_time: now]

    Octri.capture_span([])

    for field <- [:trace_id, :span_id, :name],
        do: Octri.capture_span(Keyword.put(span, field, " "))

    Octri.capture_span(Keyword.delete(span, :start_time))
    Octri.capture_span(Keyword.put(span, :trace_id, String.duplicate("0", 32)))
    Octri.capture_span(Keyword.put(span, :span_id, String.duplicate("0", 16)))
    assert Receiver.payloads(receiver) == []

    Octri.capture_span(span ++ [end_time: now, status: :error])
    assert [request] = Receiver.requests(receiver)
    assert request.url == "https://monitoring.example.com/traces"
    assert request.headers["idempotency-key"] == "trace-1:span-1"
    assert %{"status" => "error", "service" => "server"} = request.body
    refute Map.has_key?(request.body, "parentSpanId")
  end

  test "unsafe event ids are replaced", %{receiver: receiver} do
    for id <- [
          "  event-123  ",
          " \t ",
          "bad\r\nX-Injected: true",
          String.duplicate("x", 257),
          "é",
          <<255>>,
          7
        ] do
      Octri.capture_event("test", event_id: id)
    end

    assert ["event-123" | replaced] = receiver |> Receiver.payloads() |> Enum.map(& &1["eventId"])
    assert length(replaced) == 6
    assert Enum.all?(replaced, &(&1 =~ ~r/^[0-9a-f]{32}$/))
  end

  @tag config: [token: "token\r\nX-Injected: true"]
  test "an unsafe token is never sent", %{receiver: receiver} do
    Octri.capture_event("suppressed")
    assert Receiver.payloads(receiver) == []
  end

  test "bad input is dropped and never raised", %{receiver: receiver} do
    assert :ok = Octri.capture_event({:not, :text})
    assert :ok = Octri.capture_event("x", tags: 7)
    assert :ok = Octri.capture_event("x", :options)
    assert :ok = Octri.capture_event("x", timestamp: ~N[2026-01-01 00:00:00], trace: 9)
    assert :ok = Octri.capture_error("x", stacktrace: :nope)
    assert :ok = Octri.capture_span(nil)
    assert :ok = Octri.capture_event("x", level: :loud)
    assert [%{"level" => "info"}] = Receiver.payloads(receiver)
  end

  test "an unusable url leaves monitoring off" do
    for url <- [nil, "", "not a url", "ftp://monitoring.example.com", "https://", 7] do
      assert :ok = Octri.init(url: url)
      refute Octri.enabled?()
      assert :ok = Octri.capture_event("nothing")
    end

    assert :ok = Octri.init(:nonsense)
    refute Octri.enabled?()
  end

  # ── Trace helpers ──────────────────────────────────────────────────────────

  test "trace_from_header trims valid context and rejects zero identifiers" do
    assert Octri.trace_from_header("  00-4BF92F3577B34DA6A3CE929D0E0E4736-00F067AA0BA902B7-01  ") ==
             %{trace_id: @trace_id, parent_span_id: @span_id}

    for header <- [
          nil,
          "",
          "nonsense",
          <<255>>,
          "01-#{@trace_id}-#{@span_id}-01",
          "00-#{@trace_id}-#{@span_id}-zz",
          "00-#{String.duplicate("0", 32)}-#{@span_id}-01",
          "00-#{@trace_id}-#{String.duplicate("0", 16)}-01"
        ] do
      assert %{trace_id: trace_id, parent_span_id: nil} = Octri.trace_from_header(header)
      assert trace_id =~ ~r/^[0-9a-f]{32}$/
    end
  end

  test "small helpers" do
    assert Octri.request_id_from_header(" req_42 ") == "req_42"
    assert Octri.request_id_from_header("   ") == nil
    assert Octri.request_id_from_header(nil) == nil
    assert String.length(Octri.request_id_from_header(String.duplicate("x", 300))) == 200
    assert Octri.request_path("/orders#note") == "/orders"
    assert Octri.request_path(nil) == ""
    assert Octri.new_span_id() =~ ~r/^[0-9a-f]{16}$/
  end

  # ── Spans around work ──────────────────────────────────────────────────────

  test "spans nest, across tasks as well", %{receiver: receiver} do
    result =
      Octri.run_with_span_context(@request, fn ->
        Octri.with_span("outer", [op: "db"], fn ->
          Octri.with_span("inner", [op: "cache"], fn -> :ok end)
          Task.await(Task.async(fn -> Octri.with_span("task", fn -> :ok end) end))
          "manual" |> Octri.start_span() |> Octri.finish_span()
          42
        end)
      end)

    assert result == 42
    assert Octri.current_span_context() == nil

    spans = Receiver.spans(receiver)
    outer = spans["outer"]
    assert outer["parentSpanId"] == @span_id
    assert outer["service"] == "db"
    assert spans["inner"]["service"] == "cache"
    assert spans["manual"]["service"] == "server"

    for name <- ~w(inner task manual) do
      assert spans[name]["parentSpanId"] == outer["spanId"]
      assert spans[name]["traceId"] == @trace_id
    end
  end

  test "a failure marks the span and reaches the caller", %{receiver: receiver} do
    Octri.run_with_span_context(@request, fn ->
      assert_raise ArgumentError, fn ->
        Octri.with_span("raised", fn -> raise ArgumentError end)
      end

      assert catch_throw(Octri.with_span("thrown", fn -> throw(:x) end)) == :x
      assert catch_exit(Octri.with_span("exited", fn -> exit(:x) end)) == :x
      assert Octri.with_span("returned", fn -> {:error, :x} end) == {:error, :x}
      assert Octri.with_span("fine", fn -> {:ok, :x} end) == {:ok, :x}
      assert Octri.current_span_context() == @request
    end)

    statuses = Map.new(Receiver.spans(receiver), fn {name, span} -> {name, span["status"]} end)

    assert statuses == %{
             "raised" => "error",
             "thrown" => "error",
             "exited" => "error",
             "returned" => "error",
             "fine" => "ok"
           }
  end

  test "outside a request nothing is reported", %{receiver: receiver} do
    assert Octri.with_span("orphan", fn -> 1 end) == 1
    assert :ok = "orphan" |> Octri.start_span() |> Octri.finish_span()
    assert Receiver.payloads(receiver) == []
  end

  test "instrument_function wraps plain functions", %{receiver: receiver} do
    five = fn a, b, c, d, e -> a + b + c + d + e end
    assert Octri.instrument_function(five, "five") == five

    Octri.run_with_span_context(@request, fn ->
      assert Octri.instrument_function(fn -> 0 end, "0").() == 0
      assert Octri.instrument_function(&abs/1, "1", op: "cache").(-1) == 1
      assert Octri.instrument_function(&+/2, "2").(1, 1) == 2
      assert Octri.instrument_function(fn a, b, c -> a + b + c end, "3").(1, 1, 1) == 3
      assert Octri.instrument_function(fn a, b, c, d -> a + b + c + d end, "4").(1, 1, 1, 1) == 4
    end)

    assert receiver |> Receiver.spans() |> Map.keys() == ~w(0 1 2 3 4)
  end
end
