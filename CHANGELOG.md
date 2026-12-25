# Changelog

## Unreleased

- Both clients support `group`. The device remembers accounts across restarts and server `track` accepts `groups:` per event.
- Device: tracked events, `$identify` and user-property events carry the current screen as `$screen_name`.
- Both clients now include configured `$release`, `$update_id` and non-production `$environment` on every event.
- Device: the first event of each session carries `$session_start: true`.
- Both clients refuse `track("$group_set")` and drop caller or registered `$session_start`, `$groups`, `$referrer_host` and `$utm_*` properties with a warning.
- Server crash reports from `capture_errors: true` now send `$fatal: false`, because a crashed process leaves the VM running.
- On the device client, `capture_errors: true` was accepted and ignored in 0.1.0; it now reports crashed processes, so an app that already passes it starts sending those errors after upgrading.
- Device `time` and `time_end` measure named operations.
- Device `screen` sets `$screen_name` on error reports. Use `route_name` to normalise paths.
- Device init accepts `performance` and `performance_sample_rate`.
- Device `track` refuses reserved performance event names.
- Device error reports include `$mechanism` and 1-based frame lines when available. The BEAM provides no column numbers.
- Server `time/2` and `time/3` return timer handles for `time_end/2`.
- Server `track` refuses reserved performance event names.
- Server error reports include `$mechanism` and omit line or column numbers the runtime does not provide. The BEAM records no column.
- Tests now verify that server crash capture never reports normal or shutdown exits.

## 0.1.0 (2026-12-21)

- Both device and server clients support contract 1.2. They use the hosted endpoint by default and reject invalid explicit endpoints without sending data.
- The device client supports event tracking, identity, user properties, sessions, consent and event lifetimes.
- The supervised server client uses an in-memory queue and supports request contexts and bounded shutdown.
- Delivery features include gzip batches, retries and awaitable flush. The device client can recover offline events from a journal.
- Manual error capture includes stack frames, event history and rate limiting.
