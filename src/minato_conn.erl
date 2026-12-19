-module(minato_conn).
-moduledoc """
One connection to a PostgreSQL server, owned by the process that opened it.

`connect/1` performs the whole opening exchange - TCP, optionally TLS, the
`StartupMessage`, authentication through `m:minato_auth`, and then the
parameters and the `BackendKeyData` the server volunteers - and hands back a
connection the calling process owns outright.

There is no connection process. The socket is `{active, false}` and belongs to
the caller, so a query is a send and a read on the caller's own scheduler slot
rather than a message to a `gen_server` that puts every caller behind the
slowest one. The PostgreSQL protocol is FIFO per connection, so a single owning
process is an unpreemptable queue: one slow query stalls every other caller of
that process, and no timeout on the caller's side can take the connection back.
Caller ownership also gives session pinning, which transactions, advisory locks,
`SET ROLE` and `LISTEN` all need to be correct rather than merely fast.

That is why `t:conn/0` is threaded through `next/1` rather than being a handle
with hidden state: bytes that have arrived but have not been read yet live in
the connection, so a caller that drops the returned connection drops the buffer
with it.

## Reading

`next/1` answers with the next message, reading from the socket only when
nothing already decoded is waiting. A read frames everything that arrived, so
one `recv` yields as many messages as the server sent - which is the whole point
of `minato_protocol:frame/1` - without the caller ever seeing the buffer.

Every read passes an explicit timeout. A read that times out leaves the
connection with an unknown number of bytes still to come, so the connection is
no longer usable and `next/1` says so with `{error, {socket, timeout}}`; the
owner closes it. Recovering the stream would mean knowing how far through a
message the far end was, which is exactly what a timeout means we do not know.

## TLS

`ssl => true` upgrades the socket before the startup message, and refuses to
continue when the server answers that it will not do TLS. There is no `prefer`
mode. A mode that continues in the clear when the server declines is a mode the
man in the middle chooses, because declining is the one message an attacker
sitting on the connection can always produce.

Verification is on by default: `verify_peer` against the OS trust store, with
the hostname checked and `server_name_indication` set, which OTP needs to be
told explicitly on a socket upgrade. Anything passed in `ssl_options` replaces
the default for that option and nothing else, so turning verification off is
possible and has to be written down.

`{server_name_indication, disable}` is not a way to write it down. It keeps the
name out of the handshake, and the certificate is still checked for `host`,
which `m:ssl` alone would stop doing. The check is made when the handshake is
over and before anything is sent in the session, and one that fails is
`{error, {tls, {bad_cert, hostname_check_failed}}}`. `{verify, verify_none}`, a
`verify_fun` or a `customize_hostname_check` is what changes the check.

Every handshake is a full one. `m:ssl` keeps the TLS 1.2 sessions of all the
clients on a node in one place and resumes one for a later connection to the
same address without the server presenting a certificate again, so what a
resumed connection trusts is whatever the connection that opened the session
was willing to accept. minato neither leaves a session there nor takes one
from there: `{reuse_sessions, false}` and `{session_tickets, disabled}` are
defaults, and `ssl_options` that ask for anything else are refused as
`{invalid_option, ssl_options}`. A connection is opened once and kept, so
there is nothing a resumed handshake would have saved.

Under TLS the SCRAM exchange is bound to the session by default:
`SCRAM-SHA-256-PLUS` with `tls-server-end-point`, which puts the hash of the
server's certificate inside the material the client proof covers. A man in the
middle holding a certificate the client accepts can otherwise relay the whole
exchange and keep the session; with binding, the hash it bound to is not the one
the real server sees, and the proof is refused. `channel_binding => require`
refuses to connect without it, whatever the server asks for instead.

## A refusal that arrives as a closed socket

A server that refuses the startup exchange writes why and then the backend
exits. On Windows a socket closed with anything still unread is reset rather
than shut down, and a reset discards what the far end had already received, so
the reason can be gone before it can be read: `connect/1` answers
`{error, {socket, closed}}` or `{error, {socket, econnreset}}` where the same
call on Linux answers `{error, {pgsql_error, #{code := <<"3D000">>}}}`. The
connection is refused either way, and the server's log has the reason. Nothing
on this side can recover a message the kernel threw away.

## Cleartext passwords

A server may ask for the password in the clear. minato answers only when the
transport is TLS, and refuses otherwise with `{error, cleartext_password_refused}`.
The password is the credential for every future connection too, so handing it to
whoever is on the wire is worse than failing to connect. `auth => [Method]`
narrows what is acceptable further, down to SCRAM alone.

An MD5 response is not the password, but it is the password's digest under a
four byte salt, which whoever is on the wire can crack offline, and a server
that asks for MD5 is how a client that would have used SCRAM is talked down to
it. Without TLS minato refuses MD5 with `{error, {auth_method_refused, md5}}`
unless `auth` lists `md5`, which is how a caller who knows the server only does
MD5, over a socket nobody else can read, says so.

## Cancelling

`cancel/1` opens a second connection and sends `CancelRequest` with the
`BackendKeyData` from this one, because that is the only way the protocol offers
to interrupt a running query: the connection running it is busy. Cancellation is
a request. The server may finish first, and a caller still has to read whatever
the query produced.

The password is not kept after the exchange that used it, so `cancel/1` works
without one, which is what `CancelRequest` documents: possession of the secret
the server issued is the whole of the authorisation.
""".

-export([
    connect/1,
    attempt/1,
    close/1,
    close/2,
    close_aside/1,
    close_aside/2,
    closer/1,
    overdue/1,
    cancel/1,
    cancel/2,
    give_away/2,
    send/2,
    next/1,
    next/2,
    decoding/2,
    decoding_opts/2,
    usable/1,
    activate/1,
    deactivate/1,
    handle_message/2,
    parameters/1,
    parameter/2,
    channel_binding/1,
    age/1,
    recall/2,
    remember/3,
    scrubbed/1,
    forget/2,
    claim/1,
    statements/1,
    transaction_status/1,
    backend_key/1,
    timeout/1,
    with_timeout/2,
    deadline/2,
    giving_up_after/2,
    origin/1,
    pooled/2
]).
-export([validate/1, in_the_clear/1, options/0, shaped/2]).

-define(DEFAULT_HOST, "localhost").
-define(DEFAULT_PORT, 5432).
-define(DEFAULT_CONNECT_TIMEOUT, 5000).
-define(MOST_PARAMETERS, 64).
-define(LONGEST_PARAMETER, 4096).
-define(DEFAULT_TIMEOUT, 15000).
-define(DEFAULT_TLS_DEPTH, 3).
-define(DEFAULT_STATEMENTS, 64).
-define(DEFAULT_CANCEL_TIMEOUT, 5000).
-define(OPTIONS, [
    host,
    port,
    user,
    password,
    database,
    parameters,
    ssl,
    ssl_options,
    channel_binding,
    auth,
    connect_timeout,
    timeout,
    socket_options,
    transport,
    prepared_statements,
    cancel_timeout,
    frame_opts
]).
-define(CHECKED, [
    host,
    channel_binding,
    ssl,
    auth,
    ssl_options,
    password,
    connect_timeout,
    timeout,
    cancel_timeout,
    frame_opts
]).
-define(CLOSE_DRAIN_CAP, 1000).
-define(CLOSER_LIFETIME, 5000).

-include_lib("kernel/include/logger.hrl").
-include_lib("public_key/include/public_key.hrl").

-record(conn, {
    transport :: transport(),
    socket :: socket(),
    plain :: plain_socket(),
    binding :: binary() | undefined,
    buffer = ~"" :: binary(),
    pending = [] :: [minato_protocol:backend()],
    parameters = #{} :: #{binary() => binary()},
    status = idle :: minato_protocol:transaction_status(),
    key :: key() | undefined,
    timeout :: timeout(),
    deadline = infinity :: integer() | infinity,
    opening = infinity :: integer() | infinity,
    cancelled = false :: boolean(),
    grace :: timeout(),
    frame_opts :: minato_protocol:frame_opts(),
    waiting :: minato_socket:waiting() | undefined,
    opened :: integer(),
    statements = #{} :: #{binary() => term()},
    prefix = ~"" :: binary(),
    prepared = 0 :: non_neg_integer(),
    limit :: non_neg_integer(),
    send_timeout = infinity :: timeout(),
    send_timeout_close = false :: boolean(),
    origin :: origin(),
    opts :: opts()
}).

-doc """
How to reach a server and who to be.

```erlang
#{host => inet:socket_address() | inet:hostname(),
  port => inet:port_number(),
  user := binary(),
  password => binary() | string() | fun(() -> binary() | string())
            | {env, string()} | {file, file:filename_all()},
  database => binary(),
  parameters => #{binary() => binary()},
  ssl => boolean(),
  ssl_options => [ssl:tls_client_option()],
  channel_binding => minato_auth:channel_binding(),
  auth => [method()],
  connect_timeout => timeout(),
  timeout => timeout(),
  socket_options => [gen_tcp:connect_option()],
  transport => inet | socket,
  prepared_statements => non_neg_integer(),
  cancel_timeout => timeout(),
  frame_opts => #{max_message_length => pos_integer()}}
```

`user` is the only one that has to be given. `database` defaults to `user`, as
PostgreSQL itself does.

`password` may be a fun, which is called once per connection attempt and never
stored. That is what a rotating credential needs: a password read at start up
and held in a pool's configuration for a month is a password that expires while
the pool holds it. Prefer a named function, `fun my_app:db_password/0`, to a
closure: it prints as its name, and it survives a reload of the module that
made it, where a closure from a module reloaded twice raises `badfun`. A
password given as a string, or returned as one by the fun, is converted to a
binary, and one that is not valid text raises
`{minato_conn, #{reason := not_text}}` without the password.

`password` may instead say where the password is: `{env, Name}` for an
environment variable, `{file, Path}` for a file, such as a mounted secret. That
is the form for `sys.config`, which cannot hold a fun and would otherwise hold
the password itself. It is read on every connection attempt, so a secret
rotated where it lives is picked up by the next connection, and a file's one
trailing newline, `\n` or `\r\n`, is not part of it. One that cannot be read,
or is empty, raises `{minato_conn, #{reason := {password_unavailable, Where}}}`,
with `Where` as `{env, Name}` or `{file, Path, Reason}`, naming where it looked
and never what it found; a pool or listener retries it as a failed connect. A
variable name is a string without `=`, a path has no null in it, and only a
regular file is read, through any link to it. Prefer the file: a variable is
inherited by every program the node starts.

`user`, `database` and everything in `parameters` go into the `StartupMessage`
as null terminated strings, so none of them may hold a null byte: `connect/1`
raises `{minato_conn, #{reason := null_byte_in_parameter}}` naming the parameter
before it opens a socket.

`parameters` are added to the `StartupMessage` and are how `application_name`
gets set. Two are sent unless they are given here: `client_encoding` is `UTF8`,
because the codecs decode text as UTF-8 and a server sending LATIN1 would put
mojibake in a binary rather than raise; and `DateStyle` is `ISO, MDY`, because
the text format for dates and timestamps is only unambiguous under ISO. Neither
affects the binary format.

`channel_binding` decides whether SCRAM is tied to the TLS session. It defaults
to `prefer` under `ssl => true` and `disable` without it, since there is nothing
to bind to on a plain socket. `require` connects through `SCRAM-SHA-256-PLUS`
or not at all: a server that asks for a cleartext or MD5 password, or for
nothing, or that offers SCRAM without `-PLUS`, is refused with
`{error, {channel_binding_required, Method}}` before anything is answered, and
so is any server on a connection without TLS, where there is nothing to bind
to. Those are the semantics of `channel_binding=require` in libpq.

`auth` is the list of methods the server may ask for. It defaults to all four
under `ssl => true` with the server's certificate checked, to `scram_sha_256`
and `none` under TLS with `verify_none` or a `verify_fun`, and to all but `md5`
without TLS, a Unix socket included.
It is what `require_auth` is in libpq, with `scram_sha_256` for
`scram-sha-256`, `md5` for `md5`, `cleartext` for `password` and `none` for
`none`. A method outside the list is refused with
`{error, {auth_method_refused, Method}}` before it is answered, so
`auth => [scram_sha_256]` is a connection that never sends a password or an MD5
digest of one, and never accepts a server that asks for nothing.

`transport` is `socket`, which is `m:minato_socket` over the socket NIFs, or
`inet`, the driver every BEAM program uses. `socket` is the default: it does
everything the driver does on every machine minato runs on, costs about a
quarter less per query and about half less per pooled one, and holds more
throughput at the same CPU once a pool is deep enough for per-operation cost to
show. `inet` is there for a machine or a workload that disagrees. See
`m:minato_socket`.

`prepared_statements` is how many statements this connection will keep parsed on
the server for `minato_query:cached/4`. It defaults to 64, and 0 turns caching
off. See `m:minato_query` for what fills it.

`timeout` is the per read timeout and applies for the life of the connection.
It is also how long the opening exchange may take as a whole, from the startup
message to `ReadyForQuery`, so that a server answering each read in time but
never finishing is given up on: `{error, {socket, timeout}}`.
`connect_timeout` covers the TCP connect, the answer to the TLS request and the
TLS handshake together, not each of them. Either can be `infinity`.

A write is bounded too. Unless `socket_options` says otherwise, `send_timeout`
is `timeout` and `send_timeout_close` is `true`, so a server that stops reading
costs one timeout and the connection, where it used to hold the caller for as
long as it liked. The bound is on a whole write, not on each part of it, so a
value of hundreds of megabytes over a slow link wants `{send_timeout, _}` set
to what that takes, or to `infinity`. A TLS session on the socket transport is
written by `m:ssl`, which takes no deadline of its own; there the socket under
the session is shut down when the time runs out, by `m:minato_overdue`, whether
or not the `minato` application is running, and the connection is closed
whatever `send_timeout_close` says, since a session cut off in the middle of a
record cannot be written to again. Windows does not end a write `m:ssl` has
started when the socket under it is shut down, so a TLS write on the socket
transport has no bound there, and a `close/1` behind one waits with it; with
`transport => inet` both have the driver's.

The server's `ParameterStatus` messages are kept for `parameters/1`, up to 64 of
them and 4096 bytes each; one beyond that is not kept. `cancel_timeout`
is how long a cancelled statement is given to come back before the connection is
given up on; see `deadline/2`. On Windows it also bounds how long closing a TLS
connection waits for the server to close first, to at most a second; see
`close/1`.
""".
-type opts() :: #{
    host => inet:socket_address() | inet:hostname(),
    port => inet:port_number(),
    user := binary(),
    password =>
        binary()
        | string()
        | fun(() -> binary() | string())
        | {env, string()}
        | {file, file:filename_all()},
    database => binary(),
    parameters => #{binary() => binary()},
    ssl => boolean(),
    ssl_options => [ssl:tls_client_option()],
    channel_binding => minato_auth:channel_binding(),
    auth => [method()],
    connect_timeout => timeout(),
    timeout => timeout(),
    socket_options => [gen_tcp:connect_option()],
    transport => inet | socket,
    prepared_statements => non_neg_integer(),
    cancel_timeout => timeout(),
    frame_opts => #{max_message_length => pos_integer()}
}.

-doc """
An authentication method the server may ask for.

`none` is a server that asks for nothing, which is `trust` in `pg_hba.conf`.
""".
-type method() :: scram_sha_256 | md5 | cleartext | none.

-doc "An open connection. Owned by the process that called `connect/1`.".
-opaque conn() :: #conn{}.

-doc "Where a connection goes: what it was asked to reach, and the pool holding it.".
-type origin() :: #{
    host := inet:socket_address() | inet:hostname(),
    port := inet:port_number(),
    database := binary(),
    pool => atom()
}.

-doc "What `CancelRequest` needs: the process id and secret the server issued.".
-type key() :: {Pid :: integer(), Secret :: integer()}.

-doc "What went wrong. `pgsql_error` is the server refusing, everything else is local.".
-type error() ::
    {pgsql_error, minato_protocol:fields()}
    | {socket, term()}
    | {tls, term()}
    | tls_refused
    | cleartext_password_refused
    | {auth_method_refused, method()}
    | {channel_binding_required, method()}.

-doc "The map carried by an `error({minato_conn, Report})` exception.".
-type report() :: #{message := term(), reason := term(), data := term()}.

-export_type([conn/0, opts/0, method/0, key/0, error/0, report/0, origin/0]).

-type transport() :: plain() | ssl.
-type plain() :: gen_tcp | minato_socket.
-type socket() :: gen_tcp:socket() | ssl:sslsocket() | minato_socket:socket().
-type plain_socket() :: {gen_tcp, gen_tcp:socket()} | {minato_socket, minato_socket:socket()}.
-type os() :: {atom(), atom()}.

-doc """
Open a connection and complete the opening exchange.

Answers once the server has sent `ReadyForQuery`, so a connection that is
returned is one that can be used, not merely one that is open.

Raises `error({minato_auth, _})` for a server that asks for something it cannot
be answered with, and `error({minato_scram, _})` for a server that fails to
prove itself. The socket is closed before either is re-raised.

```erlang
{ok, Conn} = minato_conn:connect(#{user => ~"minato", password => ~"minato",
                                   database => ~"minato_test"}).
```
""".
-spec connect(opts()) -> {ok, conn()} | {error, error()}.
connect(#{user := _} = Opts) ->
    minato_telemetry:span(
        [minato, connect],
        #{
            host => maps:get(host, Opts, ?DEFAULT_HOST),
            port => maps:get(port, Opts, ?DEFAULT_PORT),
            database => maps:get(database, Opts, maps:get(user, Opts)),
            user => maps:get(user, Opts),
            ssl => maps:get(ssl, Opts, false)
        },
        fun() ->
            ok = known(validate(Opts)),
            connected(opening(minato_secret:connection(Opts)))
        end
    ).

%% For the pool and the listener, which retry what fails here: a raise comes
%% back as a reason, without the stacktrace, whose frames can hold the options.
-doc false.
-spec attempt(opts()) -> {ok, conn()} | {error, term()}.
attempt(Opts) ->
    try
        connect(Opts)
    catch
        error:{Module, #{reason := Reason}} when
            Module =:= minato_conn; Module =:= minato_auth; Module =:= minato_scram
        ->
            {error, {Module, Reason}};
        Class:Reason when is_atom(Reason) ->
            {error, {connect_raised, Class, Reason}};
        Class:_Reason ->
            {error, {connect_raised, Class}}
    end.

-spec connected({ok, conn()} | {error, error()}) ->
    {{ok, conn()} | {error, error()}, minato_telemetry:metadata()}.
connected({ok, Conn}) ->
    {{ok, Conn}, #{outcome => ok}};
connected({error, Reason}) ->
    {{error, Reason}, #{outcome => error, reason => minato_telemetry:reason(Reason)}}.

-spec opening(opts()) -> {ok, conn()} | {error, error()}.
opening(Opts) ->
    ok = terminator_free(startup_parameters(maps:get(user, Opts), Opts)),
    Host = maps:get(host, Opts, ?DEFAULT_HOST),
    Port = maps:get(port, Opts, ?DEFAULT_PORT),
    Timeout = maps:get(connect_timeout, Opts, ?DEFAULT_CONNECT_TIMEOUT),
    Deadline = within(Timeout),
    case reach(transport(Opts), Host, Port, socket_options(Opts), Timeout) of
        {ok, Plain} -> secure(Plain, Host, Deadline, Opts);
        {error, Reason} -> {error, {socket, Reason}}
    end.

-doc false.
-spec options() -> [atom()].
options() ->
    ?OPTIONS.

-doc false.
%% Whether a value is one this key takes, asked by `minato_secret` to decide what
%% a child spec can show: a known key with a value of the wrong shape is one the
%% pool is about to be refused over, and may be a secret put in the wrong place.
-spec shaped(term(), term()) -> boolean().
shaped(Key, Value) when is_atom(Key) ->
    lists:member(Key, ?OPTIONS) andalso
        (not lists:member(Key, ?CHECKED) orelse valid(Key, Value, #{}));
shaped(_Key, _Value) ->
    false.

-doc """
Whether every option is one minato has, and those that decide how a connection
is secured say something it knows.

A key that is not in `t:opts/0` is refused, whatever its value: `sslmode`,
`tls`, or `channel_binding` misspelt would otherwise be skipped, and the
connection opened with the default the caller meant to change. `ssl_options`
are refused without `ssl => true`, because options for a TLS session nobody
asked for are a session the caller believes it has.

`host` is a name as a string or an atom, an address as a tuple, or
`{local, Path}`, and not a binary; `channel_binding` is `prefer`, `require` or
`disable`; `ssl` is a boolean;
`auth` is a list of at least one of `scram_sha_256`, `md5`, `cleartext` and
`none`; `password` is a binary, a string, a fun that answers one,
`{env, Name}` with `Name` a string, or `{file, Path}` with `Path` a string or a
binary;
`ssl_options` is a list of options, in which `verify` is `verify_peer` or
`verify_none`, the handshake is not paused with `{handshake, hello}`, and no
session is kept for another connection or resumed from one: `reuse_sessions`
is `false`, `session_tickets` is `disabled`, there is no `reuse_session`
or `use_ticket`, a `key` or `cert`, given alone or in `certs_keys`, is one
`m:ssl` can use: a certificate that decodes, and a key that decodes or names an
algorithm `m:ssl` signs with, and there is no `receiver_spawn_opts` or
`sender_spawn_opts`; `connect_timeout`, `timeout` and `cancel_timeout` are
each a number of milliseconds, an integer that is not negative, or `infinity`;
and `frame_opts` is a map whose only key is `max_message_length`, an integer of
at least 4. The decoder framing uses is set per statement by `m:minato_query`,
so a connection does not take one.

Anything else answers `{error, {invalid_option, Key}}` for the first key that
is wrong, a key that is not an option before a value that is not one, without
the value. A value minato did not know used to be
read as the default, which is the weaker one: `channel_binding => required`, or
`~"require"` out of a configuration file, was `prefer`. A time that was not
one, `~"5000"` out of the environment, was found by the first statement that
ran out of it, as a `badarith`.

A key that is not an option and is not an atom either is not repeated in the
reason: `{error, {invalid_option, not_an_atom}}`. A map read from a file of
secrets the wrong way round has them as its keys, and the reason goes into an
exception, a telemetry event and whatever logs why a pool did not start.

`connect/1` raises `error({minato_conn, #{message := options, reason :=
{invalid_option, Key}}})` before it opens a socket, and a pool or a listener
does not start: `{error, {invalid_option, Key}}`.
""".
-spec validate(opts()) -> ok | {error, {invalid_option, atom()}}.
validate(Opts) ->
    case lists:sort(maps:keys(Opts)) -- ?OPTIONS of
        [] -> validate(?CHECKED, Opts);
        [Key | _Others] when is_atom(Key) -> {error, {invalid_option, Key}};
        [_NotAnAtom | _Others] -> {error, {invalid_option, not_an_atom}}
    end.

-spec validate([atom()], opts()) -> ok | {error, {invalid_option, atom()}}.
validate([Key | Rest], Opts) ->
    case Opts of
        #{Key := Value} ->
            case valid(Key, Value, Opts) of
                true -> validate(Rest, Opts);
                false -> {error, {invalid_option, Key}}
            end;
        #{} ->
            validate(Rest, Opts)
    end;
validate([], _Opts) ->
    ok.

-spec valid(atom(), term(), #{atom() => term()}) -> boolean().
valid(host, {local, Path}, _Opts) ->
    is_binary(Path) orelse is_list(Path);
valid(host, Address, _Opts) when is_tuple(Address) ->
    inet:is_ip_address(Address);
valid(host, Name, _Opts) when is_list(Name) ->
    hostname(Name);
valid(host, Name, _Opts) ->
    is_atom(Name);
valid(channel_binding, Binding, _Opts) ->
    Binding =:= prefer orelse Binding =:= require orelse Binding =:= disable;
valid(ssl, Wanted, _Opts) ->
    is_boolean(Wanted);
valid(auth, [_ | _] = Methods, _Opts) ->
    methods(Methods);
valid(auth, _NotMethods, _Opts) ->
    false;
valid(ssl_options, Options, Opts) ->
    maps:get(ssl, Opts, false) =:= true andalso tls_shaped(minato_secret:revealed(Options));
valid(password, Sealed, _Opts) ->
    Password = minato_secret:inner(Sealed),
    case minato_secret:reference(Password) of
        not_a_reference ->
            is_binary(Password) orelse is_function(Password, 0) orelse
                minato_secret:text(Password);
        Readable ->
            Readable
    end;
valid(Time, Timeout, _Opts) when
    Time =:= connect_timeout; Time =:= timeout; Time =:= cancel_timeout
->
    Timeout =:= infinity orelse (is_integer(Timeout) andalso Timeout >= 0);
valid(frame_opts, Frame, _Opts) when map_size(Frame) =:= 0 ->
    true;
valid(frame_opts, #{max_message_length := Max} = Frame, _Opts) when map_size(Frame) =:= 1 ->
    is_integer(Max) andalso Max >= 4;
valid(frame_opts, _Other, _Opts) ->
    false.

%% No hostname has an `@` or a `/` in it, and a connection URL put where the host
%% goes has both, with the password between them. A host is logged and kept
%% readable, so one like that is refused, and sealed until it is.
-spec hostname(term()) -> boolean().
hostname([Char | _Rest]) when Char =:= $@; Char =:= $/ -> false;
hostname([Char | Rest]) when is_integer(Char) -> hostname(Rest);
hostname([]) -> true;
hostname(_NotText) -> false.

-spec methods(term()) -> boolean().
methods([Method | Rest]) -> lists:member(Method, all_methods()) andalso methods(Rest);
methods([]) -> true;
methods(_Improper) -> false.

%% A handshake paused at the server's hello answers with a session that has
%% verified nothing yet, and nothing here would go on to finish it. A session
%% that is resumed, by its id or from a ticket, is one whose certificate was
%% looked at by whichever connection opened it and not by this one.
-spec tls_shaped(term()) -> boolean().
tls_shaped([{handshake, hello} | _Rest]) ->
    false;
tls_shaped([{verify, Verify} | Rest]) ->
    (Verify =:= verify_peer orelse Verify =:= verify_none) andalso tls_shaped(Rest);
tls_shaped([{reuse_sessions, Reuse} | Rest]) ->
    Reuse =:= false andalso tls_shaped(Rest);
tls_shaped([{session_tickets, Tickets} | Rest]) ->
    Tickets =:= disabled andalso tls_shaped(Rest);
tls_shaped([{Resumes, _Session} | _Rest]) when Resumes =:= reuse_session; Resumes =:= use_ticket ->
    false;
tls_shaped([{key, Key} | Rest]) ->
    usable_key(Key) andalso tls_shaped(Rest);
tls_shaped([{cert, Cert} | Rest]) ->
    decodes_certs(Cert) andalso tls_shaped(Rest);
tls_shaped([{certs_keys, Pairs} | Rest]) ->
    usable_pairs(Pairs) andalso tls_shaped(Rest);
tls_shaped([{Spawn, _Opts} | _Rest]) when
    Spawn =:= receiver_spawn_opts; Spawn =:= sender_spawn_opts
->
    false;
tls_shaped([{Name, _Value} | Rest]) when is_atom(Name) ->
    tls_shaped(Rest);
tls_shaped([Name | Rest]) when is_atom(Name) ->
    tls_shaped(Rest);
tls_shaped([]) ->
    true;
tls_shaped(_NotOptions) ->
    false.

%% `m:ssl` decodes a key or a certificate only once the connection has started,
%% and one it cannot use crashes the process doing it, with the key in the crash
%% report. One that is not even the right shape comes back in the error. Either
%% way the bytes of a private key reach a log, once per reconnect, so a key `m:ssl`
%% could not sign with is refused here, by name and without its value, before it
%% is handed over.
%%
%% Decoding is not enough. A PKCS #8 key of an algorithm `m:public_key` has no
%% record for, x25519 or x448, decodes to the envelope it came in; an engine key
%% is used for RSA, ECDSA and DSA only; and a `sign_fun` key has to name one of
%% the groups `m:ssl` sorts keys into. Those lists are `m:ssl`'s, so an algorithm
%% it adds is refused here until it is added below, which is the safe way round.
-spec usable_key(term()) -> boolean().
usable_key({Type, Der}) when
    is_binary(Der),
    (Type =:= 'RSAPrivateKey' orelse Type =:= 'DSAPrivateKey' orelse
        Type =:= 'ECPrivateKey' orelse Type =:= 'PrivateKeyInfo')
->
    try public_key:der_decode(Type, Der) of
        Envelope when is_tuple(Envelope), element(1, Envelope) =:= 'PrivateKeyInfo' -> false;
        _Key -> true
    catch
        _Class:_Reason -> false
    end;
usable_key(#{algorithm := Algorithm, engine := _Engine, key_id := _Id}) ->
    Algorithm =:= rsa orelse Algorithm =:= ecdsa orelse Algorithm =:= dss;
usable_key(#{algorithm := Algorithm, sign_fun := Sign}) when is_function(Sign) ->
    lists:member(Algorithm, [eddsa, ecdsa, rsa_pss_pss, rsa, mldsa, slhdsa, dsa]);
usable_key(_NotAKey) ->
    false.

-spec decodes_certs(term()) -> boolean().
decodes_certs(Der) when is_binary(Der) ->
    decodes_cert(Der);
decodes_certs([_ | _] = Ders) ->
    each_decodes(Ders);
decodes_certs(_NotCerts) ->
    false.

-spec each_decodes(term()) -> boolean().
each_decodes([Der | Rest]) -> decodes_cert(Der) andalso each_decodes(Rest);
each_decodes([]) -> true;
each_decodes(_Improper) -> false.

-spec decodes_cert(term()) -> boolean().
decodes_cert(Der) when is_binary(Der) ->
    try public_key:pkix_decode_cert(Der, otp) of
        _Cert -> true
    catch
        _Class:_Reason -> false
    end;
decodes_cert(_NotDer) ->
    false.

-spec usable_pairs(term()) -> boolean().
usable_pairs([#{} = Pair | Rest]) -> usable_pair(Pair) andalso usable_pairs(Rest);
usable_pairs([]) -> true;
usable_pairs(_NotPairs) -> false.

-spec usable_pair(#{term() => term()}) -> boolean().
usable_pair(#{key := Key} = Pair) ->
    usable_key(Key) andalso usable_pair(maps:remove(key, Pair));
usable_pair(#{cert := Cert} = Pair) ->
    decodes_certs(Cert) andalso usable_pair(maps:remove(cert, Pair));
usable_pair(#{}) ->
    true.

-doc false.
%% Whether these options send everything unencrypted to another machine without
%% anybody having said so: `ssl` left out, and a host that is not this one. A
%% name is not resolved to find out, so only `localhost` is known to be here.
-spec in_the_clear(opts()) -> {true, inet:socket_address() | inet:hostname()} | false.
in_the_clear(#{ssl := _Said}) ->
    false;
in_the_clear(Opts) ->
    Host = maps:get(host, Opts, ?DEFAULT_HOST),
    case here(Host) of
        true -> false;
        false -> {true, Host}
    end.

-spec here(inet:socket_address() | inet:hostname()) -> boolean().
here({local, _Path}) ->
    true;
here({127, _, _, _}) ->
    true;
here({0, 0, 0, 0, 0, 0, 0, 1}) ->
    true;
here(Address) when is_tuple(Address) ->
    false;
here(loopback) ->
    true;
here(Name) when is_atom(Name) ->
    here(atom_to_list(Name));
here("localhost") ->
    true;
here(Name) when is_list(Name) ->
    case inet:parse_address(Name) of
        {ok, Address} -> here(Address);
        {error, _NotAnAddress} -> false
    end;
here(_NotAHost) ->
    false.

-spec known(ok | {error, {invalid_option, atom()}}) -> ok.
known(ok) -> ok;
known({error, {invalid_option, Key} = Reason}) -> bad(options, Reason, Key).

-spec reach(
    plain(),
    inet:socket_address() | inet:hostname(),
    inet:port_number(),
    [gen_tcp:connect_option()],
    timeout()
) -> {ok, plain_socket()} | {error, term()}.
reach(gen_tcp, Host, Port, Options, Timeout) ->
    case gen_tcp:connect(Host, Port, Options, Timeout) of
        {ok, Socket} -> {ok, {gen_tcp, Socket}};
        {error, Reason} -> {error, Reason}
    end;
reach(minato_socket, Host, Port, Options, Timeout) ->
    case minato_socket:connect(Host, Port, Options, Timeout) of
        {ok, Socket} -> {ok, {minato_socket, Socket}};
        {error, Reason} -> {error, Reason}
    end.

%% A timeout given to each step is a timeout a server can spend once per step.
%% These turn one into a point in time that every step is measured against.
-spec within(timeout()) -> integer() | infinity.
within(infinity) -> infinity;
within(Timeout) -> erlang:monotonic_time(millisecond) + Timeout.

-spec left(integer() | infinity) -> timeout().
left(infinity) -> infinity;
left(Deadline) -> remaining(Deadline - erlang:monotonic_time(millisecond), infinity).

-spec transport(opts()) -> plain().
transport(#{transport := inet}) -> gen_tcp;
transport(_Opts) -> minato_socket.

-doc """
Close a connection.

`Terminate` is sent first so the server tears the backend down rather than
discovering a closed socket, and a failure to send it is not reported: the
socket is being closed either way. The send waits no longer than
`send_timeout` and never more than a second, whatever `send_timeout` is, so a
server that has stopped reading does not hold a close up. A close answers `ok`
and does not raise, whatever state the socket or the TLS session is in.

With `transport => inet` the bound on a write is the driver's, and a driver
still holding bytes the server has not taken is not written to at all: the
socket is closed and what it held is dropped. A TLS session on that transport
then says its own goodbye through `m:ssl`, which gives up on a server that is
not reading after its own timeouts, about ten seconds.

On Windows a TLS session waits for the server's own close before it is closed,
for no longer than `cancel_timeout` and never more than a second. `m:ssl` keeps a
read outstanding on a socket from `m:socket`, and there a `socket:close/1` that
races the server's close against that read can wait forever for the read to be
given back, which leaves the caller of `ssl:close/1` waiting with it (#58). Once
the server has closed, the read has finished and there is nothing left to race.
A server busy with a statement reads `Terminate` only when the statement ends, so
the second is what closing a busy TLS connection costs there. Everywhere else the
session is closed at once.
""".
-spec close(conn()) -> ok.
close(Conn) ->
    close(Conn, os:type()).

-doc false.
-spec close(conn(), os()) -> ok.
close(#conn{transport = Transport, socket = Socket, grace = Grace} = Conn, Os) ->
    ok = farewell(Conn),
    shut(Transport, Socket, Grace, Os).

%% `Terminate` is a courtesy: the server finds out from a closed socket as
%% well. It gets one write with the bound of a close on it, and whatever
%% becomes of that write the close goes on.
-spec farewell(conn()) -> ok.
farewell(#conn{send_timeout = Timeout} = Conn) ->
    Bound = shorter(Timeout, ?CLOSE_DRAIN_CAP),
    try hurried(Conn, Bound) of
        clear ->
            _ = terminated(Conn#conn{send_timeout = Bound, send_timeout_close = false}),
            ok;
        behind ->
            ok
    catch
        _Class:_Reason -> ok
    end.

-spec shorter(timeout(), non_neg_integer()) -> non_neg_integer().
shorter(infinity, Cap) -> Cap;
shorter(Timeout, Cap) -> min(Timeout, Cap).

%% Where a driver holds the bound on a write, the driver is told the new one.
%% A driver still holding bytes it could not send has a peer that is not
%% reading: a write would wait behind them for as long as the peer cared to,
%% and `Terminate` after half a message is not `Terminate` to the server
%% either. So nothing is written, and what is held is dropped with the socket
%% instead of being waited on.
-spec hurried(conn(), non_neg_integer()) -> clear | behind.
hurried(#conn{transport = gen_tcp, plain = {gen_tcp, Socket}}, Bound) ->
    case inet:getstat(Socket, [send_pend]) of
        {ok, [{send_pend, 0}]} ->
            _ = inet:setopts(Socket, [{send_timeout, Bound}]),
            clear;
        _Held ->
            _ = inet:setopts(Socket, [{linger, {true, 0}}]),
            behind
    end;
hurried(#conn{transport = ssl, plain = {gen_tcp, _Port}, socket = Socket}, Bound) ->
    case ssl:getstat(Socket, [send_pend]) of
        {ok, [{send_pend, 0}]} ->
            _ = ssl:setopts(Socket, [{send_timeout, Bound}]),
            clear;
        _Held ->
            _ = ssl:setopts(Socket, [{linger, {true, 0}}]),
            behind
    end;
hurried(_Conn, _Bound) ->
    clear.

%% For a process that cannot afford the drain `close/1` waits for on Windows,
%% such as a pool: the close goes to a process of its own, which is killed if
%% even that does not end.
-doc false.
-spec close_aside(conn()) -> ok.
close_aside(Conn) ->
    close_aside(Conn, os:type()).

-doc false.
-spec close_aside(conn(), os()) -> ok.
close_aside(#conn{transport = ssl, socket = Socket, grace = Grace} = Conn, {win32, _Name} = Os) ->
    Closer = proc_lib:spawn(?MODULE, closer, [Os]),
    case give_away(Conn, Closer) of
        ok ->
            Closer ! {?MODULE, close, Socket, Grace},
            ok;
        {error, _Reason} ->
            exit(Closer, kill),
            close(Conn, Os)
    end;
close_aside(Conn, Os) ->
    close(Conn, Os).

%% Only the socket is sent, so no copy of the credentials in the connection
%% lands in the closer's heap.
-doc false.
-spec closer(os()) -> ok.
closer(Os) ->
    {ok, _Timer} = timer:apply_after(?CLOSER_LIFETIME, ?MODULE, overdue, [self()]),
    receive
        {?MODULE, close, Socket, Grace} ->
            _ = session_write(Socket, minato_protocol:encode(terminate)),
            shut(ssl, Socket, Grace, Os)
    end.

%% Killing the closer frees it, but not an ssl process stuck in socket:close/1,
%% so an overdue close is logged rather than lost.
-doc false.
-spec overdue(pid()) -> ok.
overdue(Closer) ->
    case is_process_alive(Closer) of
        true ->
            ?LOG_WARNING(#{what => tls_close_overdue, closer => Closer}),
            exit(Closer, kill),
            ok;
        false ->
            ok
    end.

%% A socket that is already closed, and a TLS session whose processes are
%% already gone, are closed as far as a caller is concerned.
-spec shut(transport(), socket(), timeout(), os()) -> ok.
shut(Transport, Socket, Grace, Os) ->
    try
        released(Transport, Socket, Grace, Os)
    catch
        _Class:_Reason -> ok
    end.

-spec released(transport(), socket(), timeout(), os()) -> ok.
released(ssl, Socket, Grace, {win32, _Name}) ->
    _ = ssl:setopts(Socket, [{active, false}]),
    ok = drained(Socket, erlang:monotonic_time(millisecond) + drain_cap(Grace)),
    _ = ssl:close(Socket),
    ok;
released(Transport, Socket, _Grace, _Os) ->
    _ = Transport:close(Socket),
    ok.

-spec drain_cap(timeout()) -> non_neg_integer().
drain_cap(infinity) -> ?CLOSE_DRAIN_CAP;
drain_cap(Grace) -> min(Grace, ?CLOSE_DRAIN_CAP).

-spec drained(ssl:sslsocket(), integer()) -> ok.
drained(Socket, Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 -> ok;
        Left -> drained(Socket, Deadline, ssl:recv(Socket, 0, Left))
    end.

-spec drained(ssl:sslsocket(), integer(), {ok, term()} | {error, term()}) -> ok.
drained(Socket, Deadline, {ok, _Unread}) -> drained(Socket, Deadline);
drained(_Socket, _Deadline, {error, _Closed_or_timeout}) -> ok.

-spec terminated(conn()) -> ok | {error, error()}.
terminated(Conn) ->
    written(Conn, minato_protocol:encode(terminate)).

-doc """
Ask the server to cancel whatever this connection is running.

Opens a second connection to the same server, sends `CancelRequest` and closes
it. No answer is defined by the protocol: the server either cancels the query or
does not, and this connection finds out by reading what its query returned.
""".
-spec cancel(conn()) -> ok | {error, error()}.
cancel(Conn) ->
    cancel(Conn, os:type()).

-doc false.
-spec cancel(conn(), os()) -> ok | {error, error()}.
cancel(#conn{key = undefined}, _Os) ->
    {error, {socket, no_backend_key}};
cancel(#conn{key = Key, grace = Grace, opts = Opts}, Os) ->
    Host = maps:get(host, Opts, ?DEFAULT_HOST),
    Port = maps:get(port, Opts, ?DEFAULT_PORT),
    Timeout = maps:get(connect_timeout, Opts, ?DEFAULT_CONNECT_TIMEOUT),
    case reach(transport(Opts), Host, Port, socket_options(Opts), Timeout) of
        {ok, Plain} -> requested(Plain, Host, Key, {Timeout, Grace, Os}, Opts);
        {error, Reason} -> {error, {socket, Reason}}
    end.

-doc """
Write one frontend message, or a list of them in order.

A list is written as a single send, which is what the extended query protocol
wants: `Parse`, `Bind`, `Execute` and `Sync` in one write is one round trip
rather than four.

A message too long for the protocol's length field raises
`error({minato_protocol, _})` before any of the list is written; see
`m:minato_protocol_frontend`.

A pooled connection used this way has to have every answer read before it goes
back with `minato_pool:checkin/2`. One with answers still unread is closed by
the next checkout, so discard it with `minato_pool:discard/2` instead.
""".
-spec send(conn(), minato_protocol:frontend() | [minato_protocol:frontend()]) ->
    ok | {error, error()}.
send(#conn{} = Conn, Messages) when is_list(Messages) ->
    written(Conn, [minato_protocol:encode(Message) || Message <- Messages]);
send(#conn{} = Conn, Message) ->
    written(Conn, minato_protocol:encode(Message)).

%% `send_timeout` is the driver's own option and the driver applies it itself.
%% The socket transport has no driver underneath to hold it, so the deadline is
%% passed to the send instead. A write that times out has left the server half a
%% message, so `send_timeout_close` is honoured here as well: the connection is
%% not usable again either way, and a caller that asked for it to be closed
%% should not have to notice that for itself. It is closed without a
%% `Terminate`, which would be one more write to a peer that is not reading.
-spec written(conn(), iodata()) -> ok | {error, error()}.
written(#conn{transport = minato_socket, send_timeout = Timeout} = Conn, Bytes) ->
    timed(Conn, minato_socket:send(handle(Conn), Bytes, Timeout));
written(
    #conn{transport = ssl, plain = {minato_socket, Under}, send_timeout = Timeout} = Conn, Bytes
) when
    is_integer(Timeout)
->
    Timer = minato_overdue:watch(Under, Timeout),
    watched(Conn, Timer, session_write(Conn#conn.socket, Bytes));
written(#conn{transport = Transport, socket = Socket}, Bytes) ->
    write(Transport, Socket, Bytes).

%% `ssl:send/2` has no deadline and no driver under it here to have one, so the
%% write is timed from outside: see `m:minato_overdue`. A write that came back
%% in time costs a timer started and cancelled, with no message sent.
-spec watched(conn(), minato_overdue:watch(), ok | {error, error()}) -> ok | {error, error()}.
watched(_Conn, Timer, ok) ->
    minato_overdue:finished(Timer);
watched(Conn, Timer, {error, Reason}) ->
    case minato_overdue:ran_out(Timer) of
        true -> timed(Conn#conn{send_timeout_close = true}, {error, timeout});
        false -> {error, Reason}
    end.

%% A session whose socket is shut down under a write can end the write by
%% exiting the process the caller is waiting on, which `m:ssl` passes on for
%% the reasons it does not expect.
-spec session_write(socket(), iodata()) -> ok | {error, error()}.
session_write(Socket, Bytes) ->
    try
        write(ssl, Socket, Bytes)
    catch
        _Class:_Ended -> {error, {socket, closed}}
    end.

-spec timed(conn(), ok | {error, term()}) -> ok | {error, error()}.
timed(_Conn, ok) ->
    ok;
timed(#conn{send_timeout_close = true} = Conn, {error, timeout}) ->
    #conn{transport = Transport, socket = Socket, grace = Grace} = Conn,
    ok = shut(Transport, Socket, Grace, os:type()),
    {error, {socket, timeout}};
timed(_Conn, {error, Reason}) ->
    {error, {socket, Reason}}.

-doc """
Hand the socket to another process.

The connection term is data and can be sent anywhere; the socket underneath it
cannot. It belongs to one process, and a process that is handed a connection
without being handed the socket gets `{error, {socket, einval}}` on its first
read. A pool checking a connection out has to call this, and so does the
borrower checking it back in.
""".
-spec give_away(conn(), pid()) -> ok | {error, error()}.
give_away(#conn{transport = Transport, socket = Socket}, Pid) ->
    case Transport:controlling_process(Socket, Pid) of
        ok -> ok;
        {error, Reason} -> {error, {socket, Reason}}
    end.

-doc "`next/2` with the connection's own timeout.".
-spec next(conn()) -> {ok, minato_protocol:backend(), conn()} | {error, error()}.
next(#conn{timeout = Timeout} = Conn) ->
    next(Conn, Timeout).

-doc """
Read the next message the server sent.

Reads from the socket only when no already decoded message is waiting, so a
result set of five thousand rows costs as many reads as the network chose to
split it into rather than one per row.

`ParameterStatus` is not handled here even though the server may send it at any
time. It is a message like any other and the layer above decides what to do with
it, because a connection that quietly swallowed `SET TIME ZONE` taking effect
would be hiding the one thing the message exists to announce.

An `ErrorResponse` read this way is `{error_response, Fields}` with every field
the server sent, values and all. `m:minato_query` narrows it before a caller
sees it; a caller reading the protocol itself is holding the raw message.

A pooled connection read this way goes back with `minato_pool:checkin/2` only
once its last `ReadyForQuery` has been read, and is otherwise discarded with
`minato_pool:discard/2`.

With a decoder set by `decoding/2` or `decoding_opts/2`, a value that will not
decode raises `error({minato_codec, _})` from here. The rest of that
statement's answer is read first, undecoded, up to its `ReadyForQuery`, so the
connection the caller passed in is ready for the next statement when the raise
arrives. One that could not be read that far is closed.
""".
-spec next(conn(), timeout()) -> {ok, minato_protocol:backend(), conn()} | {error, error()}.
next(#conn{pending = [Message | Rest]} = Conn, _Timeout) ->
    {ok, Message, noted(Message, Conn#conn{pending = Rest})};
next(#conn{buffer = Buffer, frame_opts = FrameOpts} = Conn, Timeout) ->
    try minato_protocol:frame(Buffer, FrameOpts) of
        {[], _Rest} ->
            case budget(Conn, Timeout) of
                overdue -> expired(Conn, Timeout);
                Budget -> read(Conn, Budget, Timeout)
            end;
        {[Message | Rest], Remainder} ->
            Read = Conn#conn{buffer = Remainder, pending = Rest},
            {ok, Message, noted(Message, Read)}
    catch
        error:{minato_codec, _Report} = Reason:Stacktrace ->
            ok = skipped(decoding_opts(Conn, undefined), Timeout),
            reraise(error, Reason, Stacktrace)
    end.

-spec read(conn(), timeout(), timeout()) ->
    {ok, minato_protocol:backend(), conn()} | {error, error()}.
read(Conn, Budget, Timeout) ->
    case fill(Conn, Budget) of
        {ok, Filled} -> next(Filled, Timeout);
        {error, {socket, timeout}} -> expired(Conn, Timeout);
        {error, Reason} -> {error, Reason}
    end.

%% A decoder is only ever set for a statement whose answer ends in
%% ReadyForQuery, so there is always one to read to. The bytes that would not
%% decode are still in the buffer, and are framed again here as plain rows.
-spec skipped(conn(), timeout()) -> ok.
skipped(Conn, Timeout) ->
    case next(Conn, Timeout) of
        {ok, {ready_for_query, _Status}, _Ready} -> ok;
        {ok, _Message, Read} -> skipped(Read, Timeout);
        {error, _Reason} -> close(Conn)
    end.

-doc """
Decode data rows as they are framed, with `Decoder`, or stop doing so.

A result set arrives as a run of `DataRow` messages, and framing them into a
list only for the layer above to walk that list again costs an allocation and a
traversal per row. With a decoder set, a contiguous run comes back as one
`{rows, Rows}` message with the rows already decoded.

The decoder belongs to one statement's result, so it must be cleared before the
connection is used for anything else. A decoder left behind would be applied to
the next statement's rows, which is wrong data rather than an error.
""".
-spec decoding(conn(), minato_protocol:decoder() | undefined) -> conn().
decoding(#conn{frame_opts = Opts} = Conn, undefined) ->
    Conn#conn{frame_opts = maps:remove(decoder, Opts)};
decoding(#conn{frame_opts = Opts} = Conn, Decoder) ->
    Conn#conn{frame_opts = Opts#{decoder => Decoder}}.

-doc """
Build a decoder from each `RowDescription` that arrives, with `Opts`, or stop.

`decoding/2` is for a statement whose columns are known before its rows are
read. A simple query is not that: it may carry several statements, each
describing its own columns partway through the stream. Setting a decoder from
the layer above cannot work there, because the rows of the next statement may
already have been framed by the time that layer sees the description. Framing
therefore rebuilds the decoder itself as it passes each one, and drops it at
the `CommandComplete` that ends the statement.

`Opts` is checked with `minato_protocol:checked_opts/1`, and one it cannot
read raises
`error({minato_conn, #{message := options, reason := {invalid_option, Key}}})`.
Call this before sending the statement: raised after the send, it leaves the
answer unread on the connection.
""".
-spec decoding_opts(conn(), minato_protocol:opts() | undefined) -> conn().
decoding_opts(#conn{frame_opts = Opts} = Conn, undefined) ->
    Conn#conn{frame_opts = maps:remove(decode_opts, maps:remove(decoder, Opts))};
decoding_opts(#conn{frame_opts = Opts} = Conn, DecodeOpts) ->
    case minato_protocol:checked_opts(DecodeOpts) of
        {ok, Checked} -> Conn#conn{frame_opts = Opts#{decode_opts => Checked}};
        {error, {invalid_option, Key} = Reason} -> bad(options, Reason, Key)
    end.

-doc """
Whether this connection is still worth handing to a caller.

A pooled connection can die while nobody is holding it: the server restarts,
an administrator ends the backend, a failover moves the database. Nothing tells
the pool, so without asking it lends a connection that is already gone and the
caller gets a socket error for a statement that never reached a server.

Asking costs one non-blocking read, or on Windows a count of the bytes waiting
(see `minato_socket:quiet/1`). A connection under `activate/1` answers
`false` without the socket being asked. No bytes waiting means the connection is
idle and healthy, which is the answer for a pooled connection. A closed socket
is the case this exists for. Bytes waiting, on the socket or already read into
the connection, mean the server said something nobody read, so the session is
not in the state a caller would assume, and it is cheaper to open a new
connection than to work out what it said.
""".
-spec usable(conn()) -> boolean().
usable(#conn{waiting = Waiting}) when Waiting =/= undefined ->
    false;
usable(#conn{buffer = ~"", pending = [], transport = minato_socket} = Conn) ->
    minato_socket:quiet(handle(Conn));
usable(#conn{buffer = ~"", pending = [], transport = Transport, socket = Socket}) ->
    case Transport:recv(Socket, 0, 0) of
        {error, timeout} -> true;
        _Closed_or_unread -> false
    end;
usable(#conn{}) ->
    false.

-spec noted(minato_protocol:backend(), conn()) -> conn().
noted({ready_for_query, Status}, #conn{frame_opts = Opts} = Conn) ->
    Conn#conn{status = Status, frame_opts = maps:remove(decoder, Opts)};
noted({row_description, Fields}, #conn{frame_opts = Opts} = Conn) ->
    described(Fields, maps:get(decode_opts, Opts, undefined), Conn);
noted({command_complete, _Tag}, #conn{frame_opts = #{decode_opts := _} = Opts} = Conn) ->
    Conn#conn{frame_opts = maps:remove(decoder, Opts)};
noted(_Message, Conn) ->
    Conn.

-spec described(
    [minato_protocol:field()], minato_protocol:opts() | undefined, conn()
) -> conn().
described(_Fields, undefined, Conn) ->
    Conn;
described(Fields, DecodeOpts, #conn{frame_opts = Opts} = Conn) ->
    Conn#conn{frame_opts = Opts#{decoder => minato_protocol:decoder(Fields, DecodeOpts)}}.

-doc false.
%% A deadline with nothing behind it to cancel: for an answer the connection
%% is given up over when it does not come, such as the one to a pool's reset.
-spec giving_up_after(conn(), timeout()) -> conn().
giving_up_after(Conn, infinity) ->
    deadline(Conn, infinity);
giving_up_after(Conn, Timeout) ->
    Conn#conn{deadline = erlang:monotonic_time(millisecond) + Timeout, cancelled = true}.

%% A deadline that has passed is not a read with no time left: that read
%% hands back whatever is waiting, and a server that never lets the socket run
%% empty would be read for as long as it went on writing.
-spec budget(conn(), timeout()) -> timeout() | overdue.
budget(#conn{deadline = infinity}, Timeout) ->
    Timeout;
budget(#conn{deadline = Deadline}, Timeout) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 -> overdue;
        Left -> remaining(Left, Timeout)
    end.

-spec remaining(integer(), timeout()) -> timeout().
remaining(Left, _Timeout) when Left =< 0 -> 0;
remaining(Left, infinity) -> Left;
remaining(Left, Timeout) when Left < Timeout -> Left;
remaining(_Left, Timeout) -> Timeout.

-spec expired(conn(), timeout()) -> {ok, minato_protocol:backend(), conn()} | {error, error()}.
expired(#conn{deadline = infinity}, _Timeout) ->
    {error, {socket, timeout}};
expired(#conn{cancelled = true}, _Timeout) ->
    {error, {socket, timeout}};
expired(#conn{grace = infinity} = Conn, Timeout) ->
    cancelling(Conn, infinity, Timeout);
expired(#conn{grace = Grace} = Conn, Timeout) ->
    cancelling(Conn, erlang:monotonic_time(millisecond) + Grace, Timeout).

-spec cancelling(conn(), integer() | infinity, timeout()) ->
    {ok, minato_protocol:backend(), conn()} | {error, error()}.
cancelling(Conn, Deadline, Timeout) ->
    _ = cancel(Conn),
    next(Conn#conn{cancelled = true, deadline = Deadline}, Timeout).

-doc """
Ask for the next bytes to arrive as a message instead of a read.

Exactly one message arrives and the owner asks again. That is the arrangement a
process which has to wait for the server without a query outstanding needs -
`LISTEN` is the only one there is - because `next/1` blocks, and a process
blocked in a read answers nothing else.

`{active, once}` on the driver transport; on the socket transport a read that
either hands back what is already here, in which case the message is sent from
here, or registers this process for one `select`. Either way it is one message
to whoever called, which is why the connection comes back: what it is waiting
for is part of it.

The connection is unusable for `next/1` until the messages stop coming, and the
two must not be mixed on one connection.
""".
-spec activate(conn()) -> {ok, conn()} | {error, error()}.
%% Asking twice is asking for the same thing: one message. `{active, once}`
%% twice is harmless on the driver, but a second read on a socket handle is a
%% second operation on the same handle, which a completion system refuses
%% outright. A caller that re-activates on every subscriber - which is what a
%% listener does - would otherwise work on POSIX and not on Windows.
activate(#conn{transport = minato_socket, waiting = Waiting} = Conn) when Waiting =/= undefined ->
    {ok, Conn};
activate(#conn{transport = minato_socket} = Conn) ->
    case minato_socket:activate(handle(Conn)) of
        {ok, Data} -> {ok, delivered(Conn, Data)};
        {waiting, Waiting} -> {ok, Conn#conn{waiting = Waiting}};
        {error, Reason} -> {error, {socket, Reason}}
    end;
activate(#conn{transport = Transport, socket = Socket} = Conn) ->
    case options(Transport, Socket, [{active, once}]) of
        ok -> {ok, Conn};
        {error, Reason} -> {error, Reason}
    end.

-spec delivered(conn(), binary()) -> conn().
delivered(#conn{socket = Socket} = Conn, Data) ->
    self() ! {minato_socket, Socket, Data},
    Conn#conn{waiting = undefined}.

-doc """
Go back to reading, after `activate/1`.

Whatever the socket already delivered to the mailbox is taken back into the
buffer, because those bytes have left the socket and `next/1` would otherwise
wait for bytes it already has. A connection that has been switched back can be
read with `next/1` as usual.

Bytes that were waited for but never arrived are not lost on the socket
transport: cancelling the wait drops the message, not the socket's own buffer,
so the next `next/1` reads them.
""".
-spec deactivate(conn()) -> {ok, conn()} | {error, error()}.
deactivate(#conn{transport = minato_socket, waiting = undefined} = Conn) ->
    {ok, flushed(Conn)};
deactivate(#conn{transport = minato_socket, waiting = Waiting} = Conn) ->
    Settled = settled(Conn, minato_socket:cancel(handle(Conn), Waiting)),
    {ok, flushed(Settled#conn{waiting = undefined})};
deactivate(#conn{transport = Transport, socket = Socket} = Conn) ->
    case options(Transport, Socket, [{active, false}]) of
        ok -> {ok, flushed(Conn)};
        {error, Reason} -> {error, Reason}
    end.

-spec settled(conn(), ok | pending) -> conn().
settled(Conn, ok) ->
    Conn;
settled(#conn{socket = Socket, timeout = Timeout} = Conn, pending) ->
    receive
        {'$socket', Delivered, _Kind, _What} = Message when Delivered =:= Socket ->
            absorbed(Conn, Message)
    after Timeout ->
        Conn
    end.

-spec flushed(conn()) -> conn().
flushed(#conn{transport = Transport, socket = Socket, buffer = Buffer} = Conn) ->
    receive
        {Tag, Delivered, Data} when
            Tag =:= Transport, Delivered =:= Socket, is_binary(Data)
        ->
            flushed(Conn#conn{buffer = <<Buffer/binary, Data/binary>>});
        {'$socket', Delivered, _Kind, _What} = Message when Delivered =:= Socket ->
            flushed(absorbed(Conn, Message))
    after 0 ->
        Conn
    end.

-spec absorbed(conn(), term()) -> conn().
absorbed(
    #conn{buffer = Buffer} = Conn, {'$socket', _Socket, completion, {_Handle, {ok, Data}}}
) when
    is_binary(Data)
->
    Conn#conn{buffer = <<Buffer/binary, Data/binary>>};
absorbed(Conn, _Nothing_to_take) ->
    Conn.

-doc """
Turn a socket message into the protocol messages it carried.

For a connection under `activate/1`. Anything that is not this connection's
socket answers `ignore`, so an owner with other messages of its own can pass
everything through.

`{closed, Reason}` is the socket going away, and there is no connection in it:
the socket is gone, and what is left of the buffer belongs to a message that
will never finish arriving.
""".
-spec handle_message(conn(), term()) ->
    {messages, [minato_protocol:backend()], conn()} | {closed, term()} | ignore.
handle_message(#conn{transport = gen_tcp, socket = Socket} = Conn, {tcp, Socket, Data}) when
    is_binary(Data)
->
    arrived(Conn, Data);
handle_message(#conn{transport = ssl, socket = Socket} = Conn, {ssl, Socket, Data}) when
    is_binary(Data)
->
    arrived(Conn, Data);
handle_message(#conn{transport = minato_socket, socket = Socket} = Conn, {Tag, Socket, Data}) when
    Tag =:= minato_socket, is_binary(Data)
->
    arrived(Conn#conn{waiting = undefined}, Data);
handle_message(
    #conn{transport = minato_socket, socket = Socket, waiting = {select_info, _Tag, Handle}} = Conn,
    {'$socket', Socket, select, Handle}
) ->
    readable(Conn#conn{waiting = undefined});
handle_message(
    #conn{
        transport = minato_socket, socket = Socket, waiting = {completion_info, _Tag, Handle}
    } = Conn,
    {'$socket', Socket, completion, {Handle, {ok, Data}}}
) when is_binary(Data) ->
    arrived(Conn#conn{waiting = undefined}, Data);
handle_message(
    #conn{transport = minato_socket, socket = Socket, waiting = {completion_info, _Tag, Handle}},
    {'$socket', Socket, completion, {Handle, {error, Reason}}}
) ->
    {closed, Reason};
%% The wait can also end with the machine taking it away rather than answering
%% it: a peer that closes while a read is outstanding aborts it on Windows
%% instead of completing it with an error. Ignoring that leaves an owner waiting
%% on a socket that will never speak again, which is a listener that never
%% reconnects.
handle_message(
    #conn{transport = minato_socket, socket = Socket, waiting = {completion_info, _Tag, Handle}},
    {'$socket', Socket, abort, {Handle, Reason}}
) ->
    {closed, Reason};
handle_message(
    #conn{transport = minato_socket, socket = Socket, waiting = {select_info, _Tag, Handle}},
    {'$socket', Socket, abort, {Handle, Reason}}
) ->
    {closed, Reason};
handle_message(#conn{transport = gen_tcp, socket = Socket}, {tcp_closed, Socket}) ->
    {closed, closed};
handle_message(#conn{transport = gen_tcp, socket = Socket}, {tcp_error, Socket, Reason}) ->
    {closed, Reason};
handle_message(#conn{transport = ssl, socket = Socket}, {ssl_closed, Socket}) ->
    {closed, closed};
handle_message(#conn{transport = ssl, socket = Socket}, {ssl_error, Socket, Reason}) ->
    {closed, Reason};
handle_message(_Conn, _Message) ->
    ignore.

-spec readable(conn()) ->
    {messages, [minato_protocol:backend()], conn()} | {closed, term()}.
readable(Conn) ->
    case minato_socket:activate(handle(Conn)) of
        {ok, Data} -> arrived(Conn, Data);
        {waiting, Waiting} -> {messages, [], Conn#conn{waiting = Waiting}};
        {error, closed} -> {closed, closed};
        {error, Reason} -> {closed, Reason}
    end.

-spec arrived(conn(), binary()) -> {messages, [minato_protocol:backend()], conn()}.
arrived(#conn{buffer = Buffer, pending = Pending, frame_opts = FrameOpts} = Conn, Data) ->
    {Messages, Rest} = minato_protocol:frame(<<Buffer/binary, Data/binary>>, FrameOpts),
    Read = Conn#conn{buffer = Rest, pending = []},
    {messages, Pending ++ Messages, noticed(Pending ++ Messages, Read)}.

-spec noticed([minato_protocol:backend()], conn()) -> conn().
noticed([], Conn) -> Conn;
noticed([Message | Rest], Conn) -> noticed(Rest, noted(Message, Conn)).

-spec options(transport(), socket(), [{atom(), term()}]) -> ok | {error, error()}.
options(Transport, Socket, Opts) ->
    Module = options_module(Transport),
    case Module:setopts(Socket, Opts) of
        ok -> ok;
        {error, Reason} -> {error, {socket, Reason}}
    end.

-spec options_module(transport()) -> inet | ssl | minato_socket.
options_module(gen_tcp) -> inet;
options_module(minato_socket) -> minato_socket;
options_module(ssl) -> ssl.

-doc """
What this connection has parsed on the server under this SQL, or `undefined`.

The value is whatever the query layer put there, which is why it is untyped
here: the connection keeps statements without knowing what a statement is.

The cache belongs to the connection because the statement does: a name is
meaningful only to the session that parsed it, so a cache anywhere else would
hand out names another session does not have.
""".
-spec recall(conn(), binary()) -> dynamic().
recall(#conn{statements = Statements}, Sql) ->
    maps:get(Sql, Statements, undefined).

-doc """
Keep a parsed statement under its SQL, if there is room.

Room is `claim/1`'s to give: a connection that is keeping as many statements
as it is allowed answers `undefined` there, and the caller runs the statement
unnamed. An unbounded workload therefore gets the uncached path rather than an
unbounded pile of parsed statements in the backend.
""".
-spec remember(conn(), binary(), term()) -> conn().
remember(#conn{statements = Statements} = Conn, Sql, Statement) ->
    Conn#conn{statements = Statements#{Sql => Statement}}.

-doc """
Take the next statement name this connection has room for, or `undefined`.

Room is counted in statements kept, so a name whose statement was never kept,
because the server refused to parse it, or is kept no longer, after
`forget/2`, takes none. A connection that has renewed or dropped statements
any number of times still keeps as many as `prepared_statements` allows.

Names never repeat, even after `forget/2`, because the statement a forgotten
name refers to may still be parsed on the server, and parsing a second one under
the same name is an error rather than a replacement.

The name carries a random per-connection prefix, so it is unique to this
connection rather than to a position in a sequence. A bare counter is only
unique *within* one connection, which is enough exactly as long as one
connection means one backend - and behind a transaction pooler it does not.
PgBouncer and friends multiplex many connections onto few backends, so two
connections both counting from zero hand the same backend `minato_30` twice and
the second one is refused with `42P05`, `prepared statement already exists`.

That failure is vicious in the field: which query dies depends on which server
connection the pooler handed out, so it looks random, it moves between
deployments sharing a pooler, and it clears and returns on its own. It cost a
real production investigation (Taure/minato#40, widgrensit/asobi#419). Eight
random bytes make it impossible instead of unlikely - a counter that only has
to be unique per connection stays a counter, and the prefix does the rest.
""".
-spec claim(conn()) -> {binary() | undefined, conn()}.
claim(#conn{statements = Statements, limit = Limit} = Conn) when map_size(Statements) >= Limit ->
    {undefined, Conn};
claim(#conn{prefix = Prefix, prepared = Prepared} = Conn) ->
    Name = <<"minato_", Prefix/binary, "_", (integer_to_binary(Prepared))/binary>>,
    {Name, Conn#conn{prepared = Prepared + 1}}.

-doc """
Drop what was kept under this SQL.

For a statement the server has stopped accepting, which is what a schema change
under a cached plan looks like.
""".
-spec forget(conn(), binary()) -> conn().
forget(#conn{statements = Statements} = Conn, Sql) ->
    Conn#conn{statements = maps:remove(Sql, Statements)}.

-doc false.
%% For a process's status, which a crash report and `sys:get_status/1` print:
%% `Term` with every connection in it emptied of what it read and kept, and
%% every map without its `password`. The statements are keyed by their SQL, the
%% buffer and the messages not yet read are rows, and the key is the secret a
%% cancel is sent with. A password is sealed already; this is defence in depth.
-spec scrubbed(dynamic()) -> dynamic().
scrubbed(#conn{opts = Opts} = Conn) ->
    Conn#conn{
        buffer = ~"", pending = [], statements = #{}, key = undefined, opts = scrubbed(Opts)
    };
scrubbed([Head | Tail]) ->
    [scrubbed(Head) | scrubbed(Tail)];
scrubbed(Tuple) when is_tuple(Tuple) ->
    list_to_tuple(scrubbed(tuple_to_list(Tuple)));
scrubbed(Map) when is_map(Map) ->
    maps:map(fun(_Key, Value) -> scrubbed(Value) end, maps:remove(password, Map));
scrubbed(Other) ->
    Other.

-doc "How many statements this connection is keeping, and how many it may keep.".
-spec statements(conn()) -> {non_neg_integer(), non_neg_integer()}.
statements(#conn{statements = Statements, limit = Limit}) ->
    {map_size(Statements), Limit}.

-doc "Every parameter the server has reported, by name.".
-spec parameters(conn()) -> #{binary() => binary()}.
parameters(#conn{parameters = Parameters}) ->
    Parameters.

-doc """
One reported parameter, or `undefined`.

`server_version`, `client_encoding` and `integer_datetimes` are always among
them; which others a server volunteers is the server's choice.
""".
-spec parameter(conn(), binary()) -> binary() | undefined.
parameter(#conn{parameters = Parameters}, Name) ->
    maps:get(Name, Parameters, undefined).

-doc """
What the server last said about the transaction on this connection.

Taken from the status byte of every `ReadyForQuery` as it is read, so it is only
as current as the last message the caller read. `failed` is a transaction in
which a statement has already errored, and everything further is rejected until
it is rolled back.
""".
-spec transaction_status(conn()) -> minato_protocol:transaction_status().
transaction_status(#conn{status = Status}) ->
    Status.

-doc "The key `cancel/1` needs, for a caller that wants to cancel from elsewhere.".
-spec backend_key(conn()) -> key() | undefined.
backend_key(#conn{key = Key}) ->
    Key.

-doc """
How long this connection has been open, in milliseconds.

For a pool deciding whether to keep lending it. A connection to PostgreSQL
itself can live for months; one that goes through a proxy, a load balancer or a
NAT is on a clock somebody else set, and finding out where that clock ran out
by having a query fail is the expensive way.
""".
-spec age(conn()) -> non_neg_integer().
age(#conn{opened = Opened}) ->
    erlang:monotonic_time(millisecond) - Opened.

-doc """
Where a connection goes, for the metadata of an event: `host`, `port` and
`database` as they were asked for, and `pool` when a pool holds it.

Built once when the connection opens, so a query event that carries it pays for
one small map and not for reading the options again.
""".
-spec origin(conn()) -> origin().
origin(#conn{origin = Origin}) ->
    Origin.

-doc false.
-spec pooled(conn(), atom()) -> conn().
pooled(#conn{origin = Origin} = Conn, Pool) ->
    Conn#conn{origin = Origin#{pool => Pool}}.

-doc """
Give the statement that runs next this long, then cancel it.

A read timeout on its own can only end the wait, not the statement: the server
carries on running the query, and the connection is left with an answer coming
that nobody is reading, which makes it fit for closing and nothing else. A
deadline sends `CancelRequest` when it expires and then goes on reading, so what
arrives is the server's own `57014` and the `ReadyForQuery` after it. A
cancelled statement therefore comes back as an ordinary failed statement with
the connection still usable, which is the difference between a slow query
costing one query and costing a connection.

The cancelled statement gets `cancel_timeout` to acknowledge it. A server that
does not answer even that has stopped talking, and the connection really is
finished: `{error, {socket, timeout}}`, with no connection handed back.

The deadline is looked at before every read, so it ends an answer that is still
arriving as well as one that has stopped: rows a server sends without a pause
are read until the deadline, then for `cancel_timeout` more, and no longer.
That is a bound on how long a call reads and not on how much: what arrives in
that time is held. With `infinity` for the deadline or for `cancel_timeout`
there is no bound, and rows that keep arriving are read for as long as they
come.

It lasts until it is cleared with `infinity`, which the query layer does before
handing a connection back, so a deadline belongs to one call rather than to the
connection. It covers everything that call does, including the `Describe` round
trip a first-time statement needs, because a caller asking for 300 milliseconds
means the answer, not one leg of it.
""".
-spec deadline(conn(), timeout()) -> conn().
deadline(Conn, infinity) ->
    Conn#conn{deadline = infinity, cancelled = false};
deadline(Conn, Timeout) ->
    Conn#conn{deadline = erlang:monotonic_time(millisecond) + Timeout, cancelled = false}.

-doc "The per read timeout this connection was opened with.".
-spec timeout(conn()) -> timeout().
timeout(#conn{timeout = Timeout}) ->
    Timeout.

-doc """
The same connection with a different read timeout.

For work that should be given less time than the connection's own budget - a
health check that has to answer inside a probe interval - or more, for a query
that is known to be slow. The change lasts as long as the connection term the
caller keeps.
""".
-spec with_timeout(conn(), timeout()) -> conn().
with_timeout(Conn, Timeout) ->
    Conn#conn{timeout = Timeout}.

%%----------------------------------------------------------------------
%% Opening
%%----------------------------------------------------------------------

-spec secure(
    plain_socket(), inet:socket_address() | inet:hostname(), integer() | infinity, opts()
) ->
    {ok, conn()} | {error, error()}.
secure({Transport, Socket} = Plain, Host, Deadline, Opts) ->
    case maps:get(ssl, Opts, false) of
        false ->
            start(new(Transport, Socket, Plain, Opts), Opts);
        true ->
            case upgrade(Plain, Host, Deadline, Opts) of
                {ok, Upgraded} -> start(new(ssl, Upgraded, Plain, Opts), Opts);
                {error, Reason} -> {error, Reason}
            end
    end.

-spec upgrade(
    plain_socket(), inet:socket_address() | inet:hostname(), integer() | infinity, opts()
) ->
    {ok, ssl:sslsocket()} | {error, error()}.
upgrade({Transport, Socket} = Plain, Host, Deadline, Opts) ->
    case Transport:send(Socket, minato_protocol:encode(ssl_request)) of
        ok -> negotiate(Plain, Host, Deadline, Opts);
        {error, Reason} -> closing(Transport, Socket, {socket, Reason})
    end.

-spec negotiate(
    plain_socket(), inet:socket_address() | inet:hostname(), integer() | infinity, opts()
) ->
    {ok, ssl:sslsocket()} | {error, error()}.
negotiate({Transport, Socket} = Plain, Host, Deadline, Opts) ->
    case Transport:recv(Socket, 1, left(Deadline)) of
        {ok, Answer} when is_binary(Answer) ->
            answered(minato_protocol:ssl_response(Answer), Plain, Host, Deadline, Opts);
        {error, Reason} ->
            closing(Transport, Socket, {socket, Reason})
    end.

-spec answered(
    {ok, accepted | rejected | error_response, binary()} | incomplete,
    plain_socket(),
    inet:socket_address() | inet:hostname(),
    integer() | infinity,
    opts()
) -> {ok, ssl:sslsocket()} | {error, error()}.
answered({ok, accepted, _Rest}, {Transport, Socket} = Plain, Host, Deadline, Opts) ->
    Options = tls_options(Host, Opts),
    case upgraded(Plain, Options, left(Deadline)) of
        {ok, Upgraded} -> named(Upgraded, Plain, server_name(Host), Options);
        {error, Reason} -> closing(Transport, Socket, {tls, refused_tls(Reason)})
    end;
answered({ok, _Refused, _Rest}, {Transport, Socket}, _Host, _Deadline, _Opts) ->
    closing(Transport, Socket, tls_refused);
answered(incomplete, {Transport, Socket}, _Host, _Deadline, _Opts) ->
    closing(Transport, Socket, {socket, closed}).

-spec handle(conn()) -> minato_socket:socket().
handle(#conn{plain = {minato_socket, Socket}}) ->
    Socket.

-spec upgraded(plain_socket(), [ssl:tls_client_option()], timeout()) ->
    {ok, ssl:sslsocket()} | {error, term()}.
upgraded({_Transport, Socket}, Options, Timeout) ->
    try ssl:connect(Socket, Options, Timeout) of
        {ok, Upgraded} -> {ok, Upgraded};
        {error, Reason} -> {error, Reason}
    catch
        exit:_Crashed -> {error, crashed};
        _Class:_Raised -> {error, options}
    end.

%% `m:ssl` refuses an option by repeating it, and for `key`, `password` or
%% `certs_keys` what it repeats is the secret. Only the option's name is kept.
%% Any other reason is kept only if it is known to hold no option, an alert from
%% the server or an atom, and otherwise only by the name it starts with.
%% A crash of the connection process is caught above for the same reason: its
%% reason holds the arguments of the call that crashed, which are the options.
%% An option `m:ssl` raises on in the caller is caught with it, so the plain
%% socket is closed rather than left open, once per retry of a listener.
-spec refused_tls(term()) -> term().
refused_tls({options, {Name, _Value, {error, Why}}}) when is_atom(Name), is_atom(Why) ->
    {options, {Name, Why}};
refused_tls({options, Refused}) when is_tuple(Refused), is_atom(element(1, Refused)) ->
    {options, element(1, Refused)};
refused_tls({options, _Refused}) ->
    options;
refused_tls(Reason) when is_atom(Reason) ->
    Reason;
refused_tls({tls_alert, {Alert, Description}} = Reason) when is_atom(Alert), is_list(Description) ->
    Reason;
refused_tls(Reason) when is_tuple(Reason), tuple_size(Reason) > 0, is_atom(element(1, Reason)) ->
    element(1, Reason);
refused_tls(_Reason) ->
    refused.

-spec new(transport(), socket(), plain_socket(), opts()) -> conn().
new(Transport, Socket, Plain, Opts) ->
    #conn{
        transport = Transport,
        socket = Socket,
        plain = Plain,
        binding = binding(Transport, Socket),
        opened = erlang:monotonic_time(millisecond),
        timeout = maps:get(timeout, Opts, ?DEFAULT_TIMEOUT),
        grace = maps:get(cancel_timeout, Opts, ?DEFAULT_CANCEL_TIMEOUT),
        limit = maps:get(prepared_statements, Opts, ?DEFAULT_STATEMENTS),
        prefix = binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
        frame_opts = maps:get(frame_opts, Opts, #{}),
        send_timeout = send_timeout(Opts),
        send_timeout_close = found(send_timeout_close, socket_options(Opts)) =:= true,
        origin = #{
            host => maps:get(host, Opts, ?DEFAULT_HOST),
            port => maps:get(port, Opts, ?DEFAULT_PORT),
            database => maps:get(database, Opts, maps:get(user, Opts))
        },
        opts = maps:remove(password, Opts)
    }.

%% The driver reads these off the socket, so they arrive as socket options
%% rather than as connection options and are read here once instead of on every
%% send. A `getopt` per write would be a NIF call per write, which is the cost
%% this transport exists to avoid.
-spec send_timeout(opts()) -> timeout().
send_timeout(Opts) ->
    case found(send_timeout, socket_options(Opts)) of
        Milliseconds when is_integer(Milliseconds), Milliseconds >= 0 -> Milliseconds;
        _Unbounded -> infinity
    end.

-spec found(atom(), [term()]) -> term().
found(Name, [{Name, Value} | _Rest]) -> Value;
found(Name, [_Other | Rest]) -> found(Name, Rest);
found(_Name, []) -> undefined.

-spec start(conn(), opts()) -> {ok, conn()} | {error, error()}.
start(#conn{timeout = Timeout} = Unbounded, Opts) ->
    Conn = Unbounded#conn{opening = within(Timeout)},
    User = maps:get(user, Opts),
    Startup = {startup, startup_parameters(User, Opts)},
    case send(Conn, Startup) of
        ok -> guarded(Conn, User, Opts);
        {error, Reason} -> closing(Conn, Reason)
    end.

%% The opening exchange as a whole gets what one read gets afterwards. A read
%% timeout alone bounds a server that says nothing, and not one that says
%% something small and unhelpful just often enough.
-spec awaited(conn()) -> {ok, minato_protocol:backend(), conn()} | {error, error()}.
awaited(#conn{opening = infinity} = Conn) ->
    next(Conn);
awaited(#conn{opening = Deadline, timeout = Timeout} = Conn) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left =< 0 -> {error, {socket, timeout}};
        Left -> next(Conn, remaining(Left, Timeout))
    end.

-spec startup_parameters(binary(), opts()) -> #{binary() => binary()}.
startup_parameters(User, Opts) ->
    Given = maps:get(parameters, Opts, #{}),
    Defaults = #{~"client_encoding" => ~"UTF8", ~"DateStyle" => ~"ISO, MDY"},
    Base = #{~"user" => User, ~"database" => maps:get(database, Opts, User)},
    maps:merge(maps:merge(Defaults, Given), Base).

%% A null byte ends a string in the startup packet, so one inside a value makes
%% whatever follows it a parameter of its own. Checked before the socket is
%% opened, so that nothing is connected only to be given up on, and reported by
%% name: the value is not in the reason.
-spec terminator_free(#{binary() => binary()}) -> ok.
terminator_free(Parameters) ->
    _ = [
        bad(startup, null_byte_in_parameter, Name)
     || Name := Value <- Parameters, holds_null(Name) orelse holds_null(Value)
    ],
    ok.

-spec holds_null(term()) -> boolean().
holds_null(Text) when is_binary(Text) -> binary:match(Text, <<0>>) =/= nomatch;
holds_null(_NotText) -> false.

-spec credentials(conn(), binary(), opts()) -> minato_auth:credentials().
credentials(#conn{transport = Transport, binding = Hash}, User, Opts) ->
    bound(secret(User, Opts), Hash, maps:get(channel_binding, Opts, prefer(Transport))).

-spec secret(binary(), opts()) -> minato_auth:credentials().
secret(User, Opts) ->
    case maps:get(password, Opts, undefined) of
        undefined -> #{user => User};
        Password -> #{user => User, password => minato_secret:password(Password)}
    end.

-spec bound(minato_auth:credentials(), binary() | undefined, minato_auth:channel_binding()) ->
    minato_auth:credentials().
bound(Credentials, undefined, Binding) ->
    Credentials#{channel_binding => Binding};
bound(Credentials, Hash, Binding) ->
    Credentials#{channel_binding => Binding, channel_binding_data => Hash}.

-spec prefer(transport()) -> minato_auth:channel_binding().
prefer(ssl) -> prefer;
prefer(gen_tcp) -> disable;
prefer(minato_socket) -> disable.

-doc """
The `tls-server-end-point` binding data for this connection, or `undefined`.

The hash of the server's certificate, taken with the hash the certificate was
signed with, which is what RFC 5929 defines and what PostgreSQL computes on its
side. SHA-1 and MD5 signatures are hashed with SHA-256 instead, because the
binding must not be weaker than the mechanism it is bound to.

There is nothing to bind to on a plain socket, so it is `undefined` there.
""".
-spec channel_binding(conn()) -> binary() | undefined.
channel_binding(#conn{binding = Hash}) ->
    Hash.

-spec binding(transport(), socket()) -> binary() | undefined.
binding(gen_tcp, _Socket) ->
    undefined;
binding(minato_socket, _Socket) ->
    undefined;
binding(ssl, Socket) ->
    case ssl:peercert(Socket) of
        {ok, Der} -> fingerprint(Der);
        {error, _Reason} -> undefined
    end.

-spec fingerprint(binary()) -> binary().
fingerprint(Der) ->
    Certificate = public_key:pkix_decode_cert(Der, otp),
    #'OTPCertificate'{signatureAlgorithm = #'SignatureAlgorithm'{algorithm = Oid}} = Certificate,
    {Digest, _Signature} = public_key:pkix_sign_types(Oid),
    crypto:hash(strengthened(Digest), Der).

-spec strengthened(atom()) -> crypto:sha2().
strengthened(sha224) -> sha224;
strengthened(sha384) -> sha384;
strengthened(sha512) -> sha512;
strengthened(_Weaker) -> sha256.

%% The credentials are resolved inside the guard: a password that is not text,
%% or a fun of the caller's that raises, would otherwise leave the socket open.
-spec guarded(conn(), binary(), opts()) -> {ok, conn()} | {error, error()}.
guarded(Conn, User, Opts) ->
    try
        authenticate(Conn, minato_auth:init(credentials(Conn, User, Opts)), false)
    catch
        Class:Reason:Stacktrace ->
            ok = close(Conn),
            reraise(Class, Reason, Stacktrace)
    end.

-spec reraise(error | exit | throw, term(), erlang:raise_stacktrace()) -> no_return().
reraise(Class, Reason, Stacktrace) ->
    erlang:raise(Class, Reason, Stacktrace),
    error(badarg).

-spec authenticate(conn(), minato_auth:state(), boolean()) -> {ok, conn()} | {error, error()}.
authenticate(Conn, State, Asked) ->
    case awaited(Conn) of
        {ok, {error_response, Fields}, Read} ->
            closing(Read, minato_telemetry:server_error(Fields));
        {ok, {notice_response, _Fields}, Read} ->
            authenticate(Read, State, Asked);
        {ok, Message, Read} ->
            case permitted(Message, Read, Asked, minato_auth:proven(State)) of
                ok -> answer(Read, minato_auth:step(Message, State));
                {error, Reason} -> closing(Read, Reason)
            end;
        {error, Reason} ->
            closing(Conn, Reason)
    end.

-spec answer(conn(), minato_auth:step()) -> {ok, conn()} | {error, error()}.
answer(Conn, authenticated) ->
    settle(Conn);
answer(Conn, {continue, State}) ->
    authenticate(Conn, State, true);
answer(Conn, {send, Reply, State}) ->
    case send(Conn, Reply) of
        ok -> authenticate(Conn, State, true);
        {error, Reason} -> closing(Conn, Reason)
    end.

-spec settle(conn()) -> {ok, conn()} | {error, error()}.
settle(Conn) ->
    case awaited(Conn) of
        {ok, {parameter_status, Name, Value}, Read} ->
            settle(store(Read, Name, Value));
        {ok, {backend_key_data, Pid, Secret}, Read} ->
            settle(Read#conn{key = {Pid, Secret}});
        {ok, {notice_response, _Fields}, Read} ->
            settle(Read);
        {ok, {ready_for_query, _Status}, Read} ->
            {ok, Read#conn{opening = infinity}};
        {ok, {error_response, Fields}, Read} ->
            closing(Read, minato_telemetry:server_error(Fields));
        {ok, Message, Read} ->
            ok = close(Read),
            bad(Message, unexpected_during_startup, undefined);
        {error, Reason} ->
            closing(Conn, Reason)
    end.

%% PostgreSQL reports about fifteen parameters, each a line of text. What is
%% kept is bounded well above that and copied out of the read it arrived in, so
%% a connection holds neither as many as a server cares to send nor the buffers
%% they came in. One that does not fit is not kept, and is not an error.
-spec store(conn(), binary(), binary()) -> conn().
store(#conn{parameters = Parameters} = Conn, Name, Value) when
    byte_size(Name) + byte_size(Value) =< ?LONGEST_PARAMETER,
    is_map_key(Name, Parameters) orelse map_size(Parameters) < ?MOST_PARAMETERS
->
    Conn#conn{parameters = Parameters#{binary:copy(Name) => binary:copy(Value)}};
store(Conn, _Name, _Value) ->
    Conn.

%%----------------------------------------------------------------------
%% What the server is allowed to ask for
%%----------------------------------------------------------------------

%% Under a required binding the only exchange that gets as far as being
%% answered is the bound one, so a server that lets the client in before
%% proving itself has not bound anything either.
-spec permitted(minato_protocol:backend(), conn(), boolean(), boolean()) ->
    ok | {error, error()}.
permitted(authentication_ok, #conn{opts = #{channel_binding := require}}, true, false) ->
    {error, {channel_binding_required, scram_sha_256}};
permitted(Message, #conn{transport = Transport, binding = Hash, opts = Opts}, Asked, _Proven) ->
    case method(Message, Asked) of
        undefined ->
            ok;
        cleartext when Transport =/= ssl ->
            {error, cleartext_password_refused};
        Method ->
            Binding = maps:get(channel_binding, Opts, prefer(Transport)),
            Methods = maps:get(auth, Opts, default_methods(Transport, Opts)),
            bindable(Method, binds(Message, Hash), Binding, Methods)
    end.

%% Only SCRAM can be bound to the TLS session, and only where the server offers
%% the bound mechanism and there is a certificate to bind to. A connection that
%% requires binding has nothing to say to a server that asks for anything else,
%% and says so the same way whatever was asked for.
-spec bindable(method(), boolean(), minato_auth:channel_binding(), [method()]) ->
    ok | {error, error()}.
bindable(Method, false, require, _Methods) ->
    {error, {channel_binding_required, Method}};
bindable(Method, _Binds, _Binding, Methods) ->
    allowed(Method, Methods).

-spec binds(minato_protocol:backend(), binary() | undefined) -> boolean().
binds({authentication_sasl, Mechanisms}, Hash) when is_binary(Hash) ->
    lists:member(~"SCRAM-SHA-256-PLUS", Mechanisms);
binds(_Message, _Hash) ->
    false.

-spec method(minato_protocol:backend(), boolean()) -> method() | undefined.
method(authentication_ok, false) -> none;
method(authentication_ok, true) -> undefined;
method(authentication_cleartext_password, _Asked) -> cleartext;
method({authentication_md5_password, _Salt}, _Asked) -> md5;
method({authentication_sasl, _Mechanisms}, _Asked) -> scram_sha_256;
method(_Message, _Asked) -> undefined.

-spec allowed(method(), [method()]) -> ok | {error, error()}.
allowed(Method, Methods) ->
    case lists:member(Method, Methods) of
        true -> ok;
        false -> {error, {auth_method_refused, Method}}
    end.

-spec all_methods() -> [method()].
all_methods() ->
    [scram_sha_256, md5, cleartext, none].

%% An MD5 response is the password's digest salted with four bytes the server
%% chose, cheap to crack once seen, and a server that asks for one is how a
%% client that would have used SCRAM is talked down. On a plain socket it is
%% given only to a caller who listed it. Under TLS that does not check the
%% server, whoever is in the middle completes the handshake and asks, so
%% neither MD5 nor the password itself is given unless listed.
-spec default_methods(transport(), opts()) -> [method()].
default_methods(ssl, Opts) ->
    case checked(minato_secret:revealed(maps:get(ssl_options, Opts, []))) of
        true -> all_methods();
        false -> [scram_sha_256, none]
    end;
default_methods(_Plain, _Opts) ->
    [scram_sha_256, cleartext, none].

%% A `verify_fun` may check more than `verify_peer` does or nothing at all, and
%% minato cannot tell which.
-spec checked([ssl:tls_client_option()]) -> boolean().
checked(Options) ->
    proplists:get_value(verify, Options, verify_peer) =:= verify_peer andalso
        not proplists:is_defined(verify_fun, Options).

%%----------------------------------------------------------------------
%% Cancelling
%%----------------------------------------------------------------------

%% The server closes a cancel connection as soon as it has read the request, so
%% the TLS one waits for that close on Windows for the same reason `close/1` does.
-spec requested(
    plain_socket(),
    inet:socket_address() | inet:hostname(),
    key(),
    {timeout(), timeout(), os()},
    opts()
) -> ok | {error, error()}.
requested(Plain, Host, {Pid, Secret}, {Timeout, Grace, Os}, Opts) ->
    case secured(Plain, Host, Timeout, Opts) of
        {ok, Secure, Secured} ->
            Sent = write(Secure, Secured, minato_protocol:encode({cancel_request, Pid, Secret})),
            ok = shut(Secure, Secured, Grace, Os),
            Sent;
        {error, Reason} ->
            {error, Reason}
    end.

-spec secured(plain_socket(), inet:socket_address() | inet:hostname(), timeout(), opts()) ->
    {ok, transport(), socket()} | {error, error()}.
secured({Transport, Socket}, _Host, _Timeout, #{ssl := false}) ->
    {ok, Transport, Socket};
secured(Plain, Host, Timeout, #{ssl := true} = Opts) ->
    case upgrade(Plain, Host, within(Timeout), Opts) of
        {ok, Upgraded} -> {ok, ssl, Upgraded};
        {error, Reason} -> {error, Reason}
    end;
secured({Transport, Socket}, _Host, _Timeout, _Opts) ->
    {ok, Transport, Socket}.

%%----------------------------------------------------------------------
%% The socket
%%----------------------------------------------------------------------

-spec socket_options(opts()) -> [gen_tcp:connect_option()].
socket_options(Opts) ->
    Given = maps:get(socket_options, Opts, []),
    Defaults = [binary, {active, false}, {packet, raw}, {nodelay, true} | bounded_sends(Opts)],
    Given ++ [Option || Option <- Defaults, not given(Option, Given)].

%% A write waits on the peer as a read does, and a peer that stops reading is a
%% write that never returns: the statement deadline is spent on reads, so it
%% would not end it. Unless told otherwise a write gets what a read gets, and a
%% connection whose write ran out is closed, because the server holds half a
%% message and nothing after it can be believed.
-spec bounded_sends(opts()) -> [gen_tcp:connect_option()].
bounded_sends(Opts) ->
    case maps:get(timeout, Opts, ?DEFAULT_TIMEOUT) of
        Timeout when is_integer(Timeout) -> [{send_timeout, Timeout}, {send_timeout_close, true}];
        infinity -> [{send_timeout_close, true}]
    end.

-spec given(term(), [term()]) -> boolean().
given(Option, Given) ->
    Key = key(Option),
    lists:any(fun(Candidate) -> key(Candidate) =:= Key end, Given).

-spec key(term()) -> term().
key(Option) when is_tuple(Option), tuple_size(Option) > 0 ->
    element(1, Option);
key(Option) ->
    Option.

-spec tls_options(inet:socket_address() | inet:hostname(), opts()) -> [ssl:tls_client_option()].
tls_options(Host, Opts) ->
    Given = minato_secret:revealed(maps:get(ssl_options, Opts, [])),
    Given ++ [Option || Option <- tls_defaults(Host), not superseded(Option, Given)].

%% `{server_name_indication, disable}` asks for the name to stay out of the
%% handshake, and `m:ssl` takes it to mean the certificate need not carry the
%% name either. Those are two decisions, and only the first was made, so the
%% name is looked for here, once the handshake is over and before anything is
%% said in the session. Not in a `verify_fun`: `m:ssl` asks one of those in
%% place of checks of its own. A caller who gave a `verify_fun` or turned
%% verification off has made the second decision.
-spec named(ssl:sslsocket(), plain_socket(), string(), [ssl:tls_client_option()]) ->
    {ok, ssl:sslsocket()} | {error, error()}.
named(Upgraded, {Transport, Socket}, Name, Options) ->
    case unnamed(Options) andalso not carries(Upgraded, Name, Options) of
        true ->
            ok = refused(Upgraded, os:type()),
            closing(Transport, Socket, {tls, {bad_cert, hostname_check_failed}});
        false ->
            {ok, Upgraded}
    end.

%% The server has been told nothing and is still waiting, so the write side
%% goes first: it answers that by closing, which is what closing a session on
%% Windows waits for; see `close/1`.
-spec refused(ssl:sslsocket(), os()) -> ok.
refused(Upgraded, Os) ->
    _ = ssl:shutdown(Upgraded, write),
    shut(ssl, Upgraded, ?CLOSE_DRAIN_CAP, Os).

-spec unnamed([ssl:tls_client_option()]) -> boolean().
unnamed(Options) ->
    proplists:get_value(server_name_indication, Options) =:= disable andalso
        proplists:get_value(verify, Options) =:= verify_peer andalso
        not proplists:is_defined(verify_fun, Options).

-spec carries(ssl:sslsocket(), string(), [ssl:tls_client_option()]) -> boolean().
carries(Upgraded, Name, Options) ->
    case ssl:peercert(Upgraded) of
        {ok, Certificate} ->
            public_key:pkix_verify_hostname(Certificate, [reference(Name)], customized(Options));
        {error, _Reason} ->
            false
    end.

%% `m:ssl` has taken these options by now, so every one of them is a check.
-spec customized([ssl:tls_client_option()]) ->
    [{match_fun | fqdn_fun | fail_callback, fun()}].
customized(Options) ->
    case proplists:get_value(customize_hostname_check, Options, []) of
        Checks when is_list(Checks) -> checks(Checks);
        _Other -> []
    end.

-spec checks([term()]) -> [{match_fun | fqdn_fun | fail_callback, fun()}].
checks([{match_fun, Fun} | Rest]) when is_function(Fun) -> [{match_fun, Fun} | checks(Rest)];
checks([{fqdn_fun, Fun} | Rest]) when is_function(Fun) -> [{fqdn_fun, Fun} | checks(Rest)];
checks([{fail_callback, Fun} | Rest]) when is_function(Fun) ->
    [{fail_callback, Fun} | checks(Rest)];
checks([_Other | Rest]) ->
    checks(Rest);
checks([]) ->
    [].

-spec reference(string()) -> {ip, inet:ip_address()} | {dns_id, string()}.
reference(Name) ->
    case inet:parse_strict_address(Name) of
        {ok, Address} -> {ip, Address};
        {error, _Reason} -> {dns_id, Name}
    end.

%% A default is replaced by the option that answers the same question, not
%% merely by one spelled the same way. `cacertfile` and `cacerts` are one
%% question - which authorities are trusted - so a caller pinning a private CA
%% by file has to take the public bundle out of the answer rather than be handed
%% both, where the wider set is the one that decides.
-spec superseded(ssl:tls_client_option(), [ssl:tls_client_option()]) -> boolean().
superseded(Option, Given) ->
    lists:any(fun(Candidate) -> question(Candidate) =:= question(Option) end, Given).

-spec question(term()) -> term().
question({cacertfile, _Authorities}) -> cacerts;
question(Option) -> key(Option).

-spec tls_defaults(inet:socket_address() | inet:hostname()) -> [ssl:tls_client_option()].
tls_defaults(Host) ->
    Name = server_name(Host),
    [
        {verify, verify_peer},
        {cacerts, public_key:cacerts_get()},
        {depth, ?DEFAULT_TLS_DEPTH},
        {server_name_indication, Name},
        {reuse_sessions, false},
        {session_tickets, disabled},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ].

-spec server_name(inet:socket_address() | inet:hostname()) -> string().
server_name(Host) when is_list(Host) ->
    Host;
server_name(Host) when is_atom(Host) ->
    atom_to_list(Host);
server_name({local, _Path} = Host) ->
    bad(server_name, tls_over_a_unix_socket, Host);
server_name(Host) ->
    case inet:ntoa(Host) of
        Name when is_list(Name) -> Name;
        {error, Reason} -> bad(server_name, Reason, Host)
    end.

-spec fill(conn(), timeout()) -> {ok, conn()} | {error, error()}.
fill(#conn{transport = Transport, socket = Socket, buffer = Buffer} = Conn, Timeout) ->
    case Transport:recv(Socket, 0, Timeout) of
        {ok, Bytes} -> {ok, Conn#conn{buffer = <<Buffer/binary, Bytes/binary>>}};
        {error, Reason} -> {error, {socket, Reason}}
    end.

-spec write(transport(), socket(), iodata()) -> ok | {error, error()}.
write(Transport, Socket, Bytes) ->
    case Transport:send(Socket, Bytes) of
        ok -> ok;
        {error, Reason} -> {error, {socket, Reason}}
    end.

-spec closing(conn(), error()) -> {error, error()}.
closing(Conn, Reason) ->
    ok = close(Conn),
    {error, Reason}.

-spec closing(transport(), socket(), error()) -> {error, error()}.
closing(Transport, Socket, Reason) ->
    _ = Transport:close(Socket),
    {error, Reason}.

-spec bad(term(), term(), term()) -> no_return().
bad(Message, Reason, Data) ->
    error({minato_conn, #{message => Message, reason => Reason, data => Data}}).
