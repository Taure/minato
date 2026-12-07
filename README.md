# minato

[![Hex.pm](https://img.shields.io/hexpm/v/minato.svg)](https://hex.pm/packages/minato)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/minato)
[![CI](https://github.com/Taure/minato/actions/workflows/ci.yml/badge.svg)](https://github.com/Taure/minato/actions/workflows/ci.yml)

港 - harbour. A PostgreSQL client for Erlang.

Pooled connections, prepared statement cache, transactions with savepoints,
`LISTEN`/`NOTIFY`, TLS with channel binding and telemetry. Linux and Windows.

## Install

```erlang
{deps, [{minato, "~> 2.0"}]}.
```

```erlang
{ok, _Pid} = minato:start_pool(main, #{
    size => 10,
    connection => #{host => "localhost", user => ~"app",
                    password => ~"secret", database => ~"app"}
}),

{ok, #{rows := [{42}]}} = minato:query(main, ~"SELECT $1::int4", [42]),

{ok, done} = minato:transaction(main, fun(Conn) ->
    {ok, _Result, Written} = minato_query:query(Conn, ~"INSERT INTO t VALUES ($1)", [1]),
    {ok, done, Written}
end).
```

## Features

- **Deadlines cancel on the server.** A timed-out statement returns `57014`
  and the connection stays in the pool.
- **Failed commits are errors.** A `COMMIT` the server turns into a `ROLLBACK`
  returns `{error, transaction_rolled_back}`.
- **Secure by default.** SCRAM-SHA-256-PLUS under TLS, no `prefer` mode, no
  cleartext password and no MD5 unless asked, and no parameters, passwords or
  server error text in logs.
- **A pool that sizes itself.** Grows on demand, shrinks when idle, fails fast
  when the database is gone.
- **LISTEN/NOTIFY that survives reconnects**, and tells subscribers when they
  may have missed something.
- **Fast on the wire.** Socket NIF transport and bulk-framed result sets.
- **Observable.** `telemetry` spans for connect, query and checkout.
- **PgBouncer** in transaction mode.

The [features guide](guides/features.md) has the detail.

## Documentation

Full documentation is on [HexDocs](https://hexdocs.pm/minato):

- [Getting started](guides/getting-started.md)
- [Features](guides/features.md)
- [Configuration](guides/configuration.md)
- [Types](guides/types.md)
- [Security](guides/security.md)
- [Observability](guides/observability.md)
- [Design](guides/design.md)
- [Testing and support](guides/testing.md)

## Supported versions

PostgreSQL 14 to 18, Erlang/OTP 28 and 29, PgBouncer 1.26. Every version is
tested in CI.

## Status

2.x: the API is stable and a breaking change costs a major version. It runs in
production under [kura](https://github.com/Taure/kura),
[shigoto](https://github.com/Taure/shigoto) and [asobi](https://asobi.dev).

minato is an independent implementation written from the PostgreSQL protocol
documentation.

## Licence

Apache-2.0. Copyright 2026 Daniel Widgren. See [LICENSE](LICENSE).
