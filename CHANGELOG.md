# Changelog

## 1.0.0

First public release.

- `capture_error/2` reports an exception, throw or exit with original source
  context for each stack frame in your own code.
- `capture_event/2` and `capture_span/1` send your own events and spans, with
  idempotent, best-effort delivery.
- `use Octri.Plug` watches the requests of a Phoenix endpoint or a `Plug.Router`:
  it times each one and reports unhandled failures.
- Request and sub-span timing, drawn as a waterfall in the dashboard:
  `start_span/2`, `with_span/3`, `instrument_function/3`, `instrument/2` for your own
  `:telemetry` events, and `auto_instrument/1` for Ecto, Finch, Req, Redix and
  LiveView.
- W3C `traceparent` propagation, so a server error links to the client SDK error
  for the same request.
- A bounded, supervised queue that sends in the background, with `flush/1` and
  `shutdown/1`.
- Credentials and direct identifiers are redacted before anything is sent.
  `add_scrub_fields/1` adds your own key names and `set_before_send/1` sees each
  payload first.
