# Changelog

## 0.1.0 (2026-12-21)

- Both device and server clients support contract 1.2. They use the hosted endpoint by default and reject invalid explicit endpoints without sending data.
- The device client supports event tracking, identity, user properties, sessions, consent and event lifetimes.
- The supervised server client uses an in-memory queue and supports request contexts and bounded shutdown.
- Delivery features include gzip batches, retries and awaitable flush. The device client can recover offline events from a journal.
- Manual error capture includes stack frames, event history and rate limiting.
