defmodule Octri.JSON do
  @moduledoc false

  # Writes the plain maps, lists and scalars `Octri.Payload` produces. The
  # standard library only has a JSON encoder from Elixir 1.18 on, and a
  # dependency would be a version for every application to agree on. Keys are
  # sorted, so equal payloads are equal bytes.

  @spec encode(term()) :: iodata()
  def encode(nil), do: "null"
  def encode(true), do: "true"
  def encode(false), do: "false"
  def encode(number) when is_integer(number), do: Integer.to_string(number)
  def encode(number) when is_float(number), do: Float.to_string(number)
  def encode(text) when is_binary(text), do: [?", escape(text, text, 0, 0, []), ?"]
  def encode([]), do: "[]"
  def encode([first | rest]), do: [?[, encode(first), Enum.map(rest, &[?,, encode(&1)]), ?]]

  def encode(map) when is_map(map) do
    fields =
      map
      |> Enum.sort()
      |> Enum.map_intersperse(?,, fn {key, value} -> [encode(key), ?:, encode(value)] end)

    [?{, fields, ?}]
  end

  # Unescaped stretches are taken from the original binary in one piece.
  defp escape(<<>>, original, from, length, parts) do
    [parts, binary_part(original, from, length)]
  end

  defp escape(<<byte, rest::binary>>, original, from, length, parts)
       when byte < 32 or byte in [?", ?\\] do
    parts = [parts, binary_part(original, from, length), escaped(byte)]
    escape(rest, original, from + length + 1, 0, parts)
  end

  defp escape(<<_byte, rest::binary>>, original, from, length, parts) do
    escape(rest, original, from, length + 1, parts)
  end

  defp escaped(?"), do: ~S(\")
  defp escaped(?\\), do: ~S(\\)
  defp escaped(?\n), do: ~S(\n)
  defp escaped(?\r), do: ~S(\r)
  defp escaped(?\t), do: ~S(\t)

  defp escaped(byte) do
    [~S(\u), byte |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")]
  end
end
