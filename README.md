# Duckpanel Elixir SDK

## Quick start

Use Elixir 1.17 or later with Erlang/OTP 29. Add Duckpanel from Hex to
the dependencies in `mix.exs`.

```elixir
{:duckpanel, "~> 0.1"}
```

Run `mix deps.get`. The SDK has no runtime dependencies outside Elixir and OTP.

Start the default client once during application startup with your project key.

```elixir
{:ok, _pid} = Duckpanel.init(System.fetch_env!("DUCKPANEL_PROJECT_KEY"))
```

The client sends events to the hosted endpoint `https://ingest.duckpanel.io`.
You can read this default with `Duckpanel.default_endpoint/0`.

Set `release`, `update_id` and `environment` at startup to include them on every event.
Only error reports include `environment` in production.

## Self-hosting

Pass your base URL explicitly when starting the client. The SDK never reads
`DUCKPANEL_ENDPOINT` on its own.

```elixir
{:ok, _pid} =
  Duckpanel.init(System.fetch_env!("DUCKPANEL_PROJECT_KEY"),
    endpoint: System.fetch_env!("DUCKPANEL_ENDPOINT")
  )
```

Use an absolute HTTP or HTTPS URL without a query or fragment. The client
removes trailing slashes, keeps any path prefix and adds the batch path
and project key. For example, a base URL ending in `/analytics/` sends
batches to `/analytics/v1/batch?key=…`.

Omitting `endpoint` or passing `nil`, an empty string or whitespace alone
selects the hosted default. Any invalid endpoint leaves the client
uninitialised and produces this warning.

```text
duckpanel: invalid endpoint; expected an http(s) base URL without query or fragment
```

The client ignores calls and sends nothing. It never falls back to the
hosted endpoint after an invalid value. Call `Duckpanel.init` again with
a valid endpoint to start the client.

## Track

```elixir
Duckpanel.register(%{plan: "trial"})
Duckpanel.track("checkout_started", %{items: 3})
```

The client sends gzip-compressed batches in the background after 50 events
or 10 seconds by default. Use `Duckpanel.flush(5_000)` to wait up to five
seconds for the current send attempts. Failed attempts can remain queued
for retry.

Device `track` warns and drops events named `$error`, `$timing`, `$app_start`,
`$screen_load`, `$web_vitals`, `$hang`, `$frame_stats` or `$network_stats`.

## Timings

```elixir
Duckpanel.time("import")
n = import_rows()
Duckpanel.time_end("import", %{rows: n})
```

Timers use a monotonic clock and round to whole milliseconds. Durations
over 24 hours are dropped with a warning. Timings omit registered properties.
Keys passed to `time_end` cannot start with `$`.

Use names of 1–255 characters. Starting a running timer warns and restarts
it. Starting a 101st timer or ending one that isn't running warns and does
nothing.

## Screens

Tracked events and user updates carry the current screen as `$screen_name` when known.

Call `Duckpanel.screen(name)` when the screen changes. The client sends the
name as given, so keep IDs out. It warns and truncates names longer than
200 characters. For paths, use `Duckpanel.screen(Duckpanel.route_name(path))`.
For example, `/orders/42?tab=items` becomes `/orders/*`.

## Groups

The device remembers one account per type across restarts. Tracked events,
user updates and errors include the current accounts in `$groups`. Timings omit them.
Passing properties also queues a `$group_set` event.

```elixir
Duckpanel.group("company", "acme", %{plan: "pro"})
Duckpanel.track("order_paid")
Duckpanel.group("company", nil) # Forget this company
```

Use up to five types. Each type must contain 1–40 lowercase ASCII letters,
digits or underscores. IDs must contain 1–255 Unicode characters.
Invalid calls warn and leave accounts unchanged. Opting out keeps accounts
and ignores group calls until opt-in. `Duckpanel.reset()` forgets all accounts.

## Performance options

The device client accepts `performance` and `performance_sample_rate` (0–1,
default 1) at init for contract compatibility. Elixir collects no automatic
performance measurements. These options leave custom timers unaffected.

## Identify

```elixir
Duckpanel.identify("user-42")
Duckpanel.set_user_properties(%{plan: "paid"})
Duckpanel.set_once(%{source: "referral"})
Duckpanel.increment("orders", 1)
```

Call `Duckpanel.reset()` on sign-out to start a new anonymous session and
clear registered properties. Previously queued events retain their identity.

## Opt-out

```elixir
Duckpanel.opt_out()
true = Duckpanel.opted_out?()
Duckpanel.opt_in()
```

Opting out clears pending events and stops collection. The choice survives
restarts. Set `opt_out_by_default: true` at init to wait for consent.

## Lifetime

Pass `ttl: %{months: 1}` at init to set a one-month default. A shorter
event lifetime takes precedence. Use whole months, weeks or days totaling 1 to 3,650 days.
Months follow the UTC calendar.

```elixir
Duckpanel.track("preview_opened", %{}, ttl: %{days: 2})
```

## Error capture

```elixir
try do
  process_order.()
rescue
  error ->
    Duckpanel.capture_error(error, __STACKTRACE__, %{step: "checkout"})
    reraise error, __STACKTRACE__
end
```

Manual capture saves accepted reports before returning. Reports set
`$mechanism` to `exception` and include the current `$screen_name` when set.
Stack frames include a 1-based line number when available. The BEAM
provides no column number.

The SDK sends the error message exactly as `Exception.message/1` returns
it. To scrub it, pass a `before_send` function when starting either client.
It receives the report map and returns it with `"$error_message"` replaced,
or `nil` to drop the report.

Automatic capture is off by default. Pass `capture_errors: true` at init to
report crashed processes with `$handled` set to false. Normal and shutdown
exits, including supervisor stops, are ignored. Logger output is unchanged.

## Offline storage

By default the client stores state under the platform user data directory
for duckpanel. Set `storage_directory` to choose a writable directory.

Each queued event is written to a journal before the call returns. Full
snapshots normally group about 100 ms of changes. A hard process kill loses
no completed writes on working storage. Recovery ignores a torn final line
and skips entries already included in the snapshot. Identity, registered
properties and consent changes are saved immediately. Flush and normal
shutdown save pending work and attempt delivery.

## Server

For a backend serving many users, add this child to your application's supervision
tree before the web endpoint. The separate `Duckpanel.ServerClient` requires a project key and
uses the same optional `endpoint` as the device client.

```elixir
{Duckpanel.ServerClient,
 key: System.fetch_env!("DUCKPANEL_PROJECT_KEY"),
 name: MyApp.Analytics}
```

In an existing Phoenix app, run this plug after authentication sets
`conn.assigns.current_user`. The SDK itself has no Phoenix dependency.

```elixir
defmodule MyAppWeb.AnalyticsPlug do
  alias Duckpanel.ServerClient
  def init(opts), do: opts

  def call(conn, _opts) do
    id = to_string(conn.assigns.current_user.id)
    ctx = ServerClient.context(MyApp.Analytics, id, %{method: conn.method})
    ServerClient.track(ctx, "request_received")
    Plug.Conn.assign(conn, :analytics, ctx)
  end
end
```

Reuse `conn.assigns.analytics` as the first argument to `track`,
`set_user_properties`, `set_once`, `increment` or `capture_error` within
that request. Concurrent handles keep their IDs and properties separate.
Without a handle, pass the ID on each event or user update, as in
`Duckpanel.ServerClient.track(MyApp.Analytics, id, "order_paid")`.
Missing, empty or non-string IDs cause a warning and the call is dropped.

Set `release`, `update_id` and `environment` at startup to include them on every event.
Only error reports include `environment` in production.

Events include `$platform` ("server"), `$runtime` ("elixir") and
`$runtime_version` (from `System.version/0`). Later properties win in this
order — `default_props`, automatic properties, context properties, caller
properties.

Pass `groups: %{company: "acme"}` to `track` for one event or use
`ServerClient.group/5` to set account properties without remembering the account.

Server `track` refuses the reserved names `$error`, `$timing`, `$app_start`,
`$screen_load`, `$web_vitals`, `$hang`, `$frame_stats` and `$network_stats`.

### Timings

```elixir
timer = Duckpanel.ServerClient.time(MyApp.Analytics, user_id, "import")
n = import_rows()
Duckpanel.ServerClient.time_end(timer, %{rows: n})
```

`ServerClient.time(ctx, name)` uses the context handle's bound ID.
The client measures elapsed time on a monotonic clock and rounds to whole
milliseconds, with halves rounded up. It warns and drops timings over
24 hours. Ending a timer twice warns and sends nothing the second time.

Timings include only automatic properties and those you pass to `time_end`.
Default and context properties are omitted. The client refuses property
keys that start with `$`.

### Error reports

An explicit `distinct_id` option takes precedence in `capture_error`.
When omitted, the handle's ID wins over the fallback. Manual reports
outside a context without an ID and automatic reports use the fixed
literal `$server` across SDKs. The client never generates or stores that
ID as user identity. A present but invalid ID triggers a warning and
drops the report.

Server reports set `$mechanism` to `exception`. Stack frames include a
1-based line number when the BEAM provides one. The BEAM records no
column, so frames omit it.

The environment defaults to `production`. Automatic crash reporting is
off by default. Set `capture_errors: true` on the child to enable it.
Normal and shutdown exits, including a supervisor stopping a process,
are never reported. Existing Logger handlers still receive every event.

### Shutdown and storage

Stopping the supervision tree flushes the queue. The `signals` capability
uses normal BEAM application shutdown on SIGTERM and preserves exit status
0. To close explicitly, call `Duckpanel.ServerClient.shutdown(MyApp.Analytics)`.
Shutdown stops timers and waits up to `shutdown_timeout_ms` (default 5000,
clamped to 0–60000 with a warning). The client warns with the undelivered
count if work remains. Later calls warn and do nothing.

The long-lived BEAM process can batch across requests, so `per_request`
delivery (C-SRV-8) does not apply. The queue lives only in memory. Nothing
is written to disk, so unsent work is lost if the process dies.

A shared server has no current user or device. It offers no `identify`,
`reset`, `register`, `opt_out` or `opt_in`. Check consent in your application
before sending. The client creates no sessions and adds no `$session_id`,
`$os`, `$locale`, `$screen` or other device metadata.

## Conformance

Both clients meet contract 1.3 as checked against the untagged suite.

| Conformance report | PASS | FAIL | SKIP | Skipped rules |
| --- | ---: | ---: | ---: | --- |
| [Device](https://github.com/duckpanel/duckpanel-elixir/blob/main/docs/conformance/contract-1.3.txt) | 61 | 0 | 16 | C-PLAT-5, C-PLAT-8, C-PLAT-9 (platform); C-NAT-4, C-PERF-1, C-PERF-3, C-PERF-4, C-HANG-1, C-HANG-2, C-ATT-1–7 (not applicable to a headless client) |
| [Server](https://github.com/duckpanel/duckpanel-elixir/blob/main/docs/conformance/contract-1.3-server.txt) | 46 | 0 | 1 | C-SRV-8 (no `per_request` capability) |
