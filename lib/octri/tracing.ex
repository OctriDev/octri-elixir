defmodule Octri.Tracing do
  @moduledoc false

  # The active span, kept in the process dictionary.

  @key :"$octri_span"

  @type context :: %{trace_id: String.t(), span_id: String.t()}

  @spec current() :: context() | nil
  def current, do: Process.get(@key) || inherited()

  @spec put(context() | nil) :: context() | nil
  def put(nil), do: Process.delete(@key)
  def put(context), do: Process.put(@key, context)

  # A `Task` is not the process the request runs in. It does say who started
  # it, which is how Ecto and Mox find their way back as well.
  defp inherited, do: :"$callers" |> Process.get([]) |> Enum.find_value(&context_of/1)

  defp context_of(pid) when node(pid) == node() do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> dictionary |> List.keyfind(@key, 0, {@key, nil}) |> elem(1)
      nil -> nil
    end
  end

  defp context_of(_elsewhere), do: nil
end
