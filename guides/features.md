# Features

What minato does for you beyond sending SQL, and the option that changes it
where there is one. [Configuration](configuration.md) has every option and its
default.

## Queries that fail without taking the connection with them

- **Deadlines cancel on the server.** When a statement passes its `timeout`,
  minato sends `CancelRequest` and reads the cancellation through. You get the
  server's own `57014` and the connection goes back to the pool ready for the
  next query, instead of being thrown away with an answer still on the wire.
- **A `COMMIT` the server turns into a `ROLLBACK` is reported as one.**
  PostgreSQL answers `COMMIT` with `ROLLBACK` when the transaction had already
  failed. minato returns `{error, transaction_rolled_back}`, so work that was
  thrown away is never reported as written.
- **A failed statement hands the connection back ready.** A socket failure
  hands back no connection at all, so a dead one is never reused.

## Security by default

- **SCRAM bound to the TLS session.** `SCRAM-SHA-256-PLUS` with
  `tls-server-end-point` is on by default under TLS, so a man in the middle
  cannot relay the authentication exchange and keep the session.
- **No `prefer` mode.** A server that declines TLS is refused, because
  declining is the one message an attacker on the connection can always send.
- **No cleartext password on a plain socket, and no MD5 unless `auth` lists
  it.** `auth` takes an allowlist of methods.
- **Nothing secret reaches a log.** Parameters are never emitted, passwords are
  never stored on a connection, and statements are logged only when you turn
  it on. A server error comes back with its code and names but without its
  message or detail, which can quote a row; `log_values` brings them back.
- **A password can be named, not written.** `{env, Name}` or `{file, Path}`
  is read on each connect and never stored.
- **Pools and listeners are sensitive processes.** They cannot be traced, and
  a crash report does not print their mailbox.

## A pool that sizes itself to the load

- **Starts with one connection and grows on demand** up to `size`, then closes
  idle ones back down to `min_size`. A node with twenty pools does not open two
  hundred connections at boot.
- **Fails fast when the database is gone.** A checkout against a pool that
  holds nothing and cannot connect answers `{error, disconnected}` at once
  rather than queueing every caller for the checkout timeout.
- **Resets session state on checkin**, retires connections past `max_age`, and
  warns once when one pool wants more than a quarter of `max_connections`.
- **`minato:health/1`** is a readiness probe, and `minato:give_away/3` moves a
  borrowed connection to another process.

## LISTEN/NOTIFY you can trust after a reconnect

The listener reconnects, re-issues every `LISTEN`, and tells each subscriber
with `{minato_listener, Name, resubscribed}`. `NOTIFY` has no replay, so that
message is your cue to catch up on whatever you missed.

## Fast on the wire

- **Result sets are framed in bulk.** One read with the remainder carried
  forward: 61 reads over 5000 rows, not one per message.
- **The socket NIFs are the transport.** A round trip costs about a third of
  the reductions it does over `gen_tcp`, and lending a connection out of the
  pool is a NIF call rather than two port reassignments. At sixty-four
  connections that is about a fifth more queries a second on a sixth less CPU.
  `transport => inet` is one option away. See [the benchmark](https://github.com/Taure/minato/blob/main/bench/README.md).
- **Decoding is planned once per statement**, from the row description, not
  decided again for every cell.

## Observable

`telemetry` spans for connect, query and checkout, where the checkout span
separates a slow database from a pool that is too small. Events for
connections opened and closed, notifications and listener reconnects. Logs are
`logger` reports under the `[minato]` domain. OpenTelemetry is a few lines of
glue, shown in [the observability guide](observability.md).

## Works behind PgBouncer

Tested through PgBouncer in transaction mode, with and without
`max_prepared_statements`. `prepared_statements => 0` turns the cache off for a
pooler that does not follow named statements.
