# minato

minato is a PostgreSQL client for Erlang that keeps the connection usable when a query fails.

[![Hex.pm](https://img.shields.io/hexpm/v/minato.svg)](https://hex.pm/packages/minato)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/minato)
[![CI](https://github.com/Taure/minato/actions/workflows/ci.yml/badge.svg)](https://github.com/Taure/minato/actions/workflows/ci.yml)
[![License](https://img.shields.io/hexpm/l/minato.svg)](LICENSE)

港 - harbour.

## What is minato?

A pure-Erlang PostgreSQL client with a self-sizing pool, a prepared statement
cache, transactions with savepoints, `LISTEN`/`NOTIFY`, TLS with channel
binding and telemetry. It is written from the PostgreSQL protocol
documentation, and it is the driver under
[kura_postgres](https://github.com/Taure/kura_postgres) and
[shigoto](https://github.com/Taure/shigoto).

```erlang
{ok, #{rows := [{42}]}} = minato:query(main, ~"SELECT $1::int4", [42]),

{ok, done} = minato:transaction(main, fun(Conn) ->
    {ok, _Result, Written} = minato_query:query(Conn, ~"INSERT INTO t VALUES ($1)", [1]),
    {ok, done, Written}
end).
```

## Quick start

1. Add the dependency to `rebar.config`, and `minato` to `applications` in
   your `.app.src`:

   ```erlang
   {deps, [{minato, "~> 2.1"}]}.
   ```

2. Start a pool:

   ```erlang
   {ok, _Pid} = minato:start_pool(main, #{
       size => 10,
       connection => #{host => "localhost", user => ~"app",
                       password => ~"secret", database => ~"app"}
   }).
   ```

3. Query it:

   ```erlang
   {ok, #{command := select, rows := Rows}} =
       minato:query(main, ~"SELECT id, name FROM users WHERE id = $1", [1]).
   ```

The [getting started guide](guides/getting-started.md) covers starting pools
from the application environment, results and errors.

## Why minato

- **Deadlines cancel on the server** - a timed-out statement returns `57014`
  and the connection stays in the pool.
- **Failed commits are errors** - a `COMMIT` the server turns into a
  `ROLLBACK` returns `{error, transaction_rolled_back}`.
- **Secure by default** - SCRAM-SHA-256-PLUS under TLS, no `prefer` mode, no
  cleartext or MD5 unless asked, and no parameters, passwords or server error
  text in logs.
- **A pool that sizes itself** - grows on demand, shrinks when idle, resets
  each session on checkin, and fails fast when the database is gone.
- **LISTEN/NOTIFY that survives reconnects** - and tells subscribers when they
  may have missed something.
- **Observable** - `telemetry` spans for connect, query and checkout.
- **Measured in the open** - [postgres-client-bench](https://github.com/Taure/postgres-client-bench)
  runs minato beside eight clients in five languages, behind a correctness
  gate, with the method to reproduce it.

## Supported versions

PostgreSQL 14 to 18, Erlang/OTP 28 and 29, PgBouncer 1.26, on Linux and
Windows. Every version is tested in CI.

2.x: the API is stable and a breaking change costs a major version. See the
[changelog](CHANGELOG.md) and the [security policy](SECURITY.md).

## Documentation

Full documentation is on [HexDocs](https://hexdocs.pm/minato):
[getting started](guides/getting-started.md),
[features](guides/features.md),
[configuration](guides/configuration.md),
[types](guides/types.md),
[security](guides/security.md),
[observability](guides/observability.md),
[design](guides/design.md),
[testing and support](guides/testing.md).

## Licence

Apache-2.0. Copyright 2026 Daniel Widgren. See [LICENSE](LICENSE).
