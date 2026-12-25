defmodule Octri.Failure do
  @moduledoc false

  # Turns whatever was raised, thrown or exited with into the `error` object of
  # a report.

  @compile {:no_warn_undefined, Plug.Exception}

  alias Octri.Redactor
  alias Octri.Stacktrace

  @type kind :: :error | :throw | :exit

  @doc "Takes off the wrapper Plug puts around an exception raised in a pipeline."
  @spec unwrap(kind(), term(), Exception.stacktrace()) :: {kind(), term(), Exception.stacktrace()}
  def unwrap(:error, %{__struct__: Plug.Conn.WrapperError} = wrapper, _stacktrace) do
    unwrap(wrapper.kind, wrapper.reason, wrapper.stack)
  end

  def unwrap(kind, reason, stacktrace), do: {kind, reason, stacktrace}

  @doc """
  Whether the service is at fault. A 404, a malformed request and a caller who
  hung up are not errors of yours.
  """
  @spec server_error?(kind(), term()) :: boolean()
  def server_error?(:exit, reason) when reason in [:normal, :shutdown], do: false
  def server_error?(:exit, {:shutdown, _detail}), do: false
  def server_error?(:error, %{__struct__: Bandit.TransportError}), do: false
  def server_error?(:error, reason), do: status(reason) >= 500
  def server_error?(_kind, _reason), do: true

  defp status(reason) when is_exception(reason) do
    if Code.ensure_loaded?(Plug.Exception), do: Plug.Exception.status(reason), else: 500
  end

  defp status(_erlang_error), do: 500

  @spec describe(kind(), term(), Exception.stacktrace()) :: map()
  def describe(kind, reason, stacktrace) do
    {name, message} = headline(kind, reason, stacktrace)
    trace = stacktrace |> Stacktrace.without_arguments() |> Exception.format_stacktrace()

    %{
      "name" => name,
      "message" => message,
      "stack" => String.trim_trailing("** (#{name}) #{message}\n#{trace}"),
      "frames" => Stacktrace.frames(stacktrace)
    }
  end

  # An exception often prints the value it failed on: a `KeyError` shows the
  # whole map. Once that is text a password in it has no key left to check, so
  # the values are redacted first.
  @spec message(Exception.t()) :: String.t()
  def message(exception) do
    masked = mask_fields(exception)

    text =
      try do
        exception.__struct__.message(masked)
      rescue
        # Masking changed something its message is built from.
        _error -> Exception.message(exception)
      end

    printable(text)
  end

  defp headline(:error, reason, stacktrace) do
    exception = Exception.normalize(:error, reason, stacktrace)
    {inspect(exception.__struct__), message(exception)}
  end

  defp headline(:throw, reason, _stacktrace),
    do: {"throw", reason |> mask() |> inspect() |> printable()}

  defp headline(:exit, reason, _stacktrace) do
    {"exit", reason |> mask() |> Exception.format_exit() |> printable()}
  end

  defp printable(text) when is_binary(text), do: String.replace_invalid(text)
  defp printable(other), do: inspect(other)

  defp mask_fields(exception) do
    exception
    |> Map.from_struct()
    |> Enum.reject(fn {_key, value} -> is_binary(value) or is_atom(value) or is_number(value) end)
    |> Enum.reduce(exception, fn {key, value}, masked -> Map.put(masked, key, mask(value)) end)
  end

  # The same term with its secrets replaced, so that it still prints the way the
  # reader expects.
  defp mask(%_module{} = struct) do
    struct |> Map.from_struct() |> Enum.reduce(struct, &mask_field/2)
  end

  defp mask(map) when is_map(map), do: Map.new(map, &mask_pair/1)
  defp mask([head | tail]), do: [mask(head) | mask(tail)]
  defp mask({key, value}) when is_atom(key) or is_binary(key), do: mask_pair({key, value})

  defp mask(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&mask/1) |> List.to_tuple()

  defp mask(other), do: other

  defp mask_field({key, value}, struct) do
    {key, value} = mask_pair({key, value})
    Map.put(struct, key, value)
  end

  defp mask_pair({key, value}) when is_atom(key) or is_binary(key) do
    # Structure is kept: code that prints the value may take it apart.
    secret? = not (is_nil(value) or is_boolean(value)) and Redactor.secret_key?(to_string(key))
    {key, if(secret?, do: Redactor.redacted(), else: mask(value))}
  end

  defp mask_pair({key, value}), do: {key, mask(value)}
end
