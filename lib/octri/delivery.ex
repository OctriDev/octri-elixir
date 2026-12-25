defmodule Octri.Delivery do
  @moduledoc false

  # The bounded queue in front of the network. Adding never waits. Requests go
  # out one at a time, each from a process of its own, so a slow or failing one
  # cannot hold this process up.
  #
  # A payload that is alone in the queue is sent as one JSON object. Payloads
  # that pile up behind a request are sent together as an array, which the
  # ingest endpoints accept the same way. Events and spans go to different
  # endpoints and arrive interleaved, so a batch is picked from the whole queue
  # and not only from its front.

  use GenServer, shutdown: 3_000

  alias Octri.Config
  alias Octri.HTTP

  @pending_key {Octri, :pending}
  @max_batch_items 50
  @max_batch_bytes 512 * 1024
  @exit_flush_ms 2_000

  # A batch the service answers with one of these holds a payload it will not
  # take, which must not cost the others.
  @refused [400, 413, 422]

  @spec setup() :: :ok
  def setup, do: :persistent_term.put(@pending_key, :atomics.new(1, []))

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_options), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Whether a payload would be dropped. Asked before the work of building one."
  @spec full?(Config.t()) :: boolean()
  def full?(config) do
    case :persistent_term.get(@pending_key, nil) do
      nil -> true
      pending -> :atomics.get(pending, 1) >= config.max_queue_size
    end
  end

  @doc "Queues a payload, or drops it when the queue is full."
  @spec add(Config.t(), String.t(), binary(), String.t()) :: :ok | :dropped
  def add(config, path, body, key) do
    pending = :persistent_term.get(@pending_key, nil)

    cond do
      pending == nil or Process.whereis(__MODULE__) == nil ->
        :dropped

      :atomics.add_get(pending, 1, 1) > config.max_queue_size ->
        :atomics.sub(pending, 1, 1)
        :dropped

      true ->
        GenServer.cast(__MODULE__, {:send, {config, path, body, key}})
    end
  end

  @doc "Waits until everything queued before the call was sent or given up on."
  @spec flush(timeout()) :: boolean()
  def flush(timeout) do
    idle?() or GenServer.call(__MODULE__, :flush, timeout)
  catch
    :exit, _reason -> false
  end

  defp idle?,
    do:
      Process.whereis(__MODULE__) != nil and
        :atomics.get(:persistent_term.get(@pending_key), 1) == 0

  @impl GenServer
  def init(_options) do
    Process.flag(:trap_exit, true)
    HTTP.start()

    # What a crashed predecessor still had queued is gone.
    :atomics.put(:persistent_term.get(@pending_key), 1, 0)
    {:ok, %{queue: :queue.new(), sending: nil, accepted: 0, waiting: []}}
  end

  @impl GenServer
  def handle_cast({:send, delivery}, state),
    do: {:noreply, state |> accept(delivery) |> send_next()}

  @impl GenServer
  def handle_call(:flush, from, state) do
    if state.sending do
      {:noreply, %{state | waiting: [{state.accepted, from} | state.waiting]}}
    else
      {:reply, true, state}
    end
  end

  @impl GenServer
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{sending: {monitor, _count}} = state
      ) do
    {:noreply, state |> settle() |> send_next()}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The application is stopping: this is the last chance for what is queued.
  @impl GenServer
  def terminate(_reason, state) do
    state |> accept_casts() |> send_next() |> drain(now() + @exit_flush_ms)
  end

  defp drain(%{sending: nil}, _deadline), do: :ok

  defp drain(%{sending: {monitor, _count}} = state, deadline) do
    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} ->
        state |> settle() |> send_next() |> drain(deadline)
    after
      max(deadline - now(), 0) -> :ok
    end
  end

  defp accept_casts(state) do
    receive do
      {:"$gen_cast", {:send, delivery}} -> state |> accept(delivery) |> accept_casts()
    after
      0 -> state
    end
  end

  defp accept(state, delivery) do
    number = state.accepted + 1
    %{state | queue: :queue.in({number, delivery}, state.queue), accepted: number}
  end

  defp send_next(%{sending: nil} = state) do
    case :queue.to_list(state.queue) do
      [] ->
        state

      [{_number, first} | rest] ->
        {batch, left} = pick(rest, [first], 1, size(first), [])
        {_pid, monitor} = spawn_monitor(fn -> deliver(batch) end)
        %{state | queue: :queue.from_list(left), sending: {monitor, length(batch)}}
    end
  end

  defp send_next(state), do: state

  # The first payload settles where the batch goes.
  defp pick([{_number, next} = entry | rest], [first | _more] = batch, count, bytes, left)
       when count < @max_batch_items do
    cond do
      not same_target?(first, next) -> pick(rest, batch, count, bytes, [entry | left])
      bytes + size(next) > @max_batch_bytes -> finish(batch, [entry | rest], left)
      true -> pick(rest, [first, next | tl(batch)], count + 1, bytes + size(next), left)
    end
  end

  defp pick(rest, batch, _count, _bytes, left), do: finish(batch, rest, left)

  # The first stays in front, the ones after it were added in reverse.
  defp finish([first | more], rest, left),
    do: {[first | Enum.reverse(more)], Enum.reverse(left, rest)}

  defp size({_config, _path, body, _key}), do: byte_size(body)
  defp same_target?({config, path, _, _}, {config, path, _, _}), do: true
  defp same_target?(_first, _next), do: false

  defp settle(%{sending: {_monitor, count}} = state) do
    :atomics.sub(:persistent_term.get(@pending_key), 1, count)

    # What is left keeps its order, so its front is the oldest.
    oldest =
      case :queue.peek(state.queue) do
        {:value, {number, _delivery}} -> number
        :empty -> :infinity
      end

    # A number sorts before any atom.
    {ready, waiting} = Enum.split_with(state.waiting, fn {last, _from} -> last < oldest end)
    Enum.each(ready, fn {_last, from} -> GenServer.reply(from, true) end)
    %{state | sending: nil, waiting: waiting}
  end

  defp deliver([{config, path, body, key}]), do: post(config, path, body, key)

  defp deliver([{config, path, _body, _key} | _rest] = batch) do
    bodies = Enum.map_intersperse(batch, ",", fn {_config, _path, body, _key} -> body end)
    keys = Enum.map(batch, fn {_config, _path, _body, key} -> [key, "\n"] end)
    digest = :sha256 |> :crypto.hash(keys) |> Base.encode16(case: :lower)

    case post(config, path, IO.iodata_to_binary(["[", bodies, "]"]), digest) do
      {:ok, status} when status in @refused -> Enum.each(batch, &deliver([&1]))
      _answered -> :ok
    end
  end

  # Monitoring must never affect the application, its logs included: a crash
  # here would print a report for every payload during an outage.
  defp post(config, path, body, key) do
    headers =
      [
        {"content-type", "application/json"},
        {"idempotency-key", key},
        {"user-agent", HTTP.user_agent()}
      ] ++ if(config.token, do: [{"authorization", "Bearer " <> config.token}], else: [])

    client = config.http_client || (&HTTP.post/3)
    client.(config.url <> path, headers, body)
  catch
    _kind, reason -> {:error, reason}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
