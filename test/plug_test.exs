# Phoenix reads these while it compiles an endpoint.
for endpoint <- [Octri.PlugTest.Endpoint, Octri.PlugTest.FirstEndpoint] do
  Application.put_env(:octri, endpoint,
    render_errors: [formats: [json: Octri.PlugTest.ErrorPage], layout: false],
    server: false
  )
end

defmodule Octri.PlugTest do
  use ExUnit.Case, async: false

  alias Octri.Receiver

  @traceparent "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

  defmodule Router do
    use Plug.Router
    use Octri.Plug

    plug Plug.RequestId
    plug :match
    plug :dispatch

    get "/orders" do
      Octri.with_span("orders.list", [op: "db"], fn -> :ok end)
      send_resp(conn, 200, "ok")
    end

    post "/orders/:id", do: raise("payments timed out for #{conn.params["id"]}")
    get "/refused", do: fail(conn, fn -> raise(Plug.BadRequestError) end)
    get "/unavailable", do: send_resp(conn, 503, "")
    get "/thrown", do: fail(conn, fn -> throw(:oops) end)
    get "/exited", do: fail(conn, fn -> exit(:oops) end)
    get "/shutdown", do: fail(conn, fn -> exit(:shutdown) end)
    get "/hung_up", do: fail(conn, fn -> raise(Bandit.TransportError, message: "closed") end)
    match _, do: send_resp(conn, 404, "")

    defp fail(%Plug.Conn{}, failure), do: failure.()
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :octri
    use Octri.Plug

    plug Octri.PlugTest.Endpoint.Shop

    defmodule Shop do
      use Phoenix.Router
      get "/orders", Octri.PlugTest.OrdersController, :index
    end
  end

  defmodule FirstEndpoint do
    use Octri.Plug
    use Phoenix.Endpoint, otp_app: :octri
    plug Octri.PlugTest.Endpoint.Shop
  end

  defmodule OrdersController do
    use Phoenix.Controller, formats: []
    def index(_conn, _params), do: raise("boom")
  end

  defmodule ErrorPage do
    def render(template, _assigns), do: "sorry #{template}"
  end

  setup context do
    %{receiver: if(context[:off], do: nil, else: Receiver.start())}
  end

  defp request(
         method,
         path,
         headers \\ [{"traceparent", @traceparent}, {"x-request-id", "request-id-of-the-caller"}]
       ) do
    Enum.reduce(headers, Plug.Test.conn(method, path), fn {name, value}, conn ->
      Plug.Conn.put_req_header(conn, name, value)
    end)
  end

  defp call(conn, plug \\ Router), do: plug.call(conn, plug.init([]))

  defp request_span(receiver), do: receiver |> Receiver.payloads("/traces") |> List.last()

  test "an exception is reported under the caller's trace and raised again", %{receiver: receiver} do
    error =
      assert_raise Plug.Conn.WrapperError, fn ->
        call(request(:post, "/orders/42?token=secret"))
      end

    assert %RuntimeError{} = error.reason

    assert [report] = Receiver.payloads(receiver, "/ingest")
    assert report["traceId"] == "4bf92f3577b34da6a3ce929d0e0e4736"
    assert report["requestId"] == "request-id-of-the-caller"
    assert report["method"] == "POST"
    assert report["path"] == "/orders/42"
    assert report["statusCode"] == 500
    assert report["error"]["name"] == "RuntimeError"
    assert report["error"]["message"] == "payments timed out for 42"
    assert %{"inApp" => true, "filename" => "test/plug_test.exs"} = hd(report["error"]["frames"])

    span = request_span(receiver)
    assert span["name"] == "POST /orders/42"
    assert span["parentSpanId"] == "00f067aa0ba902b7"
    assert span["traceId"] == report["traceId"]
    assert span["status"] == "error"
  end

  test "without headers the id given to the caller is still found", %{receiver: receiver} do
    assert_raise Plug.Conn.WrapperError, fn -> call(request(:post, "/orders/42", [])) end
    assert [report] = Receiver.payloads(receiver, "/ingest")
    assert byte_size(report["requestId"]) >= 20
    assert report["traceId"] == request_span(receiver)["traceId"]
    refute Map.has_key?(request_span(receiver), "parentSpanId")
  end

  test "sub-spans nest under the request, and the process is left clean", %{receiver: receiver} do
    assert %{status: 200} = call(request(:get, "/orders"))
    assert Octri.current_span_context() == nil
    assert [sub, request] = Receiver.payloads(receiver, "/traces")
    assert sub["parentSpanId"] == request["spanId"]
    assert %{"name" => "GET /orders", "status" => "ok", "service" => "server"} = request
  end

  test "throws and exits are failures too", %{receiver: receiver} do
    assert catch_throw(call(request(:get, "/thrown"))) == :oops
    assert catch_exit(call(request(:get, "/exited"))) == :oops

    assert ["throw", "exit"] =
             for(%{"error" => error} <- Receiver.payloads(receiver), do: error["name"])

    assert Octri.current_span_context() == nil
  end

  test "what is not the service's fault is not reported", %{receiver: receiver} do
    assert %{reason: %Plug.BadRequestError{}} = catch_error(call(request(:get, "/refused")))

    assert catch_exit(call(request(:get, "/shutdown"))) == :shutdown
    assert catch_error(call(request(:get, "/hung_up")))
    assert %{status: 404} = call(request(:get, "/missing"))
    assert Receiver.payloads(receiver, "/ingest") == []
    assert receiver |> Receiver.payloads("/traces") |> Enum.all?(&(&1["status"] == "ok"))

    assert %{status: 503} = call(request(:get, "/unavailable"))
    assert request_span(receiver)["status"] == "error"
  end

  @tag :off
  test "without a configuration the pipeline runs untouched" do
    refute Octri.enabled?()
    assert %{status: 200} = call(request(:get, "/orders"))
  end

  for endpoint <- [Endpoint, FirstEndpoint] do
    test "#{inspect(endpoint)} serves its error page and reports the exception", %{
      receiver: receiver
    } do
      endpoint = unquote(endpoint)

      ExUnit.CaptureLog.capture_log(fn ->
        start_supervised!(endpoint)
        assert catch_error(call(request(:get, "/orders"), endpoint))
        assert %{status: 404} = call(request(:get, "/nowhere"), endpoint)
      end)

      assert_received {:plug_conn, :sent}
      assert_received {_ref, {500, _headers, "\"sorry 500.json\""}}

      assert [%{"error" => %{"message" => "boom"}, "path" => "/orders"}] =
               Receiver.payloads(receiver, "/ingest")

      statuses = Map.new(Receiver.payloads(receiver, "/traces"), &{&1["name"], &1["status"]})
      assert statuses == %{"GET /orders" => "error", "GET /nowhere" => "ok"}
    end
  end
end
