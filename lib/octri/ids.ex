defmodule Octri.Ids do
  @moduledoc false

  @max_key_bytes 256

  @spec trace_id() :: String.t()
  def trace_id, do: random(16)

  @spec span_id() :: String.t()
  def span_id, do: random(8)

  @doc "The caller's id when it can travel as a header, or a random one."
  @spec event_id(term()) :: String.t()
  def event_id(id) when is_binary(id) do
    id = if String.valid?(id), do: String.trim(id), else: ""
    if idempotency_key?(id), do: id, else: trace_id()
  end

  def event_id(_id), do: trace_id()

  @spec idempotency_key?(String.t()) :: boolean()
  def idempotency_key?(key), do: byte_size(key) <= @max_key_bytes and header_safe?(key)

  # Printable ASCII. A line break would start a header of its own, and an HTTP
  # client may refuse or rewrite anything beyond it.
  @spec header_safe?(String.t()) :: boolean()
  def header_safe?(""), do: false
  def header_safe?(value), do: for(<<byte <- value>>, byte < 32 or byte > 126, do: byte) == []

  @doc "Whether an id is all zeros, which W3C Trace Context defines as invalid."
  @spec zero?(String.t()) :: boolean()
  def zero?(id), do: String.trim_leading(id, "0") == ""

  defp random(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
