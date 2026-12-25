defmodule Octri.HTTP do
  @moduledoc false

  # Erlang's own HTTP client, in a profile of its own so that nothing the
  # application configures on the default one applies here, or the reverse.

  @profile :octri
  @timeout_ms 5_000
  @user_agent "octri-elixir/" <> Mix.Project.config()[:version]

  @spec user_agent() :: String.t()
  def user_agent, do: @user_agent

  @spec start() :: :ok
  def start do
    _started_or_running = :inets.start(:httpc, profile: @profile)
    :ok
  end

  @spec post(String.t(), [{String.t(), String.t()}], binary()) ::
          {:ok, pos_integer()} | {:error, term()}
  def post(url, headers, body) do
    headers =
      for {name, value} <- headers, do: {String.to_charlist(name), String.to_charlist(value)}

    request = {String.to_charlist(url), headers, ~c"application/json", body}
    options = [timeout: @timeout_ms, connect_timeout: @timeout_ms, autoredirect: false]

    case :httpc.request(:post, request, options ++ tls(url), [body_format: :binary], @profile) do
      {:ok, {{_version, status, _phrase}, _headers, _body}} -> {:ok, status}
      {:error, reason} -> {:error, reason}
    end
  end

  # Certificates have to be checked by asking for it: it was not the default
  # before OTP 26.
  defp tls("https://" <> _rest) do
    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 10,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp tls(_plain), do: []
end
