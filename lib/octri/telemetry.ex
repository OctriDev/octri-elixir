defmodule Octri.Telemetry do
  @moduledoc false

  # Sub-spans from `:telemetry` events. The libraries an Elixir service calls out
  # with already publish how long each call took, so nothing has to be wrapped.

  @compile {:no_warn_undefined, [:telemetry, Ecto.Repo]}

  alias Octri.Config
  alias Octri.Failure

  @live_view_stages [
    [:phoenix, :live_view, :mount],
    [:phoenix, :live_view, :handle_params],
    [:phoenix, :live_view, :handle_event],
    [:phoenix, :live_component, :handle_event]
  ]

  @spec instrument([atom()], keyword()) :: :ok
  def instrument(prefix, options) do
    label = options[:name] || Enum.map_join(prefix, ".", &to_string/1)
    settings = %{kind: :custom, label: label, op: options[:op]}
    attach({:instrument, prefix}, [prefix ++ [:stop], prefix ++ [:exception]], settings)
  end

  @spec auto_instrument(keyword()) :: :ok
  def auto_instrument(options) do
    if Keyword.get(options, :http, true) do
      attach(:finch, [[:finch, :request, :stop], [:finch, :request, :exception]], %{kind: :finch})
    end

    if Keyword.get(options, :db, true) do
      attach(:redix, [[:redix, :pipeline, :stop]], %{kind: :redix})
      attach(:ecto, [[:ecto, :repo, :init]], %{kind: :ecto_repo})
      Enum.each(running_repos(), fn repo -> attach_repo(repo, repo.config()) end)
    end

    if Keyword.get(options, :live_view, true) do
      attach(:live_view, Enum.map(@live_view_stages, &(&1 ++ [:exception])), %{kind: :live_view})
    end

    :ok
  end

  defp attach(id, events, settings) do
    with true <- Code.ensure_loaded?(:telemetry),
         {:error, :already_exists} <-
           :telemetry.attach_many({Octri, id}, events, &__MODULE__.handle/4, settings) do
      # A second call is harmless.
      :ok
    else
      _attached_or_absent -> :ok
    end
  end

  defp attach_repo(repo, config) do
    attach({:ecto, repo}, [config[:telemetry_prefix] ++ [:query]], %{kind: :ecto})
  end

  # Repos that started before this was called. Later ones announce themselves.
  defp running_repos do
    if Code.ensure_loaded?(Ecto.Repo),
      do: Enum.filter(Ecto.Repo.all_running(), &is_atom/1),
      else: []
  end

  # A handler that raises is detached for good, so nothing may.
  @doc false
  @spec handle([atom()], map(), map(), map()) :: :ok
  def handle(event, measurements, metadata, settings) do
    on_event(settings.kind, event, measurements, metadata, settings)
    :ok
  catch
    _kind, _reason -> :ok
  end

  defp on_event(:custom, event, measurements, metadata, settings) do
    label = if is_function(settings.label, 1), do: settings.label.(metadata), else: settings.label
    failed? = List.last(event) == :exception or failure?(metadata[:result])
    span(label, settings.op, measurements[:duration], failed?)
  end

  defp on_event(:finch, event, measurements, %{request: request} = metadata, _settings) do
    if not monitoring?(request) do
      failed? = List.last(event) == :exception or failed_response?(metadata[:result])

      span(
        "#{request.method} #{authority(request)}#{request.path}",
        "http",
        measurements[:duration],
        failed?
      )
    end
  end

  defp on_event(:redix, _event, measurements, metadata, _settings) do
    commands = metadata.commands |> Enum.map(&hd/1) |> Enum.uniq() |> Enum.take(6)
    label = "redis " <> Enum.map_join(commands, " ", &(&1 |> to_string() |> String.downcase()))
    span(label, "cache", measurements[:duration], metadata[:kind] == :error)
  end

  defp on_event(:ecto_repo, _event, _measurements, metadata, _settings) do
    attach_repo(metadata.repo, metadata.opts)
  end

  defp on_event(:ecto, _event, measurements, metadata, _settings) do
    # Six words name the statement and its table. Values travel as parameters.
    label = metadata.query |> to_string() |> String.split() |> Enum.take(6) |> Enum.join(" ")
    span(label, "db", measurements[:total_time], failure?(metadata[:result]))
  end

  # Over a socket there is no request for `Octri.Plug` to watch. During the
  # first render there is, and it sees the same exception.
  defp on_event(:live_view, _event, _measurements, metadata, _settings) do
    %{socket: %{transport_pid: transport}, kind: kind, reason: reason, stacktrace: stacktrace} =
      metadata

    if is_pid(transport) and Failure.server_error?(kind, reason) do
      Octri.capture_error(reason, kind: kind, stacktrace: stacktrace)
    end
  end

  defp span(label, op, duration, failed?) do
    ended = DateTime.utc_now()
    elapsed = System.convert_time_unit(duration || 0, :native, :microsecond)

    Octri.record_span(label, op,
      start_time: DateTime.add(ended, -elapsed, :microsecond),
      end_time: ended,
      status: if(failed?, do: :error, else: :ok)
    )
  end

  defp failure?(:error), do: true

  defp failure?(result) when is_tuple(result) and tuple_size(result) > 0,
    do: elem(result, 0) == :error

  defp failure?(_result), do: false

  defp failed_response?({:ok, %{status: status}}), do: status >= 500

  defp failed_response?({:ok, result}) when is_tuple(result) and is_integer(elem(result, 0)),
    do: elem(result, 0) >= 500

  defp failed_response?(result), do: failure?(result)

  defp authority(%{scheme: scheme, host: host, port: port}) do
    if port in [nil, URI.default_port(to_string(scheme))], do: host, else: "#{host}:#{port}"
  end

  defp monitoring?(request) do
    case Config.get() do
      nil -> false
      config -> under?(request, URI.parse(config.url))
    end
  end

  defp under?(request, %URI{scheme: scheme, host: host, port: port, path: path}) do
    to_string(request.scheme) == scheme and request.host == host and request.port == port and
      String.starts_with?(to_string(request.path), path || "")
  end
end
