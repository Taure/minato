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

-include_lib("kernel/include/file.hrl").

-export([
    seal_options/1, opened/1, connection/1, revealed/1, inner/1, password/1, reference/1, text/1
]).

%% Beside `connection` only the pool's own settings, as numbers or atoms, stay
%% readable in a child spec, which is where somebody looks to see why a pool did
%% not start. Everything else, a `password` put at the wrong level, a key spelt
%% wrong, a value of a kind nobody expected, is sealed, because the options are
%% refused at start and the supervisor prints them when they are. So are options
%% with a key that is not an atom anywhere: a map read from a file of secrets the
%% wrong way round has them as its keys, and only a value can be sealed.
-spec seal_options(dynamic()) -> dynamic().
seal_options(#{connection := #{} = Connection} = Opts) ->
    case atoms(maps:keys(Opts)) andalso atoms(maps:keys(Connection)) of
        true -> maps:map(fun outer/2, Opts#{connection => connection(Connection)});
        false -> closure(Opts)
    end;
seal_options(Opts) ->
    closure(Opts).

-spec atoms([term()]) -> boolean().
atoms(Keys) ->
    lists:all(fun erlang:is_atom/1, Keys).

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
    case lists:member(Key, minato_pool:options()) of
        true -> Value;
        false -> closure(Value)
    end;
outer(_Key, Value) ->
    closure(Value).

-spec connection(dynamic()) -> dynamic().
connection(Connection) ->
    maps:map(fun sealed/2, Connection).

-spec revealed(dynamic()) -> dynamic().
revealed(Sealed) ->
    case ours(Sealed) of
        true -> inner(Sealed);
        false when is_function(Sealed, 0) -> Sealed();
        false -> Sealed
    end.

%% What a closure of this module holds, without calling a fun of anybody else's:
%% for looking at a value rather than using it.
-spec inner(dynamic()) -> dynamic().
inner(Sealed) ->
    case ours(Sealed) of
        true -> held(erlang:fun_info(Sealed, env));
        false -> Sealed
    end.

%% A closure of this module holds one value. One that held more would not be
%% printed in a `badmatch`.
-spec held(term()) -> term().
held({env, [Secret]}) -> Secret;
held(_Other) -> error({minato_secret, unsealable}).

-spec ours(term()) -> boolean().
ours(Sealed) when is_function(Sealed, 0) ->
    erlang:fun_info(Sealed, module) =:= {module, ?MODULE};
ours(_Value) ->
    false.

%% The password as authentication needs it. A fun of the caller's may answer
%% with a string, which is converted here as a sealed one is, and anything that
%% is not text raises without the value. `{env, Name}` and `{file, Path}` are
%% read now, on every attempt, so a secret rotated where it lives is the one
%% the next connection uses; one that cannot be read, or is empty, raises
%% naming where it was looked for, which is not the secret.
-spec password(dynamic()) -> binary().
password(Sealed) ->
    case revealed(Sealed) of
        Password when is_binary(Password) -> Password;
        Password when is_list(Password) -> converted(Password);
        {env, Name} -> from_env(Name);
        {file, Path} -> from_file(Path);
        _NotText -> not_text()
    end.

-spec from_env(string()) -> binary().
from_env(Name) ->
    case os:getenv(Name) of
        false -> unavailable({env, Name});
        "" -> unavailable({env, Name});
        Password -> converted(Password)
    end.

%% Only a regular file is read, through any link to it: reading a FIFO or a
%% device would hold the connect for as long as nothing writes to it. A file
%% written by `echo` or an editor ends in a newline the password does not have,
%% and an empty one is a secret mounted before it was filled.
-spec from_file(file:filename_all()) -> binary().
from_file(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular}} -> read(Path);
        {ok, #file_info{type = Type}} -> unavailable({file, Path, Type});
        {error, Reason} -> unavailable({file, Path, Reason})
    end.

-spec read(file:filename_all()) -> binary().
read(Path) ->
    case file:read_file(Path) of
        {ok, Read} -> filled(Path, unterminated(Read));
        {error, Reason} -> unavailable({file, Path, Reason})
    end.

-spec filled(file:filename_all(), binary()) -> binary().
filled(Path, ~"") -> unavailable({file, Path, empty});
filled(_Path, Password) -> Password.

-spec unterminated(binary()) -> binary().
unterminated(Read) ->
    case binary:longest_common_suffix([Read, ~"\r\n"]) of
        2 -> binary:part(Read, 0, byte_size(Read) - 2);
        _Other -> unlined(Read)
    end.

-spec unlined(binary()) -> binary().
unlined(Read) ->
    case binary:longest_common_suffix([Read, ~"\n"]) of
        1 -> binary:part(Read, 0, byte_size(Read) - 1);
        0 -> Read
    end.

-spec unavailable(term()) -> no_return().
unavailable(Where) ->
    error(
        {minato_conn, #{
            message => password, reason => {password_unavailable, Where}, data => undefined
        }}
    ).

%% Whether a password is where `{env, Name}` or `{file, Path}` says to look,
%% in a shape it can be looked for in.
-spec reference(dynamic()) -> boolean() | not_a_reference.
%% `os:getenv/1` raises on a name with `=` or a null in it, and on one that is
%% not a flat string, so those are refused here rather than at every attempt.
reference({env, [_ | _] = Name}) ->
    io_lib:printable_unicode_list(Name) andalso not lists:member($=, Name);
reference({env, _Name}) ->
    false;
reference({file, Path}) when is_binary(Path) ->
    Path =/= ~"" andalso binary:match(Path, <<0>>) =:= nomatch;
reference({file, [_ | _] = Path}) ->
    io_lib:printable_unicode_list(Path);
reference({file, _Path}) ->
    false;
reference(_Password) ->
    not_a_reference.

%% A password of any kind is sealed, and `ssl_options` of any kind, a fun of the
%% caller's apart, and so is a key minato does not know or a value a key does
%% not take: `passwd` is somebody's password under a name the validation is
%% about to refuse, `ssl => [{key, Der}]` is a key under one, and the refusal is
%% printed. A password is not converted here, which is inside the
%% supervisor: whether it is text is a question `minato_conn:validate/1` asks.
-spec sealed(term(), dynamic()) -> dynamic().
sealed(Key, Fun) when (Key =:= password orelse Key =:= ssl_options), is_function(Fun, 0) ->
    Fun;
sealed(Key, Value) when Key =:= password; Key =:= ssl_options ->
    closure(Value);
sealed(Key, Value) ->
    case minato_conn:shaped(Key, Value) of
        true -> Value;
        false -> closure(Value)
    end.

%% Whether a password given as a string is one, asked without the value going
%% anywhere it could be printed from.
-spec text(dynamic()) -> boolean().
text(Password) when is_list(Password) ->
    try unicode:characters_to_binary(Password) of
        Text -> is_binary(Text)
    catch
        error:_NotText -> false
    end;
text(_NotAList) ->
    false.

-spec converted(list()) -> binary().
converted(Password) ->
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
    case ours(Sealed) of
        true -> Sealed;
        false -> fun() -> Sealed end
    end;
closure(Secret) ->
    fun() -> Secret end.
