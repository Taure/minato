# minato

港 - harbour. Where connections dock and wait to be dispatched.

A PostgreSQL client for Erlang, written from the protocol documentation up.
Pooled connections, extended queries with a prepared statement cache,
transactions with savepoints, `LISTEN`/`NOTIFY`, TLS with channel binding and
telemetry, over the socket NIFs, on Linux and Windows.

## Install

```erlang
{deps, [{minato, "~> 1.2"}]}.
```

```erlang
{ok, _Pid} = minato:start_pool(main, #{
    size => 10,
    connection => #{host => "localhost", user => ~"minato",
                    password => ~"minato", database => ~"minato_test"}
}),

{ok, #{rows := [{42}]}} = minato:query(main, ~"SELECT $1::int4", [42]),

{ok, done} = minato:transaction(main, fun(Conn) ->
    {ok, _Result, Written} = minato_query:query(Conn, ~"INSERT INTO t VALUES ($1)", [1]),
    {ok, done, Written}
end).
```

[Getting started](guides/getting-started.md) is the ten minute version.

## Features

### Queries that fail without taking the connection with them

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

### Security by default

- **SCRAM bound to the TLS session.** `SCRAM-SHA-256-PLUS` with
  `tls-server-end-point` is on by default under TLS, so a man in the middle
  cannot relay the authentication exchange and keep the session.
- **No `prefer` mode.** A server that declines TLS is refused, because
  declining is the one message an attacker on the connection can always send.
- **Cleartext passwords are refused on a plain socket**, and `auth` takes an
  allowlist of methods.
- **Nothing secret reaches a log.** Parameters are never emitted, passwords are
  never stored on a connection, and statements are logged only when you turn
  it on.

### A pool that sizes itself to the load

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

### LISTEN/NOTIFY you can trust after a reconnect

The listener reconnects, re-issues every `LISTEN`, and tells each subscriber
with `{minato_listener, Name, resubscribed}`. `NOTIFY` has no replay, so that
message is your cue to catch up on whatever you missed.

### Fast on the wire

- **Result sets are framed in bulk.** One read with the remainder carried
  forward: 61 reads over 5000 rows, not one per message.
- **The socket NIFs are the transport.** A round trip costs about a third of
  the reductions it does over `gen_tcp`, and lending a connection out of the
  pool is a NIF call rather than two port reassignments. At sixty-four
  connections that is about a fifth more queries a second on a sixth less CPU.
  `transport => inet` is one option away. See [the benchmark](bench/README.md).
- **Decoding is planned once per statement**, from the row description, not
  decided again for every cell.

### Observable

`telemetry` spans for connect, query and checkout, where the checkout span
separates a slow database from a pool that is too small. Events for
connections opened and closed, notifications and listener reconnects. Logs are
`logger` reports under the `[minato]` domain. OpenTelemetry is a few lines of
glue, shown in [the observability guide](guides/observability.md).

### Works behind PgBouncer

Tested through PgBouncer in transaction mode, with and without
`max_prepared_statements`. `prepared_statements => 0` turns the cache off for a
pooler that does not follow named statements.

## Status

1.x: the API is settled and a breaking change costs a major version. It runs
in production under [kura](https://github.com/Taure/kura),
[shigoto](https://github.com/Taure/shigoto) and [asobi](https://asobi.dev)'s
hosted game environments. Read [the design guide](guides/design.md) for the
decisions you would be taking on, and what it deliberately does not do.

## Guides

- [Getting started](guides/getting-started.md) - pool, query, transaction, listen
- [Configuration](guides/configuration.md) - every option, its default, and why
- [Types](guides/types.md) - what a value comes back as, and what happens to a
  type minato has no codec for
- [Security](guides/security.md) - TLS, channel binding, credentials, and what
  never reaches a log
- [Observability](guides/observability.md) - the events, the logs, and what to
  alert on
- [Design](guides/design.md) - the four decisions everything else follows from

## Testing

`rebar3 eunit` needs nothing installed: unit tests and PropEr round trips for
every type in both wire formats, byte for byte tests of every protocol message
against the documented format, framing properties that cut a stream at every
byte and require it back whole, and SCRAM tampering properties stated over every
byte position rather than as a few examples. The protocol round trips do not
compare an encoder against itself: frontend messages are read back by a separate
reader written from the same documentation, and backend messages are built by a
separate writer.

`rebar3 ct` needs a PostgreSQL:

```
docker compose -f test/docker-compose.yml up -d
rebar3 ct
docker compose -f test/docker-compose.yml down -v
```

- **differential** - every type against `pg_types` as a black box oracle *and*
  against PostgreSQL as the judge, in both wire formats
- **round trip** - the same corpus through minato's own connection and pool, as
  a bound parameter and as a column of a real table
- **properties** - result sets of any size, any number of parameters, nulls in
  any position, UTF-8 of any content, `bytea` of any size, tuples against maps,
  prepared against unprepared
- **authentication** - the whole SASL exchange over a real socket, including
  recomputing the verifier PostgreSQL stored in `pg_authid`
- **TLS** - a verified handshake against a second server with `ssl=on`, whose
  certificate authority it generates at start up so no key is in this
  repository, a certificate for another host refused, and `pg_stat_ssl` asked
  whether the session is really encrypted
- **soak** - concurrent workers checking their own answers, with backends killed
  underneath them, and the pool measured at rest afterwards
- **PgBouncer** - the same paths through a pooler in transaction mode, with
  and without it following named statements, and which backend answered

CI runs all of it on OTP 28 and 29, and the Common Test suites again on each
supported PostgreSQL.

## Supported versions

| | tested | |
| --- | --- | --- |
| PostgreSQL | 14, 15, 16, 17, 18 | every Common Test suite passes on each; 17 is what the compose file starts by default |
| Erlang/OTP | 28, 29 | |
| PgBouncer | 1.26, transaction mode | see [the configuration guide](guides/configuration.md#pgbouncer-and-connection-poolers) for what does not cross a pooler |

`MINATO_PG_TAG` picks the server the compose file starts, and a server will not
open the data directory of another major, hence the `down -v`:

```
docker compose -f test/docker-compose.yml down -v
MINATO_PG_TAG=14 docker compose -f test/docker-compose.yml up -d
```

PostgreSQL 13 and older are past their end of life and are not tested.

## Requirements

Build and test on OTP 28 or later. OTP 29 is the intended floor for released
versions; the `minimum_otp_vsn` gate reads `28` because the pre-push checklist
runs `elp lint` and `elp eqwalize-all` and ELP publishes no OTP 29 binary.

## Provenance

minato is an independent implementation. It contains no code from any other
project and is not a fork of one. Wire formats are taken from the PostgreSQL
documentation and the documented binary send and receive representations.

## Licence

Apache-2.0. Copyright 2026 Daniel Widgren. See
[LICENSE](LICENSE).
