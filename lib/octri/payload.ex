defmodule Octri.Payload do
  @moduledoc false

  # Copies a payload into plain maps with string keys, lists and scalars. This
  # is where caller data stops being arbitrary terms, and where redaction
  # happens.

  alias Octri.Redactor

  # Deep enough for real context maps, shallow enough to stay cheap.
  @max_depth 8
  @truncated "[truncated]"

  @doc "The generic shape a before-send hook sees. Nothing is redacted yet."
  @spec snapshot(map()) :: map()
  def snapshot(payload), do: %{} = walk(payload, 0, %{redact: false, text: false})

  @doc "The payload as it may leave the node."
  @spec scrub(map()) :: map()
  def scrub(payload), do: %{} = walk(payload, 0, %{redact: true, text: true})

  @doc "The way every timestamp is written: UTC with milliseconds."
  @spec timestamp(term()) :: String.t()
  def timestamp(%DateTime{} = time) do
    time
    |> DateTime.to_unix(:millisecond)
    |> DateTime.from_unix!(:millisecond)
    |> DateTime.to_iso8601()
  end

  def timestamp(%NaiveDateTime{} = time),
    do: time |> DateTime.from_naive!("Etc/UTC") |> timestamp()

  def timestamp(time) when is_binary(time), do: time
  def timestamp(_now), do: timestamp(DateTime.utc_now())

  @doc "The name of a field, whatever its key was."
  @spec key(term()) :: String.t()
  def key(key) when is_atom(key), do: atom_text(key)
  def key(key) when is_binary(key), do: String.replace_invalid(key)
  def key(key) when is_number(key), do: to_string(key)
  def key(key), do: inspect(key)

  # `mode.text` says whether strings are swept. `user` is the field you
  # deliberately fill with an identity, so its strings are left alone; its keys
  # are still checked.
  defp walk(value, _depth, _mode) when is_nil(value) or is_boolean(value) or is_number(value),
    do: value

  defp walk(value, _depth, mode) when is_atom(value), do: value |> atom_text() |> text(mode)

  defp walk(value, _depth, mode) when is_binary(value) do
    if String.valid?(value), do: text(value, mode), else: "[#{byte_size(value)} bytes]"
  end

  defp walk(value, _depth, _mode) when is_bitstring(value), do: "[#{bit_size(value)} bits]"
  defp walk(%DateTime{} = value, _depth, _mode), do: timestamp(value)
  defp walk(%MapSet{} = value, depth, mode), do: value |> MapSet.to_list() |> list(depth, mode)

  defp walk(%module{} = value, _depth, mode) when module in [Range, Regex],
    do: value |> inspect() |> text(mode)

  defp walk(%module{} = value, depth, mode) do
    cond do
      is_exception(value) ->
        value |> Octri.Failure.message() |> text(mode)

      function_exported?(module, :__schema__, 1) ->
        schema(value, module, depth, mode)

      String.Chars.impl_for(value) != nil ->
        value |> to_string() |> String.replace_invalid() |> text(mode)

      inspects_itself?(value) ->
        "%" <> inspect(module) <> "{}"

      true ->
        value |> Map.from_struct() |> fields(depth, mode)
    end
  end

  defp walk(value, depth, mode) when is_map(value), do: fields(value, depth, mode)
  defp walk([], _depth, _mode), do: []

  defp walk(value, depth, mode) when is_list(value) do
    # Keyword lists and header lists have named fields too, and have to be read
    # that way for their names to be checked.
    if pairs?(value), do: fields(value, depth, mode), else: list(value, depth, mode)
  end

  defp walk({key, value}, depth, mode) when is_atom(key) or is_binary(key) do
    name = key(key)
    value = if mode.redact and Redactor.secret_key?(name), do: Redactor.redacted(), else: value
    list([key, value], depth, mode)
  end

  defp walk(value, depth, mode) when is_tuple(value),
    do: value |> Tuple.to_list() |> list(depth, mode)

  defp walk(value, _depth, mode), do: value |> inspect() |> text(mode)

  defp fields(_fields, depth, _mode) when depth >= @max_depth, do: @truncated

  defp fields(fields, depth, mode) do
    Map.new(fields, fn {key, value} ->
      name = key(key)

      if mode.redact and Redactor.secret_key?(name) do
        {name, Redactor.redacted()}
      else
        {name, walk(value, depth + 1, %{mode | text: mode.text and name != "user"})}
      end
    end)
  end

  defp list(_items, depth, _mode) when depth >= @max_depth, do: @truncated
  defp list([], _depth, _mode), do: []

  defp list([item | rest], depth, mode) when is_list(rest),
    do: [walk(item, depth + 1, mode) | list(rest, depth, mode)]

  defp list([item | tail], depth, mode),
    do: [walk(item, depth + 1, mode), walk(tail, depth + 1, mode)]

  # An Ecto schema says which of its fields must not be shown. An association
  # that was not loaded has nothing to show.
  defp schema(value, module, depth, mode) do
    hidden = module.__schema__(:redact_fields)

    value
    |> Map.from_struct()
    |> Map.delete(:__meta__)
    |> Enum.reject(fn {_key, field} -> is_struct(field, Ecto.Association.NotLoaded) end)
    |> Map.new(fn {key, field} ->
      {key, if(key in hidden, do: Redactor.redacted(), else: field)}
    end)
    |> fields(depth, mode)
  end

  # A struct with its own `Inspect` may be hiding a field, and there is no
  # asking which.
  defp inspects_itself?(value), do: Inspect.impl_for(value) not in [nil, Inspect.Any]

  defp pairs?([{key, _value} | rest]) when is_atom(key) or is_binary(key), do: pairs?(rest)
  defp pairs?([]), do: true
  defp pairs?(_other), do: false

  defp atom_text(atom) do
    case Atom.to_string(atom) do
      "Elixir." <> _module -> inspect(atom)
      name -> name
    end
  end

  defp text(value, %{redact: true, text: true}), do: Redactor.scrub(value)
  defp text(value, _mode), do: value
end
