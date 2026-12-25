defmodule Octri.TelemetryTest do
  use ExUnit.Case, async: false

  alias Octri.Receiver

  @request %{trace_id: "4bf92f3577b34da6a3ce929d0e0e4736", span_id: "00f067aa0ba902b7"}

  defmodule Repo do
    use Ecto.Repo, otp_app: :octri, adapter: Ecto.Adapters.SQLite3
  end

  defmodule LateRepo do
    use Ecto.Repo, otp_app: :octri, adapter: Ecto.Adapters.SQLite3
  end

  setup do
    on_exit(fn ->
      for %{id: {Octri, _} = id} <- :telemetry.list_handlers([]), do: :telemetry.detach(id)
    end)

    %{receiver: Receiver.start()}
  end

  defp traced(fun), do: Octri.run_with_span_context(@request, fun)

  test "instrument turns a telemetry span into a sub-span", %{receiver: receiver} do
    Octri.instrument([:shop, :lookup], op: "cache")
    Octri.instrument([:shop, :named], name: &"named #{&1.sku}")

    span = fn event, result ->
      :telemetry.span(event, %{}, fn -> {result, %{sku: "a-1", result: result}} end)
    end

    span.([:shop, :lookup], :untraced)

    traced(fn ->
      span.([:shop, :lookup], {:ok, 1})
      span.([:shop, :named], {:error, :gone})
      catch_error(:telemetry.span([:shop, :named], %{sku: "b-2"}, fn -> raise "x" end))
    end)

    spans = Receiver.spans(receiver)
    assert map_size(spans) == 3

    assert %{"service" => "cache", "status" => "ok", "parentSpanId" => "00f067aa0ba902b7"} =
             spans["shop.lookup"]

    assert spans["named a-1"]["status"] == "error"
    assert spans["named b-2"]["status"] == "error"
  end

  test "Ecto queries are traced for repos started before and after", %{receiver: receiver} do
    start_supervised!({Repo, database: ":memory:", pool_size: 1})
    Octri.auto_instrument()
    Octri.auto_instrument()
    start_supervised!({LateRepo, database: ":memory:", pool_size: 1})

    traced(fn ->
      Repo.query!("SELECT 1 AS one, ? AS two, 3 AS three", ["hunter2"])
      Task.await(Task.async(fn -> LateRepo.query!("SELECT 2") end))
      assert {:error, _} = Repo.query("DELETE FROM missing WHERE id = 1 AND x = 2")
    end)

    spans = Receiver.spans(receiver)

    assert spans |> Map.keys() |> Enum.sort() == [
             "DELETE FROM missing WHERE id =",
             "SELECT 1 AS one, ? AS",
             "SELECT 2"
           ]

    assert spans["DELETE FROM missing WHERE id ="]["status"] == "error"

    assert %{"service" => "db", "status" => "ok", "startTime" => started, "endTime" => ended} =
             spans["SELECT 2"]

    assert started <= ended
    refute inspect(spans) =~ "hunter2"
  end

  defmodule Upstream do
    use Plug.Router
    plug :match
    plug :dispatch
    get "/broken", do: send_resp(conn, 503, "")
    match _, do: send_resp(conn, 200, "ok")
  end

  test "Finch requests are traced, except those to monitoring", %{receiver: receiver} do
    server =
      start_supervised!({Bandit, plug: Upstream, port: 0, ip: :loopback, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    start_supervised!({Finch, name: Client})
    Octri.auto_instrument(db: false)
    get = fn url -> :get |> Finch.build(url) |> Finch.request(Client) end

    traced(fn ->
      assert {:ok, _} = get.("http://127.0.0.1:#{port}/charges?key=secret")
      assert {:ok, _} = get.("http://127.0.0.1:#{port}/broken")
      assert {:error, _} = get.("http://127.0.0.1:1/down")
    end)

    spans = Receiver.spans(receiver)
    assert map_size(spans) == 3
    assert %{"status" => "ok", "service" => "http"} = spans["GET 127.0.0.1:#{port}/charges"]
    assert spans["GET 127.0.0.1:#{port}/broken"]["status"] == "error"
    assert spans["GET 127.0.0.1:1/down"]["status"] == "error"

    Receiver.start(url: "http://127.0.0.1:#{port}/monitoring")
    traced(fn -> get.("http://127.0.0.1:#{port}/monitoring/health") end)
    assert receiver |> Receiver.spans() |> map_size() == 3
  end

  test "Redix commands are traced", %{receiver: receiver} do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, _set} = :gen_tcp.recv(socket, 0)
      :ok = :gen_tcp.send(socket, "+OK\r\n")
      {:ok, _get} = :gen_tcp.recv(socket, 0)
      :gen_tcp.close(socket)
    end)

    connection = start_supervised!({Redix, host: "127.0.0.1", port: port, sync_connect: true})
    Octri.auto_instrument()

    ExUnit.CaptureLog.capture_log(fn ->
      traced(fn ->
        assert Redix.command(connection, ["SET", "session:1", "hunter2"]) == {:ok, "OK"}
        assert {:error, _closed} = Redix.command(connection, ["GET", "session:1"])
      end)
    end)

    assert %{
             "redis set" => %{"service" => "cache", "status" => "ok"},
             "redis get" => %{"status" => "error"}
           } =
             Receiver.spans(receiver)

    refute inspect(Receiver.payloads(receiver)) =~ "session:1"
  end

  test "a connected LiveView reports its exceptions, a first render leaves them to the plug",
       %{receiver: receiver} do
    Octri.auto_instrument()

    fail = fn transport, reason ->
      :telemetry.execute([:phoenix, :live_view, :handle_event, :exception], %{duration: 1}, %{
        socket: %{transport_pid: transport},
        kind: :error,
        reason: reason,
        stacktrace: []
      })
    end

    fail.(nil, %RuntimeError{message: "first render"})
    fail.(self(), %Plug.BadRequestError{})
    fail.(self(), %RuntimeError{message: "connected"})
    assert [%{"error" => %{"message" => "connected"}}] = Receiver.payloads(receiver)
  end

  test "a broken label does not detach the handler", %{receiver: receiver} do
    Octri.instrument([:shop, :label], name: fn metadata -> "label " <> metadata.sku end)

    traced(fn ->
      :telemetry.execute([:shop, :label, :stop], %{duration: 1}, %{})
      :telemetry.execute([:shop, :label, :stop], %{duration: 1}, %{sku: "a"})
    end)

    assert ["label a"] = receiver |> Receiver.spans() |> Map.keys()
  end
end
