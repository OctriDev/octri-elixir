defmodule Octri.DeliveryTest do
  use ExUnit.Case, async: false

  alias Octri.Receiver

  # A service that answers nothing until the test says so.
  defp gated(options \\ []) do
    gate = start_supervised!({Agent, fn -> :closed end}, id: :gate)
    respond = Keyword.get(options, :respond, fn _body -> {:ok, 202} end)

    answer = fn body ->
      wait_for(gate)
      respond.(body)
    end

    receiver = Receiver.start([answer: answer] ++ Keyword.delete(options, :respond))
    {receiver, fn -> Agent.update(gate, fn _ -> :open end) end}
  end

  defp wait_for(gate) do
    if Agent.get(gate, & &1) == :closed do
      Process.sleep(5)
      wait_for(gate)
    end
  end

  test "payloads that pile up are sent together in order" do
    {receiver, open} = gated()
    for index <- 1..120, do: Octri.capture_event("event #{index}")
    Octri.capture_span(trace_id: "t", span_id: "s", name: "span", start_time: DateTime.utc_now())
    open.()

    messages = receiver |> Receiver.payloads("/ingest") |> Enum.map(& &1["message"])
    assert messages == for(index <- 1..120, do: "event #{index}")

    requests = Receiver.requests(receiver)
    assert length(requests) in 4..5
    assert Enum.all?(requests, &(not is_list(&1.body) or length(&1.body) in 2..50))

    assert requests |> Enum.uniq_by(& &1.headers["idempotency-key"]) |> length() ==
             length(requests)

    assert List.last(requests).url =~ "/traces"
  end

  test "interleaved events and spans still share requests" do
    {receiver, open} = gated()

    for index <- 1..40 do
      Octri.capture_event("event #{index}")

      Octri.capture_span(
        trace_id: "t",
        span_id: "s#{index}",
        name: "span",
        start_time: DateTime.utc_now()
      )
    end

    flushed = Task.async(fn -> Octri.flush() end)
    Process.sleep(20)
    for index <- 1..40, do: Octri.capture_event("later #{index}")
    open.()
    assert Task.await(flushed)

    messages = receiver |> Receiver.payloads("/ingest") |> Enum.map(& &1["message"])
    assert messages == for(name <- ~w(event later), index <- 1..40, do: "#{name} #{index}")
    assert length(Receiver.payloads(receiver, "/traces")) == 40
    assert length(Receiver.requests(receiver)) in 3..6
  end

  test "a refused batch is sent again one by one" do
    {receiver, open} =
      gated(respond: fn body -> if body =~ ~r/^\[|poison/, do: {:ok, 400}, else: {:ok, 202} end)

    for message <- ~w(first good poison fine), do: Octri.capture_event(message)
    open.()

    alone = for %{body: %{"message" => message}} <- Receiver.requests(receiver), do: message
    assert alone == ~w(first good poison fine)
  end

  test "a full queue drops new payloads without waiting" do
    {receiver, open} = gated(max_queue_size: 10)
    {micros, _} = :timer.tc(fn -> for _ <- 1..5_000, do: Octri.capture_event("event") end)
    assert micros < 2_000_000
    open.()

    assert length(Receiver.payloads(receiver)) == 10
    Octri.capture_event("room again")
    assert length(Receiver.payloads(receiver)) == 11
  end

  test "flush reports whether it finished" do
    assert Octri.flush(0)
    {_receiver, open} = gated()
    Octri.capture_event("slow")
    refute Octri.flush(50)
    open.()
    assert Octri.flush()
  end

  test "shutdown sends what is queued and stops accepting more" do
    receiver = Receiver.start()
    Octri.capture_event("last words")
    assert Octri.shutdown()
    refute Octri.enabled?()
    Octri.capture_event("too late")
    assert [%{"message" => "last words"}] = Receiver.payloads(receiver)
  end

  test "a failing client is suppressed and the queue moves on" do
    for failure <- [
          fn _ -> raise "x" end,
          fn _ -> exit(:x) end,
          fn _ -> throw(:x) end,
          fn _ -> {:error, :x} end
        ] do
      receiver = Receiver.start(answer: failure)
      Octri.capture_event("lost")
      assert Octri.flush()
      Octri.capture_event("next")
      assert length(Receiver.payloads(receiver)) == 2
    end
  end

  test "a sender that is killed does not stop the queue" do
    parent = self()

    answer = fn _body ->
      send(parent, {:sender, self()})
      Process.sleep(50)
      {:ok, 202}
    end

    receiver = Receiver.start(answer: answer)
    Octri.capture_event("one")
    assert_receive {:sender, sender}
    Process.exit(sender, :kill)
    Octri.capture_event("two")
    assert length(Receiver.payloads(receiver)) == 2
  end

  test "the queue survives a crash of its process" do
    receiver = Receiver.start(max_queue_size: 1)
    delivery = Process.whereis(Octri.Delivery)
    monitor = Process.monitor(delivery)
    Process.exit(delivery, :kill)
    assert_receive {:DOWN, ^monitor, :process, _pid, :killed}
    wait_until(fn -> Process.whereis(Octri.Delivery) end)

    Octri.capture_event("after the crash")
    assert [%{"message" => "after the crash"}] = Receiver.payloads(receiver)
  end

  test "stopping the application sends what is queued" do
    {receiver, open} = gated()
    for index <- 1..3, do: Octri.capture_event("event #{index}")
    spawn(fn -> Process.sleep(50) && open.() end)
    ExUnit.CaptureLog.capture_log(fn -> Application.stop(:octri) end)

    # Without the application there is nowhere to put a report, and no failure.
    assert :ok = Octri.capture_event("nobody home")
    refute Octri.flush()
    :ok = Application.start(:octri)
    assert length(Receiver.payloads(receiver)) == 3
  end

  test "config :octri is enough to turn monitoring on" do
    Application.stop(:octri)
    Octri.shutdown(0)
    Application.put_env(:octri, :url, "https://monitoring.example.com")
    Application.put_env(:octri, :environment, "from-config")
    :ok = Application.start(:octri)
    assert Octri.enabled?()
    assert Octri.Config.get().environment == "from-config"
  after
    Application.delete_env(:octri, :url)
    Application.delete_env(:octri, :environment)
    Octri.shutdown(0)
  end

  test "capturing from many processes loses nothing" do
    receiver = Receiver.start()

    1..400
    |> Task.async_stream(&Octri.capture_event("event", event_id: "e#{&1}"), max_concurrency: 40)
    |> Stream.run()

    assert receiver |> Receiver.payloads() |> Enum.uniq_by(& &1["eventId"]) |> length() == 400
  end

  test "the built-in client posts over HTTP" do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      send(parent, {:request, read(socket, "")})

      :gen_tcp.send(
        socket,
        "HTTP/1.1 202 Accepted\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"
      )

      :gen_tcp.close(socket)
    end)

    Octri.init(url: "http://127.0.0.1:#{port}/monitoring/", token: "t", environment: "é")
    Octri.capture_event("over the wire")
    assert Octri.flush()
    assert_receive {:request, request}
    assert request =~ "POST /monitoring/ingest HTTP/1.1\r\n"
    assert request =~ "authorization: Bearer t\r\n"
    assert request =~ "user-agent: octri-elixir/"
    assert request =~ "content-type: application/json\r\n"
    assert request =~ ~s("environment":"é")
    Octri.shutdown()
  end

  defp read(socket, received) do
    with [head, body] <- String.split(received, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) >= String.to_integer(length) do
      received
    else
      _incomplete ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 2_000)
        read(socket, received <> data)
    end
  end

  defp wait_until(check), do: check.() || (Process.sleep(5) && wait_until(check))
end
