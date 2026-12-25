defmodule Octri.ScrubTest do
  use ExUnit.Case, async: false

  alias Octri.Receiver

  alias Octri.Fixtures.{Account, Card, Hidden}

  setup do
    %{receiver: Receiver.start()}
  end

  defp capture(receiver, message, options \\ []) do
    Octri.capture_event(message, options)
    receiver |> Receiver.payloads() |> List.last()
  end

  defp context(receiver, context), do: capture(receiver, "context", context: context)["context"]

  # ── Keys ───────────────────────────────────────────────────────────────────

  test "credential-shaped keys are redacted however they are spelled", %{receiver: receiver} do
    assert context(receiver, %{
             "apiKey" => "sk_live_2",
             "X-API-KEY" => "sk_live_3",
             "stripeSecretKey" => "sk_live_4",
             "Authorization" => "Bearer abc",
             "orderId" => "A-1024",
             api_key: "sk_live_1",
             refresh_token: "rt_1",
             cookie: "sid=1"
           }) == %{
             "api_key" => "[redacted]",
             "apiKey" => "[redacted]",
             "X-API-KEY" => "[redacted]",
             "stripeSecretKey" => "[redacted]",
             "Authorization" => "[redacted]",
             "refresh_token" => "[redacted]",
             "cookie" => "[redacted]",
             "orderId" => "A-1024"
           }
  end

  test "nested and list values are redacted too", %{receiver: receiver} do
    assert context(receiver, upstream: %{headers: [%{authorization: "Bearer abc"}]}) ==
             %{"upstream" => %{"headers" => [%{"authorization" => "[redacted]"}]}}
  end

  test "header lists, keyword lists and lone pairs are read by name", %{receiver: receiver} do
    assert context(receiver,
             headers: [{"authorization", "abc"}, {"accept", "*/*"}],
             options: [password: "hunter2", retries: 2],
             pair: {:api_key, "sk_live_1"},
             result: {:ok, 3}
           ) == %{
             "headers" => %{"authorization" => "[redacted]", "accept" => "*/*"},
             "options" => %{"password" => "[redacted]", "retries" => 2},
             "pair" => ["api_key", "[redacted]"],
             "result" => ["ok", 3]
           }
  end

  test "keys that merely contain a scrub word are not redacted", %{receiver: receiver} do
    assert context(receiver, author: "ada", wildcard: "*.csv", discarded: 3) ==
             %{"author" => "ada", "wildcard" => "*.csv", "discarded" => 3}
  end

  test "extra scrub fields are additive", %{receiver: receiver} do
    assert :ok = Octri.add_scrub_fields([:account_number, "", nil, 7])
    assert :ok = Octri.add_scrub_fields("otp")

    assert context(receiver,
             accountNumber: "12345678",
             otp: "1",
             password: "x",
             order_id: "A-1024"
           ) ==
             %{
               "accountNumber" => "[redacted]",
               "otp" => "[redacted]",
               "password" => "[redacted]",
               "order_id" => "A-1024"
             }
  end

  test "identifier words inside longer keys are redacted, short ambiguous ones are not on the list",
       %{receiver: receiver} do
    assert context(receiver, %{
             "billingAddress" => %{"line1" => "1 High St"},
             "shipping_first_name" => "Ada",
             "avatarUrl" => "https://cdn.example.com/a.png",
             "queryTimeMs" => 12
           }) == %{
             "billingAddress" => "[redacted]",
             "shipping_first_name" => "[redacted]",
             "avatarUrl" => "https://cdn.example.com/a.png",
             "queryTimeMs" => 12
           }
  end

  # ── Free text ──────────────────────────────────────────────────────────────

  test "secrets that leaked into free text are stripped", %{receiver: receiver} do
    for {text, expected} <- [
          {"401 from billing: Authorization: Bearer sk_live_abc123 rejected",
           "401 from billing: Authorization: [redacted] rejected"},
          {"bearer  a.b~c+/-==, then", "[redacted], then"},
          {"the forbearer abc", "the forbearer abc"},
          {"token eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.7Hk2 expired", "token [redacted] expired"},
          {"eyJa.eyJb.c.d", "[redacted].d"},
          {"no account for ada@example.com", "no account for [redacted]"},
          {"a@b@c.dev, x@y, first.last+tag@mail.example.co.uk.",
           "a@[redacted], x@y, [redacted]."},
          {"café@example.com", "café@example.com"},
          {"charge 4242 4242 4242 4242 failed for order 1234567890123",
           "charge [redacted] failed for order 1234567890123"},
          {"4242-4242-4242-4242", "[redacted]"},
          {"x4242424242424242", "x4242424242424242"}
        ] do
      assert capture(receiver, text)["message"] == expected
    end
  end

  test "free text agrees with the Node rules on random input", %{receiver: _receiver} do
    # The same language as the expressions the other runtimes use, without the
    # parts that only keep it fast.
    node = [
      {~r/(?<![A-Za-z0-9_])bearer\s+[A-Za-z0-9_.~+\/-]+=*/i, false},
      {~r/(?<![A-Za-z0-9_])eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/, false},
      {~r/[A-Za-z0-9_.%+-]+@[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)+/, false}
    ]

    :rand.seed(:exsss, {1, 2, 3})
    pieces = ["eyJ", "a", ".", "-", "@", "bearer", " ", "=", "é", "Z", "_", "\n", "eyJb.c"]

    for _ <- 1..3_000 do
      text = Enum.map_join(1..Enum.random(1..14), fn _ -> Enum.random(pieces) end)

      expected =
        Enum.reduce(node, text, fn {regex, _}, text ->
          Regex.replace(regex, text, "[redacted]")
        end)

      assert Octri.Redactor.scrub(text) == expected, "for #{inspect(text)}"
    end
  end

  test "long hostile text is swept in linear time" do
    for text <- [
          String.duplicate("a", 1_000_000),
          String.duplicate("eyJ-", 250_000),
          String.duplicate("a@", 300_000),
          String.duplicate("1 ", 300_000),
          "bearer" <> String.duplicate(" ", 1_000_000)
        ] do
      {micros, _scrubbed} = :timer.tc(fn -> Octri.Redactor.scrub(text) end)
      assert micros < 2_000_000
    end
  end

  test "an error message and its stack are scrubbed", %{receiver: receiver} do
    Octri.capture_error(%RuntimeError{message: "mail to ada@example.com bounced"})
    assert [%{"error" => error}] = Receiver.payloads(receiver)
    assert error["message"] == "mail to [redacted] bounced"
    refute error["stack"] =~ "ada@example.com"
  end

  test "values an exception prints are redacted by name", %{receiver: receiver} do
    params = %{password: "hunter2", plan: "growth"}

    failures = [
      fn -> Map.fetch!(params, String.to_atom("missing")) end,
      fn -> {:ok, _value} = Function.identity({:error, params}) end,
      fn -> Function.identity(nil).(params) end,
      fn -> :erlang.error({:bad_thing, params}) end,
      fn -> Enum.to_list(Function.identity({:tuple, params})) end
    ]

    for failure <- failures do
      try do
        failure.()
      rescue
        error -> Octri.capture_error(error, stacktrace: __STACKTRACE__)
      end
    end

    Octri.capture_error({:nope, params}, kind: :throw)
    Octri.capture_error({:noproc, {GenServer, :call, [:shop, params, 5000]}}, kind: :exit)

    reports = Receiver.payloads(receiver)
    assert length(reports) == 7
    text = inspect(Enum.map(reports, &Map.take(&1["error"], ["message", "stack"])))
    refute text =~ "hunter2"
    assert hd(reports)["error"]["message"] =~ "growth"
  end

  test "arguments in a stacktrace are never sent", %{receiver: receiver} do
    try do
      String.to_integer("hunter2" |> String.to_atom() |> Function.identity())
    rescue
      error -> Octri.capture_error(error, stacktrace: __STACKTRACE__)
    end

    Octri.capture_error(%RuntimeError{message: "x"},
      stacktrace: [{Shop.Users, :login, ["ada", "hunter2"], [file: ~c"lib/users.ex", line: 3]}]
    )

    assert [_first, second] = Receiver.payloads(receiver)
    refute inspect(Receiver.payloads(receiver)) =~ ~s("hunter2")
    assert [%{"function" => "Shop.Users.login/2"}] = second["error"]["frames"]
  end

  # ── The user field ─────────────────────────────────────────────────────────

  test "user id survives, user credentials and identifiers do not", %{receiver: receiver} do
    user = %{
      id: "u_1",
      email: "ada@example.com",
      session_token: "st_1",
      customer_phone: "+1 555 0100"
    }

    assert capture(receiver, "profile update failed", user: user)["user"] == %{
             "id" => "u_1",
             "email" => "[redacted]",
             "session_token" => "[redacted]",
             "customer_phone" => "[redacted]"
           }
  end

  test "an id that looks like an email is left alone", %{receiver: receiver} do
    assert capture(receiver, "x", user: [id: "ada@example.com"])["user"] == %{
             "id" => "ada@example.com"
           }

    assert context(receiver, user: %{id: "ada@example.com"}) == %{
             "user" => %{"id" => "ada@example.com"}
           }
  end

  # ── Shapes ─────────────────────────────────────────────────────────────────

  test "structs are read by field, unless they hide something", %{receiver: receiver} do
    account = %Account{id: 1, name: "ada", pin: "1234", password: "hunter2"}

    assert context(receiver,
             card: %Card{holder: "Ada", card_number: "4242"},
             hidden: %Hidden{id: 1, pin: "1234"},
             account: account
           ) == %{
             "card" => %{"holder" => "Ada", "card_number" => "[redacted]"},
             "hidden" => "%Octri.Fixtures.Hidden{}",
             "account" => %{
               "id" => 1,
               "name" => "ada",
               "pin" => "[redacted]",
               "password" => "[redacted]",
               "owner_id" => nil
             }
           }
  end

  test "every kind of term has a readable form", %{receiver: receiver} do
    assert context(receiver,
             date: ~D[2026-12-22],
             moment: ~U[2026-12-22 10:00:00.123456Z],
             amount: Decimal.new("12.50"),
             link: URI.parse("https://example.com/a"),
             module: Octri.Plug,
             status: :paid,
             tags: MapSet.new(["a"]),
             range: 1..3,
             binary: <<255, 0, 1>>,
             bits: <<1::3>>,
             improper: [1 | 2],
             error: %RuntimeError{message: "for ada@example.com"},
             ratio: 1.5,
             empty: [],
             none: nil
           ) == %{
             "date" => "2026-12-22",
             "moment" => "2026-12-22T10:00:00.123Z",
             "amount" => "12.50",
             "link" => "https://example.com/a",
             "module" => "Octri.Plug",
             "status" => "paid",
             "tags" => ["a"],
             "range" => "1..3",
             "binary" => "[3 bytes]",
             "bits" => "[3 bits]",
             "improper" => [1, 2],
             "error" => "for [redacted]",
             "ratio" => 1.5,
             "empty" => [],
             "none" => nil
           }

    assert context(receiver, %{{1, 2} => 3})["{1, 2}"] == 3
  end

  test "nesting stops at eight levels", %{receiver: receiver} do
    deep = Enum.reduce(1..20, "leaf", fn _, inner -> %{next: inner} end)
    root = context(receiver, root: deep)["root"]

    # The payload and its context are the first two of the eight.
    levels = root |> Stream.iterate(& &1["next"]) |> Enum.take_while(&is_map/1) |> length()
    assert levels == 6
    assert get_in(root, List.duplicate("next", 6)) == "[truncated]"
  end

  test "awkward text survives as JSON", %{receiver: receiver} do
    text = "quote \" slash \\ tab \t line \n bell \a é 🚀"
    assert capture(receiver, text)["message"] == text
    assert capture(receiver, "bad " <> <<255>>)["message"] == "bad \uFFFD"
  end

  # ── Before send ────────────────────────────────────────────────────────────

  test "the hook can edit a payload, and redaction still runs after it", %{receiver: receiver} do
    Octri.set_before_send(fn payload ->
      put_in(payload, ["context", "note"], "call ada@example.com")
    end)

    assert capture(receiver, "build failed", context: %{step: %{name: "compile"}})["context"] ==
             %{"step" => %{"name" => "compile"}, "note" => "call [redacted]"}
  end

  test "the hook returning nil drops the event, and so does a failing one", %{receiver: receiver} do
    Octri.set_before_send(fn payload -> if payload["message"] != "noise", do: payload end)
    Octri.capture_event("noise")
    assert capture(receiver, "signal")["message"] == "signal"

    Octri.set_before_send(fn _payload -> raise "broken hook" end)
    Octri.capture_event("unhooked")
    assert length(Receiver.payloads(receiver)) == 1
  end
end
