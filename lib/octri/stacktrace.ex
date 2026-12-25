defmodule Octri.Stacktrace do
  @moduledoc false

  # Turns an Erlang stacktrace into the structured frames the dashboard groups
  # and displays. Innermost frame first, matching the culprit = top frame.

  alias Octri.Config
  alias Octri.Source

  @max_frames 64

  # Never your code, whatever directory they were built in.
  @platform_apps [:elixir, :eex, :ex_unit, :iex, :logger, :mix, :octri] ++
                   [:asn1, :common_test, :compiler, :crypto, :debugger, :dialyzer, :diameter] ++
                   [:edoc, :eldap, :erts, :et, :eunit, :ftp, :inets, :kernel, :megaco, :mnesia] ++
                   [:observer, :odbc, :os_mon, :parsetools, :public_key, :reltool] ++
                   [:runtime_tools, :sasl, :snmp, :ssh, :ssl, :stdlib, :syntax_tools, :tftp] ++
                   [:tools, :wx, :xmerl]

  @doc """
  Replaces the arguments an entry can carry with how many there were. They are
  the values of the failing call, passwords included.
  """
  @spec without_arguments(Exception.stacktrace()) :: Exception.stacktrace()
  def without_arguments(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, arguments, location} when is_list(arguments) ->
        {module, function, length(arguments), location}

      {function, arguments, location} when is_list(arguments) ->
        {function, length(arguments), location}

      entry ->
        entry
    end)
  end

  @spec frames(Exception.stacktrace()) :: [map()]
  def frames(stacktrace) do
    in_app = Config.get() |> in_app_apps()

    stacktrace
    |> without_arguments()
    |> Enum.take(@max_frames)
    |> Enum.flat_map(&frame(&1, in_app))
  end

  @doc "Where the caller of this library is, for a failure that brought no stacktrace."
  @spec current() :: Exception.stacktrace()
  def current do
    {:current_stacktrace, stacktrace} = Process.info(self(), :current_stacktrace)

    Enum.drop_while(stacktrace, fn {module, _function, _arity, _location} ->
      module == Process or app(module) == :octri
    end)
  end

  defp frame({module, function, arity, location}, in_app) do
    app = app(module)
    build(Exception.format_mfa(module, function, arity), module, app, location, in_app)
  end

  defp frame({function, arity, location}, in_app) when is_function(function) do
    {:module, module} = Function.info(function, :module)
    build(Exception.format_fa(function, arity), module, app(module), location, in_app)
  end

  defp frame(_unknown, _in_app), do: []

  defp build(function, module, app, location, in_app) do
    location = List.wrap(location)
    line = location[:line]
    source = compile_source(module)
    {file, app} = location[:file] |> file_text() |> dependency_file(app)
    in_app? = in_app?(app, source, in_app)

    frame = %{
      "function" => function,
      "filename" => filename(file, app, source, in_app?),
      "inApp" => in_app?
    }

    cond do
      file == nil or not is_integer(line) or line < 1 ->
        [frame]

      in_app? ->
        [
          frame
          |> Map.put("lineno", line)
          |> Map.merge(Source.context(candidates(file, source), line))
        ]

      true ->
        [Map.put(frame, "lineno", line)]
    end
  end

  # A path under `deps` says whose code it is better than the module does: a
  # macro such as `use Plug.Router` puts library code into your own modules. It
  # is absolute, and so different on every build machine.
  defp dependency_file(nil, app), do: {nil, app}

  defp dependency_file(file, app) do
    with [_root, path] <- String.split(file, "/deps/", parts: 2),
         [name, file] <- String.split(path, "/", parts: 2) do
      {file, {:dependency, name}}
    else
      _other -> {file, app}
    end
  end

  # Your files are named from the root of the project, the others from the name
  # of their application. In an umbrella the compiler names a file from the root of its app.
  defp filename(nil, app, _source, _in_app?), do: to_string(app || "nofile")

  defp filename(file, {:dependency, name}, _source, _in_app?), do: name <> "/" <> file
  defp filename(file, app, _source, false) when app != nil, do: "#{app}/#{file}"

  defp filename(file, _app, source, _in_app?) do
    with true <- is_binary(source) and String.ends_with?(source, "/" <> file),
         root = String.replace_suffix(source, "/" <> file, ""),
         ["apps", name] <- root |> Path.split() |> Enum.take(-2) do
      Path.join(["apps", name, file])
    else
      _other -> Path.relative_to_cwd(file)
    end
  end

  defp file_text(nil), do: nil

  defp file_text(file) do
    case to_string(file) do
      "" -> nil
      text -> text
    end
  end

  defp candidates(file, source) do
    if is_binary(source) and String.ends_with?(source, file), do: [source, file], else: [file]
  end

  # A release strips this from its modules, so nothing may depend on it.
  defp compile_source(module) do
    case module.module_info(:compile)[:source] do
      nil -> nil
      source -> to_string(source)
    end
  rescue
    _error -> nil
  end

  defp app(module) do
    case :application.get_application(module) do
      {:ok, app} -> app
      :undefined -> if :code.which(module) == :preloaded, do: :erts
    end
  end

  # A module that belongs to no application was defined in a script or a shell.
  defp in_app?(nil, _source, _in_app), do: true
  defp in_app?({:dependency, _name}, _source, _in_app), do: false
  defp in_app?(app, _source, _in_app) when app in @platform_apps, do: false
  defp in_app?(app, _source, {:only, apps}), do: app in apps

  defp in_app?(app, source, {:guess, roots}) do
    if is_binary(source), do: not dependency?(source), else: Enum.any?(roots, &related?(app, &1))
  end

  defp dependency?(source), do: String.contains?(source, "/deps/")

  # Without the source path all that sets your applications apart is that they
  # start Octri. `shop` is taken to be yours when `shop_web` does.
  defp related?(app, root) do
    app = to_string(app)
    app == root or String.starts_with?(app, root <> "_")
  end

  defp in_app_apps(%Config{in_app: [_one | _more] = apps}), do: {:only, apps}

  defp in_app_apps(_config) do
    roots =
      for {app, _description, _version} <- Application.loaded_applications(),
          :octri in List.wrap(Application.spec(app, :applications)),
          do: app |> to_string() |> String.replace_suffix("_web", "")

    {:guess, roots}
  end
end
