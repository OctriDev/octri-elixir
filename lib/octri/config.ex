defmodule Octri.Config do
  @moduledoc false

  alias Octri.Ids

  @key {Octri, :config}
  @hook_key {Octri, :before_send}
  @default_queue_size 1000

  defstruct [
    :url,
    :token,
    :environment,
    :release,
    :in_app,
    :http_client,
    max_queue_size: @default_queue_size
  ]

  @type t :: %__MODULE__{}

  @spec get() :: t() | nil
  def get, do: :persistent_term.get(@key, nil)

  @spec put(keyword() | map()) :: :ok
  def put(options) do
    case build(Map.new(options)) do
      nil -> clear()
      config -> :persistent_term.put(@key, config)
    end
  end

  @spec clear() :: :ok
  def clear do
    _existed = :persistent_term.erase(@key)
    :ok
  end

  @spec before_send() :: (map() -> map() | nil) | nil
  def before_send, do: :persistent_term.get(@hook_key, nil)

  @spec put_before_send((map() -> map() | nil) | nil) :: :ok
  def put_before_send(hook) when is_function(hook, 1), do: :persistent_term.put(@hook_key, hook)

  def put_before_send(_none) do
    _existed = :persistent_term.erase(@hook_key)
    :ok
  end

  defp build(options) do
    url = options |> Map.get(:url) |> clean_url()

    if url do
      %__MODULE__{
        url: url,
        token: blank_to_nil(options[:token]),
        environment: blank_to_nil(options[:environment]),
        release: blank_to_nil(options[:release]),
        in_app: List.wrap(options[:in_app]),
        http_client: options[:http_client],
        max_queue_size: queue_size(options[:max_queue_size])
      }
    end
  end

  defp clean_url(url) when is_binary(url) do
    url = url |> String.trim() |> String.trim_trailing("/")

    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if Ids.header_safe?(url), do: url

      _other ->
        nil
    end
  end

  defp clean_url(_url), do: nil

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) do
    case to_string(value) do
      "" -> nil
      text -> text
    end
  end

  defp queue_size(size) when is_integer(size), do: max(size, 1)
  defp queue_size(_size), do: @default_queue_size
end
