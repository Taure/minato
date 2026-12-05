-module(minato_auth).
-moduledoc """
The authentication exchange, as a fold over the messages the server sends.

`m:minato_protocol` decodes an `Authentication*` message; this module decides
what to answer with. It does no I/O and starts no process, so the whole cycle,
including the ones that need several round trips, can be driven in a test
without a socket.

```erlang
State = minato_auth:init(#{user => ~"minato", password => ~"pencil"}),
{send, Reply, Next} = minato_auth:step(Message, State),
%% write minato_protocol:encode(Reply), read the next message, step again
```

`step/2` answers one of three things:

- `{send, Reply, State}` to write `Reply` and wait for the next message
- `{continue, State}` when the server's message needed no answer, which is what
  `AuthenticationSASLFinal` is
- `authenticated` on `AuthenticationOk`, after which the caller reads
  `ParameterStatus`, `BackendKeyData` and `ReadyForQuery` as usual

An `ErrorResponse` from the server is not handled here. It is an ordinary
decoded message and the caller branches on it: a wrong password arrives that
way, not as an exception.

## A started SASL exchange has to finish

`AuthenticationOk` is refused while a SCRAM exchange is outstanding, and that
refusal is load bearing rather than tidiness. The check that authenticates the
server to the client lives in `AuthenticationSASLFinal`, so a server that cannot
produce a valid `ServerSignature` has an obvious move available: send
`AuthenticationOk` instead and never send the final message at all. A client
that accepted it would have proved itself to an impostor and gone on to send it
queries, which is exactly the outcome verifying the signature is meant to
prevent. Only an exchange that reached `verified`, or one that never started
because the server asked for no password, ends in `authenticated`.

Changing method part way through is refused for the same reason. A server that
opened with `AuthenticationSASL` and then asks for a cleartext password, or for
MD5, is asking the client to hand over something weaker than the exchange it
already began, which is what a man in the middle who cannot finish SCRAM would
do next. Asking for either after SCRAM has finished is refused as well: a
server that has proved it knows the password has no use for it, and one that
proved it with a stolen verifier would get the password itself.

That guard is not a policy. A server that asks for cleartext in its very first
message is answered, because that is what supporting cleartext means. Which
methods are acceptable at all is the connection's to say, with `auth` in
`t:minato_conn:opts/0`, since it is a decision about the transport rather than
about the exchange. The one policy that lives here is `channel_binding =>
require`, below, because it is a statement about the exchange itself.

## Methods

| Server asks for | minato answers with |
| --- | --- |
| `AuthenticationOk` | nothing, the cycle is over |
| `AuthenticationCleartextPassword` | the password, unmodified |
| `AuthenticationMD5Password` | the salted MD5 digest |
| `AuthenticationSASL` | `SCRAM-SHA-256`, through `m:minato_scram` |

SCRAM-SHA-256 is the one that matters: it is what `password_encryption` has
defaulted to since PostgreSQL 14, and CloudNativePG issues nothing else. The
other two are here because a PostgreSQL is not always a recent PostgreSQL, and
they cost a handful of lines each.

MD5 is broken as a hash and PostgreSQL has deprecated it, so a server asking for
it is one to reconfigure rather than one to trust. minato answers it under TLS,
and without TLS only when `auth` lists `md5`, because there the response can be
cracked by anybody who reads it; see `m:minato_conn`.

GSSAPI, SSPI and the rest of the `Authentication` codes never reach this module:
`m:minato_protocol` models the four above and raises on any other code as it
decodes, because there is no useful reply to build and a message silently passed
on would look to a caller like a hung connection. A message that is not an
authentication message at all raises here, for the same reason.

## Channel binding

`SCRAM-SHA-256-PLUS` is chosen when the server offers it and the caller supplied
`channel_binding_data`, which is the hash of the server's certificate and comes
from the connection layer, since only it has the TLS session.

`prefer` takes it when both sides have it, and falls back to plain SCRAM with a
`y,,` header, which tells a server that does support binding that its mechanism
list was stripped on the way. `disable` never binds. See `m:minato_scram` for
what each header means.

`channel_binding => require` means the exchange ends bound or does not end.
Only `SCRAM-SHA-256-PLUS` is answered. `AuthenticationCleartextPassword`,
`AuthenticationMD5Password`, an `AuthenticationSASL` that does not offer
`-PLUS`, and an `AuthenticationOk` from a server that asked for nothing all
raise, and they raise before the password is read, so nothing derived from it
has been sent. Without that, requiring binding would only choose between the
mechanisms a server offered, and a server, or whoever is answering in its
place, could ask for something that cannot be bound instead. That is what
`channel_binding=require` means in libpq as well.
""".

-export([init/1, step/2, proven/1]).

-define(SCRAM_SHA_256, ~"SCRAM-SHA-256").
-define(SCRAM_SHA_256_PLUS, ~"SCRAM-SHA-256-PLUS").

-record(state, {
    user :: binary(),
    binding = disable :: channel_binding(),
    binding_data :: binary() | undefined,
    password :: binary() | undefined,
    scram_opts :: minato_scram:opts(),
    sasl :: sasl()
}).

-type sasl() :: none | {pending, minato_scram:client()} | verified.

-doc """
Who to authenticate as.

```erlang
#{user := binary(),
  password => binary(),
  scram => minato_scram:opts()}
```

`password` is absent for a server that asks for none, and a server that then
asks for one raises rather than sending an empty string. `scram` is passed to
`m:minato_scram` and is only worth setting for a server deliberately configured
away from its iteration count defaults.
""".
-type credentials() :: #{
    user := binary(),
    password => binary(),
    scram => minato_scram:opts(),
    channel_binding => channel_binding(),
    channel_binding_data => binary()
}.

-doc """
What to do about channel binding.

`prefer` uses `SCRAM-SHA-256-PLUS` when the server offers it and there is
binding data to use, and plain SCRAM otherwise. `require` answers
`SCRAM-SHA-256-PLUS` and nothing else, whatever the server asks for. `disable`
never binds.

`prefer` still tells the truth in the gs2 header: a client with binding data
whose server did not offer `-PLUS` sends `y,,`, which is how a server that did
offer it detects the mechanism list being stripped on the way.
""".
-type channel_binding() :: prefer | require | disable.

-doc """
The exchange so far. Holds the password for as long as the exchange may need it,
so it is not a term to log.
""".
-opaque state() :: #state{}.

-doc "What to do with the message that was just decoded.".
-type step() ::
    {send, minato_protocol:frontend(), state()}
    | {continue, state()}
    | authenticated.

-doc "The map carried by an `error({minato_auth, Report})` exception.".
-type report() :: #{message := term(), reason := term(), data := term()}.

-export_type([credentials/0, channel_binding/0, state/0, step/0, report/0]).

-doc """
Begin an authentication exchange.

Nothing is sent and nothing is derived yet: the server has not said what it
wants, and every method but one needs something from it first.
""".
-spec init(credentials()) -> state().
init(#{user := User} = Credentials) ->
    #state{
        user = User,
        binding = maps:get(channel_binding, Credentials, disable),
        binding_data = maps:get(channel_binding_data, Credentials, undefined),
        password = maps:get(password, Credentials, undefined),
        scram_opts = maps:get(scram, Credentials, #{}),
        sasl = none
    }.

-doc """
Whether the server has proved, in a SCRAM exchange, that it knows the password.

`false` before the exchange, during it, and for every other method, none of
which has the server prove anything.
""".
-spec proven(state()) -> boolean().
proven(#state{sasl = verified}) -> true;
proven(#state{}) -> false.

-doc """
Answer one `Authentication*` message.

Raises `error({minato_auth, t:report/0})` when the server asks for a method
minato does not implement, when it asks for a password that was not configured,
when it offers no SASL mechanism minato can speak, or when a SASL message
arrives outside an exchange. Raises `error({minato_scram, _})` for a server that
breaks SCRAM or fails to prove itself; see `m:minato_scram`.
""".
-spec step(minato_protocol:backend(), state()) -> step().
step(authentication_ok, #state{sasl = none, binding = require, user = User}) ->
    bad(authentication_ok, channel_binding_required, User);
step(authentication_ok, #state{sasl = none}) ->
    authenticated;
step(authentication_ok, #state{sasl = verified}) ->
    authenticated;
step(authentication_ok, #state{user = User}) ->
    bad(authentication_ok, sasl_exchange_unfinished, User);
step(authentication_cleartext_password, #state{sasl = Sasl} = State) ->
    cleartext(Sasl, State);
step({authentication_md5_password, Salt}, #state{sasl = Sasl} = State) ->
    md5(Sasl, Salt, State);
step({authentication_sasl, Mechanisms}, #state{sasl = Sasl} = State) ->
    sasl(Sasl, Mechanisms, State);
step({authentication_sasl_continue, Data}, #state{sasl = Sasl} = State) ->
    sasl_continue(Sasl, Data, State);
step({authentication_sasl_final, Data}, #state{sasl = Sasl} = State) ->
    sasl_final(Sasl, Data, State);
step(Message, #state{user = User}) ->
    bad(Message, unsupported_method, User).

-spec cleartext(sasl(), state()) -> step().
cleartext({pending, _Client}, #state{user = User}) ->
    bad(authentication_cleartext_password, method_changed_mid_exchange, User);
cleartext(verified, #state{user = User}) ->
    bad(authentication_cleartext_password, method_changed_after_exchange, User);
cleartext(_Sasl, #state{binding = require, user = User}) ->
    bad(authentication_cleartext_password, channel_binding_required, User);
cleartext(_Sasl, State) ->
    {send, {password, password(State, authentication_cleartext_password)}, State}.

-spec md5(sasl(), binary(), state()) -> step().
md5({pending, _Client}, _Salt, #state{user = User}) ->
    bad(authentication_md5_password, method_changed_mid_exchange, User);
md5(verified, _Salt, #state{user = User}) ->
    bad(authentication_md5_password, method_changed_after_exchange, User);
md5(_Sasl, _Salt, #state{binding = require, user = User}) ->
    bad(authentication_md5_password, channel_binding_required, User);
md5(_Sasl, Salt, #state{user = User} = State) ->
    Password = password(State, authentication_md5_password),
    {send, {password, md5_digest(User, Password, Salt)}, State}.

-spec sasl(sasl(), [binary()], state()) -> step().
sasl({pending, _Client}, _Mechanisms, #state{user = User}) ->
    bad(authentication_sasl, method_changed_mid_exchange, User);
sasl(_Sasl, Mechanisms, #state{user = User} = State) ->
    {Mechanism, Binding} = mechanism(Mechanisms, State),
    Opts = (State#state.scram_opts)#{channel_binding => Binding},
    {Message, Client} = minato_scram:client_first(User, Opts),
    {send, {sasl_initial_response, Mechanism, Message}, State#state{sasl = {pending, Client}}}.

-spec sasl_continue(sasl(), binary(), state()) -> step().
sasl_continue({pending, Client}, Data, State) ->
    Password = password(State, authentication_sasl_continue),
    {Message, Next} = minato_scram:client_final(Data, Password, Client),
    {send, {sasl_response, Message}, State#state{sasl = {pending, Next}}};
sasl_continue(_Sasl, _Data, #state{user = User}) ->
    bad(authentication_sasl_continue, no_sasl_exchange_in_progress, User).

-spec sasl_final(sasl(), binary(), state()) -> step().
sasl_final({pending, Client}, Data, State) ->
    ok = minato_scram:server_final(Data, Client),
    {continue, State#state{sasl = verified}};
sasl_final(_Sasl, _Data, #state{user = User}) ->
    bad(authentication_sasl_final, no_sasl_exchange_in_progress, User).

-spec mechanism([binary()], state()) -> {binary(), minato_scram:binding()}.
mechanism(Mechanisms, #state{binding = require, binding_data = Hash} = State) when
    is_binary(Hash)
->
    case lists:member(?SCRAM_SHA_256_PLUS, Mechanisms) of
        true -> {?SCRAM_SHA_256_PLUS, {tls_server_end_point, Hash}};
        false -> unbound(Mechanisms, State)
    end;
mechanism(Mechanisms, #state{binding = require} = State) ->
    unbound(Mechanisms, State);
mechanism(Mechanisms, State) ->
    Offered = lists:member(?SCRAM_SHA_256_PLUS, Mechanisms),
    case bindable(State) of
        {ok, Hash} when Offered ->
            {?SCRAM_SHA_256_PLUS, {tls_server_end_point, Hash}};
        {ok, _Hash} ->
            plain(Mechanisms, State, unoffered);
        none ->
            plain(Mechanisms, State, none)
    end.

-spec unbound([binary()], state()) -> no_return().
unbound(Mechanisms, #state{user = User}) ->
    bad(authentication_sasl, {channel_binding_not_offered, Mechanisms}, User).

-spec plain([binary()], state(), minato_scram:binding()) -> {binary(), minato_scram:binding()}.
plain(Mechanisms, #state{user = User}, Binding) ->
    case lists:member(?SCRAM_SHA_256, Mechanisms) of
        true -> {?SCRAM_SHA_256, Binding};
        false -> bad(authentication_sasl, {no_supported_mechanism, Mechanisms}, User)
    end.

-spec bindable(state()) -> {ok, binary()} | none.
bindable(#state{binding = disable}) -> none;
bindable(#state{binding_data = undefined}) -> none;
bindable(#state{binding_data = Hash}) -> {ok, Hash}.

-spec password(state(), atom()) -> binary().
password(#state{password = undefined, user = User}, Message) ->
    bad(Message, password_required, User);
password(#state{password = Password}, _Message) ->
    Password.

-spec md5_digest(binary(), binary(), binary()) -> binary().
md5_digest(User, Password, Salt) ->
    Inner = binary:encode_hex(crypto:hash(md5, <<Password/binary, User/binary>>), lowercase),
    Outer = binary:encode_hex(crypto:hash(md5, <<Inner/binary, Salt/binary>>), lowercase),
    <<"md5", Outer/binary>>.

-spec bad(term(), term(), term()) -> no_return().
bad(Message, Reason, Data) ->
    error({minato_auth, #{message => Message, reason => Reason, data => Data}}).
