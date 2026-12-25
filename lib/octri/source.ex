defmodule Octri.Source do
  @moduledoc false

  # Lines of source around a stack frame, when the source is on this machine.

  @table __MODULE__
  @max_file_size 512 * 1024
  @max_cached_files 256
  @context_lines 5

  @spec setup() :: :ok
  def setup do
    _table = :ets.new(@table, [:named_table, :public, read_concurrency: true])
    :ok
  end

  @doc "The context fields for a line of the first of `paths` that can be read."
  @spec context([Path.t()], pos_integer()) :: map()
  def context(paths, line) do
    case Enum.find_value(paths, &lines/1) do
      lines when is_tuple(lines) and tuple_size(lines) >= line ->
        %{
          "contextLine" => elem(lines, line - 1),
          "preContext" => slice(lines, line - 1 - @context_lines, line - 2),
          "postContext" => slice(lines, line, line + @context_lines - 1)
        }
        |> Map.reject(fn {_key, value} -> value == [] end)

      _none ->
        %{}
    end
  end

  defp slice(lines, from, to) do
    for index <- max(from, 0)..min(to, tuple_size(lines) - 1)//1, do: elem(lines, index)
  end

  # Kept per version of the file, so an edit shows up without a restart.
  defp lines(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: mtime}} when size <= @max_file_size ->
        cached(path, mtime) || read(path, mtime)

      _unreadable ->
        nil
    end
  end

  defp cached(path, mtime) do
    case :ets.lookup(@table, path) do
      [{^path, ^mtime, lines}] -> lines
      _stale -> nil
    end
  end

  defp read(path, mtime) do
    case File.read(path) do
      {:ok, text} ->
        lines =
          text |> String.replace_invalid() |> String.split(["\r\n", "\n"]) |> List.to_tuple()

        if :ets.info(@table, :size) >= @max_cached_files, do: :ets.delete_all_objects(@table)
        :ets.insert(@table, {path, mtime, lines})
        lines

      _unreadable ->
        nil
    end
  end
end
