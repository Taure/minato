-module(minato_secret).
-moduledoc false.

%% The password and the TLS options are kept as closures, which print as
%% `#Fun<...>`, so a child spec, a crash report, a stacktrace or a process state
%% that holds the connection options does not show them. This is hygiene for
%% logs and reports, not a boundary: code running on the node can read a
%% closure's environment with `erlang:fun_info/2`.
%%
%% minato never calls a closure it made. A hot upgrade that changes this module
%% and purges the old version leaves every such closure raising `badfun` when
%% called, while its environment can still be read. A fun from anywhere else is
%% the caller's own and is called.

-export([seal_options/1, opened/1, connection/1, revealed/1, inner/1, password/1]).

%% Settings that are numbers or atoms by definition and say nothing secret. They
%% stay readable in a child spec, which is where somebody looks to see why a
%% pool did not start. Everything else beside `connection`, a `password` put
%% at the wrong level, a key spelt wrong, a value of a kind nobody expected, is
%% sealed, because the options are refused at start and the supervisor prints
%% them when they are.
-define(PLAIN, [size, min_size, max_age, max_idle, disconnected]).

-spec seal_options(dynamic()) -> dynamic().
seal_options(#{connection := #{} = Connection} = Opts) ->
    maps:map(fun outer/2, Opts#{connection => connection(Connection)});
seal_options(Opts) ->
    closure(Opts).

%% What `seal_options/1` sealed, opened again by the process it was meant for.
%% The connection stays sealed: it is opened one secret at a time, when used.
-spec opened(dynamic()) -> dynamic().
opened(#{} = Opts) ->
    maps:map(fun(_Key, Value) -> inner(Value) end, Opts);
opened(Opts) ->
    inner(Opts).

-spec outer(term(), dynamic()) -> dynamic().
outer(connection, Connection) ->
    Connection;
outer(Key, Value) when is_integer(Value); is_atom(Value) ->
    case lists:member(Key, ?PLAIN) of
        true -> Value;
        false -> closure(Value)
    end;
outer(_Key, Value) ->
    closure(Value).

-spec connection(minato_conn:opts()) -> minato_conn:opts().
connection(Connection) ->
    maps:map(fun sealed/2, Connection).

-spec revealed(dynamic()) -> dynamic().
revealed(Sealed) when is_function(Sealed, 0) ->
    case erlang:fun_info(Sealed, module) of
        {module, ?MODULE} ->
            {env, [Secret]} = erlang:fun_info(Sealed, env),
            Secret;
        {module, _Caller} ->
            Sealed()
    end;
revealed(Secret) ->
    Secret.

%% What a closure of this module holds, without calling a fun of anybody else's:
%% for looking at a value rather than using it.
-spec inner(dynamic()) -> dynamic().
inner(Sealed) when is_function(Sealed, 0) ->
    case erlang:fun_info(Sealed, module) of
        {module, ?MODULE} ->
            {env, [Secret]} = erlang:fun_info(Sealed, env),
            Secret;
        {module, _Caller} ->
            Sealed
    end;
inner(Value) ->
    Value.

%% The password as authentication needs it. A fun of the caller's may answer
%% with a string, which is converted here as a sealed one is, and anything that
%% is not text raises without the value.
-spec password(dynamic()) -> binary().
password(Sealed) ->
    case revealed(Sealed) of
        Password when is_binary(Password) -> Password;
        Password when is_list(Password) -> text(Password);
        _NotText -> not_text()
    end.

%% A password of any kind is sealed, a fun of the caller's apart, and so is a
%% key minato does not know: `passwd` or `pass` is somebody's password under a
%% name the validation is about to refuse, and the refusal is printed. A
%% password is not converted here: one that is not text is refused by name when
%% it is used, rather than taking the supervisor down with it.
-spec sealed(term(), dynamic()) -> dynamic().
sealed(password, Password) when is_function(Password, 0) ->
    Password;
sealed(password, Password) ->
    closure(Password);
sealed(ssl_options, Options) ->
    closure(Options);
sealed(Key, Value) ->
    case lists:member(Key, minato_conn:options()) of
        true -> Value;
        false -> closure(Value)
    end.

%% A password given as a string is turned into the binary the authentication
%% code expects here, where a failure can be reported without the password.
-spec text(list()) -> binary().
text(Password) ->
    try unicode:characters_to_binary(Password) of
        Text when is_binary(Text) -> Text;
        _NotText -> not_text()
    catch
        error:_NotText -> not_text()
    end.

-spec not_text() -> no_return().
not_text() ->
    error({minato_conn, #{message => password, reason => not_text, data => undefined}}).

%% Sealing what is already sealed would hide the secret one closure deeper than
%% `revealed/1` looks, so options sealed for the child spec and sealed again by
%% the process are sealed once.
-spec closure(term()) -> fun(() -> term()).
closure(Sealed) when is_function(Sealed, 0) ->
    case erlang:fun_info(Sealed, module) of
        {module, ?MODULE} -> Sealed;
        {module, _Caller} -> fun() -> Sealed end
    end;
closure(Secret) ->
    fun() -> Secret end.
