# Octri (Elixir)

**Error and performance monitoring for Elixir services.** Report exceptions with
original source context per stack frame, time every request and the work inside
it into a waterfall, and join each server error to the client SDK error for the
same request through the W3C `traceparent` header. In the dashboard you see the
full client and server stack under one trace.

Octri turns an OpenAPI spec into a documentation site, client SDKs for twelve
languages, an MCP server your AI assistant can call, and monitoring for the
API behind them. This package is the Elixir monitoring runtime, and it works on
its own: a generated Octri API SDK is not required. See
[octri.dev/monitoring](https://octri.dev/monitoring).

Elixir 1.17 or newer. No required dependencies: requests go through Erlang's own
HTTP client. Plug, Phoenix, Ecto, Finch and Redix are picked up when you have them.

## Install

```elixir
def deps do
  [
    {:octri, "~> 1.0"}
  ]
end
```

## Setup

```elixir
# config/runtime.exs
config :octri,
  url: "https://monitoring.example.com",
  token: System.get_env("OCTRI_TOKEN"),
  environment: "<your project id>",
  release: System.get_env("GIT_SHA") # optional
```

That is all it takes to start. Without a `:url` the package stays idle, so leave it
out in development and test. To configure it from code instead, call `Octri.init/1`
with the same options.

Hosted users can copy the project-scoped URL, token, and environment from the
Monitoring connection settings (or its API). Leave `:token` out only when
pointing at an open self-hosted ingest endpoint. Every request carries an
idempotency key.

Enable Monitoring for this project in the dashboard (or its API) before
deploying. Enabling it creates or rotates the project ingest token; events are
rejected while Monitoring is off. This SDK configures local reporting only and
cannot enable Monitoring for a project.

### Phoenix and Plug

Add `use Octri.Plug` to your endpoint, or to your `Plug.Router` when there is no
endpoint:

```elixir
defmodule ShopWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :shop
  use Octri.Plug

  # ...
end
```

It times each request, reports what your code did not handle with the incoming
`x-request-id`, and raises it again so your error pages still answer. A 404, a
malformed request and a caller who hung up are not errors and are not reported.

Exceptions in a connected LiveView never pass through the endpoint.
`Octri.auto_instrument/1`, further down, reports those.

## Standalone events

No generated API SDK is required to send your own events:

```elixir
Octri.capture_event("checkout.completed",
  user: %{id: customer.id},
  tags: %{region: "eu-west", plan: "growth"},
  context: %{order_id: order.id, total: order.total}
)
```

`capture_event/2` also takes `:level`, `:breadcrumbs`, `:fingerprint`,
`:operation_id`, `:method`, `:path`, `:status_code`, `:latency_ms`, `:attempt`,
`:request_id`, `:trace`, `:span_id` and `:timestamp`. Set `:event_id` to make a
retried delivery idempotent.

## Reporting an error

```elixir
try do
  Payments.charge!(order)
rescue
  error ->
    Octri.capture_error(error,
      stacktrace: __STACKTRACE__,
      method: "POST",
      path: "/orders",
      status_code: 502
    )

    {:error, :payment_failed}
end
```

Pass `__STACKTRACE__`: Elixir only hands it out inside `rescue` and `catch`. For an
`{:error, reason}` there is none, and the report shows where you captured it:

```elixir
with {:error, reason} <- Payments.charge(order) do
  Octri.capture_error(reason)
end
```

During a request the error joins that request's trace by itself.

The lines around each frame are read from your source when it is on the machine.
A release does not contain it, so upload it once per release with the
[Octri CLI](https://github.com/octridev/octri-cli) and the dashboard fills them in.

Errors are grouped by the frames in your own applications. Those are the ones that
start Octri and the ones named like them: `shop` and `shop_core` next to
`shop_web`. List them when yours are named otherwise:

```elixir
config :octri, in_app: [:shop_web, :inventory]
```

## Sub-spans (where time goes)

Call `auto_instrument/1` once, in your application's `start/2`, before the
supervisor starts your repos:

```elixir
def start(_type, _args) do
  Octri.auto_instrument()
  Supervisor.start_link(children(), strategy: :one_for_one)
end
```

It traces Ecto queries, Finch and Req requests and Redix commands made during a
request, and reports exceptions in a connected LiveView. It listens to the
`:telemetry` events these libraries publish, so nothing is wrapped or patched.

Your own `:telemetry.span/3` events can join them:

```elixir
Octri.instrument([:shop, :catalog, :lookup], op: "cache")
```

Time anything else with a small helper:

```elixir
orders = Octri.with_span("orders.list", [op: "db"], fn -> Orders.list() end)
```

Or manage a span directly:

```elixir
span = Octri.start_span("report.render", op: "cache")

case Report.render(order) do
  {:ok, _report} -> Octri.finish_span(span)
  {:error, _reason} -> Octri.finish_span(span, :error)
end
```

`op` (`"db"`, `"cache"`, `"http"`, and so on) color-codes the waterfall. A `Task` sees the
span of the process that started it. Requests to the monitoring backend are never
traced (no feedback loop).

## Joining the caller's trace yourself

`Octri.Plug` does this for web requests. In a message consumer or a job, read the
header and make it the active span:

```elixir
trace = Octri.trace_from_header(message.headers["traceparent"])
span_id = Octri.new_span_id()
started = DateTime.utc_now()

Octri.run_with_span_context(%{trace_id: trace.trace_id, span_id: span_id}, fn ->
  Consumer.handle(message)
end)

Octri.capture_span(
  trace_id: trace.trace_id,
  span_id: span_id,
  parent_span_id: trace.parent_span_id,
  name: "orders.consume",
  start_time: started,
  end_time: DateTime.utc_now()
)
```

`trace_from_header(nil)` starts a fresh trace, so the same code works for messages
that arrive without a header.

## Delivery

No call waits for the network or raises. Payloads go into a queue that one supervised
process empties, and what piled up behind a request is sent together. The queue
holds 1,000 payloads (`:max_queue_size`). When it is full, new ones are dropped, so
a monitoring outage costs a fixed amount of memory and nothing else.

What is still queued is sent when your release stops, for up to two seconds. In a
script that ends on its own, wait for it:

```elixir
Octri.flush()
```

`Octri.shutdown/1` does the same and then stops reporting.

---

## What gets redacted

Payloads are scrubbed on the way out, so a credential that ended up in a log
line or a context object never reaches the dashboard.

Any key whose name looks like a credential (`password`, `secret`, `token`,
`apiKey`, `authorization`, `cookie`, `ssn` and the rest of the usual list) has
its value replaced with `[redacted]`, at any depth. Matching ignores case and
separators, so `api_key`, `apiKey` and `X-API-KEY` are all the same key.

Free text is swept too: the message, an error message and its stack, and
anything else you send as a string. Bearer tokens, JWTs, card numbers and email
addresses come out as `[redacted]`. A card number has to pass the Luhn check
first, so an order number or a timestamp survives.

`user.id` is retained so the dashboard can count affected users. Direct
identifier keys in `user`, including `email`, `phone`, `address`, `userAgent`,
and `ipAddress`, are replaced with `[redacted]` before sending. Other strings
inside `user` are not scanned as free text, so do not put personal data there.

Redaction is not consent management. This SDK does not collect or record
end-user consent; call capture methods only after your application decides it
may send data. Use the hook below to remove fields or drop events.

Exceptions that print a value, such as `KeyError`, have the secrets in that value
redacted before they are turned into text. The arguments a stacktrace can carry are
never sent, only how many there were.

Add your own key names:

```elixir
Octri.add_scrub_fields([:account_number, "otp"])
```

Or take the payload yourself, and return `nil` to drop the event:

```elixir
Octri.set_before_send(fn payload ->
  if payload["path"] == "/health", do: nil, else: payload
end)
```

Redaction runs after your hook, so a hook cannot leak a credential by accident.

## The rest of Octri

| Product | What it does |
|---|---|
| [API Studio](https://octri.dev/api-studio) | Your OpenAPI spec becomes a hosted documentation site with a live request playground, editable page by page. |
| [SDK Studio](https://octri.dev/sdk-studio) | The same spec becomes client libraries for twelve languages, versioned and released together. |
| [MCP](https://octri.dev/mcp) | Your endpoints and docs become tools an AI assistant can call, generated from the same spec. |
| [Monitoring](https://octri.dev/monitoring) | Errors, traces, uptime and releases for the API, joined to the SDK calls that reached it. |

### Monitoring runtimes

- [Node](https://github.com/octridev/octri-node)
- [Python](https://github.com/octridev/octri-python)
- [Go](https://github.com/octridev/octri-go)
- [Ruby](https://github.com/octridev/octri-ruby)
- [Rust](https://github.com/octridev/octri-rust)
- [PHP](https://github.com/octridev/octri-php)
- [Java](https://github.com/octridev/octri-java)
- [Kotlin](https://github.com/octridev/octri-kotlin)
- [Swift](https://github.com/octridev/octri-swift)
- [Dart](https://github.com/octridev/octri-dart)
- [C#](https://github.com/octridev/octri-csharp)
- [Elixir](https://github.com/octridev/octri-elixir)

### More

- [Documentation](https://octri.dev/developers)
- [Pricing](https://octri.dev/pricing)
- [Changelog](https://github.com/octridev/octri-elixir/blob/main/CHANGELOG.md)

MIT licensed.
