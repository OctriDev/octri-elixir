defmodule Octri.Redactor do
  @moduledoc false

  # The redaction rules every Octri monitoring runtime shares: which keys are
  # never sent, and which shapes are stripped out of free text.

  @redacted "[redacted]"
  @extra_key {Octri, :scrub_fields}
  @key_pattern_key {Octri, :scrub_key_pattern}
  @patterns_key {Octri, :scrub_patterns}

  # Keys whose value never leaves the node. Compared against the key with case
  # and separators removed, so `api_key`, `apiKey` and `API-KEY` all match
  # `apikey`, and the test is a substring one, so `stripeSecretKey` matches too.
  @keys ~w(
    password passwd passphrase secret token apikey authorization credential
    cookie session privatekey accesskey cardnumber creditcard cvv ssn
  )

  # Direct identifiers, matched the same way: `phone` also covers `phoneNumber`
  # and `customerPhone`, `address` covers `ipAddress` and `billingAddress`. Bare
  # `ip`, `url` and `name` are deliberately absent: as substrings they would take
  # `zip`, `curl` and the error name with them.
  @identifiers ~w(
    email phone address firstname lastname fullname username useragent passport
    taxid nationalid dateofbirth birthdate birthday postalcode zipcode latitude
    longitude socialsecurity ipaddress
  )

  # Classes are spelled out because `\w` follows Latin-1 here and ASCII in the
  # other runtimes. `(*SKIP)` stops a failed match from being retried inside the
  # run it already read: without it a long run of word characters, such as an
  # encoded file in a message, takes quadratic time.
  @patterns [
    bearer: {"(?<![A-Za-z0-9_])bearer[ \\t\\r\\n\\f\\v]++[A-Za-z0-9_.~+/-]++=*+", [:caseless]},
    jwt: {"(?<![A-Za-z0-9_])eyJ[A-Za-z0-9_-]++(*SKIP)\\.[A-Za-z0-9_-]++\\.[A-Za-z0-9_-]++", []},
    digits: {"(?<![A-Za-z0-9_])(?:[0-9][ -]?){12,18}[0-9](?![A-Za-z0-9_])", []},
    email: {"[A-Za-z0-9_.%+-]++(*SKIP)@[A-Za-z0-9_-]++(?:\\.[A-Za-z0-9_-]++)++", []}
  ]

  @spec redacted() :: String.t()
  def redacted, do: @redacted

  @spec add_keys([term()]) :: :ok
  def add_keys(fields) do
    current = extra_keys()

    added =
      for field <- fields,
          is_binary(field) or is_atom(field),
          key = normalize(to_string(field)),
          key != "",
          key not in current,
          uniq: true,
          do: key

    if added != [], do: put_extra_keys(current ++ added)
    :ok
  end

  @doc false
  @spec reset_keys() :: :ok
  def reset_keys, do: put_extra_keys([])

  @spec secret_key?(String.t()) :: boolean()
  def secret_key?(key) do
    case normalize(key) do
      "" -> false
      key -> :binary.match(key, key_pattern()) != :nomatch
    end
  end

  @doc "Removes credentials and personal data that leaked into free text."
  @spec scrub(String.t()) :: String.t()
  def scrub(""), do: ""

  def scrub(text) when is_binary(text) do
    patterns = patterns()

    text
    |> replace(patterns.bearer)
    |> replace(patterns.jwt)
    |> replace(patterns.digits, &card_number?/1)
    |> replace(patterns.email)
  catch
    # The pattern engine gave up on this text, so nobody knows what is in it.
    :throw, :match_limit -> @redacted
  end

  defp extra_keys, do: :persistent_term.get(@extra_key, [])

  defp put_extra_keys(keys) do
    :persistent_term.put(@extra_key, keys)
    :persistent_term.put(@key_pattern_key, compile_keys(keys))
  end

  # Looked up for every field of every payload, so it is compiled once.
  defp key_pattern do
    with nil <- :persistent_term.get(@key_pattern_key, nil) do
      pattern = compile_keys(extra_keys())
      :persistent_term.put(@key_pattern_key, pattern)
      pattern
    end
  end

  defp compile_keys(extra), do: :binary.compile_pattern(@keys ++ @identifiers ++ extra)

  defp normalize(key) do
    for <<byte <- String.downcase(key)>>, byte in ?a..?z or byte in ?0..?9, into: "", do: <<byte>>
  end

  defp patterns do
    with nil <- :persistent_term.get(@patterns_key, nil) do
      compiled =
        Map.new(@patterns, fn {name, {source, options}} ->
          {:ok, pattern} = :re.compile(source, options)
          {name, pattern}
        end)

      :persistent_term.put(@patterns_key, compiled)
      compiled
    end
  end

  defp replace(text, pattern, redact? \\ fn _match -> true end) do
    options = [:global, :report_errors, {:capture, :first, :index}]

    case :re.run(text, pattern, options) do
      {:match, matches} ->
        ranges =
          for [{from, length}] <- matches, redact?.(binary_part(text, from, length)) do
            {from, length}
          end

        cut(text, ranges, 0, [])

      :nomatch ->
        text

      {:error, _limit} ->
        throw(:match_limit)
    end
  end

  defp cut(text, [], from, parts) do
    IO.iodata_to_binary([parts, binary_part(text, from, byte_size(text) - from)])
  end

  defp cut(text, [{start, length} | rest], from, parts) do
    cut(text, rest, start + length, [parts, binary_part(text, from, start - from), @redacted])
  end

  # Tells a card number from the order ids and timestamps that look like one.
  defp card_number?(text) do
    digits = for <<byte <- text>>, byte in ?0..?9, do: byte - ?0

    sum =
      digits
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn {digit, index}, sum -> sum + luhn(digit, rem(index, 2)) end)

    rem(sum, 10) == 0
  end

  defp luhn(digit, 0), do: digit
  defp luhn(digit, 1) when digit > 4, do: digit * 2 - 9
  defp luhn(digit, 1), do: digit * 2
end
