defmodule Octri.Receiver do
  @moduledoc "Stands in for the monitoring service."

  use Agent

  @doc "Starts a receiver for one test and points the reporter at it."
  def start(options \\ []) do
    {answer, options} = Keyword.pop(options, :answer, fn _body -> {:ok, 202} end)
    receiver = ExUnit.Callbacks.start_supervised!({Agent, fn -> [] end}, id: make_ref())

    client = fn url, headers, body ->
      request = %{url: url, headers: Map.new(headers), raw: body, body: Jason.decode!(body)}
      Agent.update(receiver, &[request | &1])
      answer.(body)
    end

    [url: "https://monitoring.example.com/", environment: "project-1", http_client: client]
    |> Keyword.merge(options)
    |> Octri.init()

    ExUnit.Callbacks.on_exit(fn ->
      Octri.shutdown(1_000)
      Octri.set_before_send(nil)
      Octri.Redactor.reset_keys()
    end)

    receiver
  end

  @doc "One entry per HTTP request."
  def requests(receiver) do
    true = Octri.flush()
    receiver |> Agent.get(& &1) |> Enum.reverse()
  end

  @doc "Every payload, with batches taken apart."
  def payloads(receiver, path \\ "") do
    for request <- requests(receiver),
        String.contains?(request.url, path),
        payload <- List.wrap(request.body),
        do: payload
  end

  def spans(receiver), do: receiver |> payloads("/traces") |> Map.new(&{&1["name"], &1})
end
