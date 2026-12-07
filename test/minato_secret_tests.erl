-module(minato_secret_tests).
-moduledoc """
A password given as a binary reaches no log, child spec or process status.

The pools point at a port nothing listens on, so nothing here needs a server:
what is under test is what the supervisor and the pool print, not a login.
""".

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").

-export([log/2]).

-define(PROBE, ~"s3cr3t-minato-probe").
-define(POOL, minato_secret_tests_pool).
-define(LISTENER, minato_secret_tests_listener).
-define(HANDLER, minato_secret_tests).

-doc false.
-spec log(logger:log_event(), logger:handler_config()) -> ok.
log(Event, #{config := #{pid := Pid}}) when is_pid(Pid) ->
    Pid ! {logged, Event},
    ok.

starting_a_pool_at_debug_level_logs_no_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    Logged = captured(fun() ->
        {ok, _Pid} = minato:start_pool(?POOL, pool()),
        ok = minato:stop_pool(?POOL)
    end),
    ?assertNotEqual([], Logged),
    ?assertEqual([], leaking(Logged)).

starting_a_listener_at_debug_level_logs_no_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    Logged = captured(fun() ->
        {ok, _Pid} = minato:start_listener(?LISTENER, #{connection => connection()}),
        ok = minato:stop_listener(?LISTENER)
    end),
    ?assertNotEqual([], Logged),
    ?assertEqual([], leaking(Logged)).

the_supervisor_status_holds_no_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    {ok, _Pid} = minato:start_pool(?POOL, pool()),
    try
        ?assertNot(holds(sys:get_status(minato_sup))),
        ?assertNot(holds(supervisor:get_childspec(minato_sup, ?POOL)))
    after
        ok = minato:stop_pool(?POOL)
    end.

the_pool_status_holds_no_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    {ok, _Pid} = minato:start_pool(?POOL, pool()),
    try
        ?assertNot(holds(sys:get_status(?POOL)))
    after
        ok = minato:stop_pool(?POOL)
    end.

a_pool_that_is_killed_is_restarted_without_logging_the_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    {ok, Pid} = minato:start_pool(?POOL, pool()),
    try
        Logged = captured(fun() -> restarted(Pid, kill) end),
        ?assertNotEqual([], Logged),
        ?assertEqual([], leaking(Logged))
    after
        ok = minato:stop_pool(?POOL)
    end.

a_pool_that_crashes_is_reported_without_the_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    {ok, Pid} = minato:start_pool(?POOL, pool()),
    try
        Logged = captured(fun() -> restarted(Pid, crash_probe) end),
        ?assert(lists:any(fun crash_report/1, Logged)),
        ?assertEqual([], leaking(Logged))
    after
        ok = minato:stop_pool(?POOL)
    end.

a_pool_declared_in_the_environment_holds_no_password_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    ok = application:stop(minato),
    ok = application:set_env(minato, pools, #{?POOL => pool()}),
    try
        Logged = captured(fun() -> {ok, _Restarted} = application:ensure_all_started(minato) end),
        ?assertNotEqual([], Logged),
        ?assertEqual([], leaking(Logged)),
        ?assertNot(holds(sys:get_status(minato_sup)))
    after
        ok = application:stop(minato),
        ok = application:unset_env(minato, pools)
    end.

tls_key_material_reaches_no_log_or_status_test() ->
    {ok, _Started} = application:ensure_all_started(minato),
    Key = key(),
    Connection = (connection())#{ssl => true, ssl_options => tls_secrets(Key)},
    Logged = captured(fun() ->
        {ok, _Pid} = minato:start_pool(?POOL, #{size => 1, min_size => 0, connection => Connection})
    end),
    try
        {ok, Spec} = supervisor:get_childspec(minato_sup, ?POOL),
        ?assert(holds(tls_secrets(Key), {der, Key})),
        [
            ?assertNot(holds(Term, Secret))
         || Term <- [Spec, sys:get_status(?POOL), Logged], Secret <- secrets(Key)
        ],
        ?assertEqual([], [
            Event
         || Event <- Logged, Secret <- secrets(Key), holds(formatted(Event), Secret)
        ]),
        #{start := {minato_pool, start_link, [?POOL, #{connection := Sealed}]}} = Spec,
        #{password := Password, ssl_options := Options} = Sealed,
        ?assertEqual(?PROBE, minato_secret:revealed(Password)),
        ?assertEqual(tls_secrets(Key), minato_secret:revealed(Options))
    after
        ok = minato:stop_pool(?POOL)
    end.

a_pool_started_directly_holds_no_secret_test() ->
    Key = key(),
    Connection = (connection())#{ssl => true, ssl_options => tls_secrets(Key)},
    {ok, Pid} = linked(fun() ->
        minato_pool:start_link(?POOL, #{size => 1, min_size => 0, connection => Connection})
    end),
    try
        Status = sys:get_status(Pid),
        ?assertEqual([], [Secret || Secret <- secrets(Key), holds(Status, Secret)])
    after
        ok = gen_server:stop(Pid)
    end.

a_listener_started_directly_holds_no_secret_test() ->
    Key = key(),
    Connection = (connection())#{ssl => true, ssl_options => tls_secrets(Key)},
    {ok, Pid} = linked(fun() ->
        minato_listener:start_link(?LISTENER, #{connection => Connection})
    end),
    try
        Status = sys:get_status(Pid),
        ?assertEqual([], [Secret || Secret <- secrets(Key), holds(Status, Secret)])
    after
        ok = gen_server:stop(Pid)
    end.

linked(Start) ->
    Trapping = process_flag(trap_exit, true),
    try
        Start()
    after
        process_flag(trap_exit, Trapping)
    end.

the_password_is_revealed_as_a_binary_test_() ->
    Sealed = maps:get(password, minato_secret:connection(#{user => ~"u", password => ?PROBE})),
    [
        ?_assertEqual(?PROBE, minato_secret:password(?PROBE)),
        ?_assertEqual(?PROBE, minato_secret:password(binary_to_list(?PROBE))),
        ?_assertEqual(?PROBE, minato_secret:password(Sealed)),
        ?_assertEqual(?PROBE, minato_secret:password(fun probe_text/0)),
        ?_assertError(
            {minato_conn, #{reason := not_text, data := undefined}}, minato_secret:password(42)
        ),
        ?_assertError(
            {minato_conn, #{reason := not_text}}, minato_secret:password([16#110000])
        )
    ].

probe_text() ->
    binary_to_list(?PROBE).

a_password_is_read_from_where_it_is_named_test_() ->
    Path = scratch("minato_secret_tests"),
    {setup,
        fun() ->
            ok = filelib:ensure_dir(Path),
            true = os:putenv("MINATO_SECRET_TESTS_PASSWORD", binary_to_list(?PROBE)),
            true = os:unsetenv("MINATO_SECRET_TESTS_UNSET")
        end,
        fun(_Set) ->
            true = os:unsetenv("MINATO_SECRET_TESTS_PASSWORD"),
            true = os:unsetenv("MINATO_SECRET_TESTS_EMPTY"),
            [file:delete(Path ++ Suffix) || Suffix <- ["-lf", "-crlf", "-bare", "-two", "-empty"]]
        end,
        fun(_Set) ->
            Written = fun(Suffix, Contents) ->
                ok = file:write_file(Path ++ Suffix, Contents),
                Path ++ Suffix
            end,
            [
                ?_assertEqual(
                    ?PROBE, minato_secret:password({env, "MINATO_SECRET_TESTS_PASSWORD"})
                ),
                ?_assertEqual(
                    ?PROBE, minato_secret:password(sealed({env, "MINATO_SECRET_TESTS_PASSWORD"}))
                ),
                ?_assertEqual(
                    ?PROBE, minato_secret:password({file, Written("-lf", <<?PROBE/binary, "\n">>)})
                ),
                ?_assertEqual(
                    ?PROBE,
                    minato_secret:password({file, Written("-crlf", <<?PROBE/binary, "\r\n">>)})
                ),
                ?_assertEqual(?PROBE, minato_secret:password({file, Written("-bare", ?PROBE)})),
                ?_assertEqual(
                    <<?PROBE/binary, "\n">>,
                    minato_secret:password(
                        {file, list_to_binary(Written("-two", <<?PROBE/binary, "\n\n">>))}
                    )
                ),
                ?_assertError(
                    {minato_conn, #{reason := {password_unavailable, {file, _Dir, directory}}}},
                    minato_secret:password({file, filename:dirname(Path)})
                ),
                ?_test(begin
                    Target = Written("-bare", ?PROBE),
                    Link = Path ++ "-link",
                    _ = file:delete(Link),
                    ok = file:make_symlink(Target, Link),
                    ?assertEqual(?PROBE, minato_secret:password({file, Link})),
                    ok = file:delete(Link)
                end),
                ?_assertError(
                    {minato_conn, #{reason := {password_unavailable, {file, _Empty, empty}}}},
                    minato_secret:password({file, Written("-empty", ~"\n")})
                ),
                ?_test(begin
                    true = os:putenv("MINATO_SECRET_TESTS_EMPTY", ""),
                    ?assertError(
                        {minato_conn, #{
                            reason := {password_unavailable, {env, "MINATO_SECRET_TESTS_EMPTY"}}
                        }},
                        minato_secret:password({env, "MINATO_SECRET_TESTS_EMPTY"})
                    )
                end),
                ?_assertError(
                    {minato_conn, #{
                        reason := {password_unavailable, {env, "MINATO_SECRET_TESTS_UNSET"}},
                        data := undefined
                    }},
                    minato_secret:password({env, "MINATO_SECRET_TESTS_UNSET"})
                ),
                ?_assertError(
                    {minato_conn, #{
                        reason := {password_unavailable, {file, "/nonexistent/x", enoent}}
                    }},
                    minato_secret:password({file, "/nonexistent/x"})
                )
            ]
        end}.

scratch(Name) ->
    filename:join(filename:basedir(user_cache, "minato"), Name).

sealed(Password) ->
    maps:get(password, minato_secret:connection(#{user => ~"u", password => Password})).

a_reference_is_told_apart_from_a_password_test_() ->
    [
        ?_assertEqual(true, minato_secret:reference({env, "PGPASSWORD"})),
        ?_assertEqual(false, minato_secret:reference({env, ""})),
        ?_assertEqual(false, minato_secret:reference({env, ~"PGPASSWORD"})),
        ?_assertEqual(false, minato_secret:reference({env, "PG=PASSWORD"})),
        ?_assertEqual(false, minato_secret:reference({env, "PG\0PASSWORD"})),
        ?_assertEqual(false, minato_secret:reference({env, ["PG", ~"PASSWORD"]})),
        ?_assertEqual(false, minato_secret:reference({file, ~"/run/\0db"})),
        ?_assertEqual(false, minato_secret:reference({file, minato})),
        ?_assertEqual(true, minato_secret:reference({file, "/run/secrets/db"})),
        ?_assertEqual(true, minato_secret:reference({file, ~"/run/secrets/db"})),
        ?_assertEqual(false, minato_secret:reference({file, ""})),
        ?_assertEqual(false, minato_secret:reference({file, ~""})),
        ?_assertEqual(false, minato_secret:reference({file, 42})),
        ?_assertEqual(not_a_reference, minato_secret:reference(?PROBE)),
        ?_assertEqual(not_a_reference, minato_secret:reference({vault, "db"}))
    ].

a_password_given_as_a_fun_is_kept_as_given_test() ->
    Given = fun probe_password/0,
    Connection = #{user => ~"u", password => Given},
    ?assertEqual(Connection, minato_secret:connection(Connection)),
    ?assertEqual(?PROBE, minato_secret:revealed(Given)).

a_password_given_as_a_string_is_sealed_and_read_as_its_binary_test() ->
    Text = binary_to_list(?PROBE),
    Connection = #{user => ~"u", password => Text},
    #{connection := #{password := Password}} = minato_secret:seal_options(#{
        connection => Connection
    }),
    ?assert(is_function(Password, 0)),
    ?assertEqual(?PROBE, minato_secret:password(Password)).

%% Converted where it is used rather than where it is sealed, which is inside the
%% supervisor, and refused there without the value if it is not text.
a_password_that_is_not_text_is_refused_without_echoing_it_test() ->
    [
        begin
            #{connection := #{password := Sealed}} = minato_secret:seal_options(#{
                connection => #{user => ~"u", password => NotText}
            }),
            {Class, Reason, Stacktrace} =
                try minato_secret:password(Sealed) of
                    Returned -> {returned, Returned, []}
                catch
                    C:R:S -> {C, R, S}
                end,
            ?assertMatch({error, {minato_conn, #{reason := not_text}}}, {Class, Reason}),
            ?assertNot(holds({Reason, Stacktrace}))
        end
     || NotText <- [binary_to_list(?PROBE) ++ [16#110000], binary_to_list(?PROBE) ++ [nope]]
    ].

a_password_of_any_kind_is_sealed_test_() ->
    [
        ?_assert(
            is_function(
                maps:get(password, minato_secret:connection(#{user => ~"u", password => Given})), 0
            )
        )
     || Given <- not_passwords()
    ].

a_key_minato_does_not_know_is_sealed_test() ->
    #{passwd := Sealed, user := User} = minato_secret:connection(misspelt()),
    ?assertEqual(~"u", User),
    ?assert(is_function(Sealed, 0)),
    ?assertEqual(?PROBE, minato_secret:inner(Sealed)).

%% Each is refused at start, and a supervisor prints the options of a child it
%% could not start.
options_of_any_other_shape_are_sealed_whole_or_by_key_test_() ->
    [
        ?_test(begin
            Sealed = minato_secret:seal_options(Opts),
            ?assertNot(holds(Sealed)),
            ?assertEqual(Opts, unsealed(minato_secret:opened(Sealed)))
        end)
     || Opts <- misshapen()
    ].

the_settings_of_a_pool_stay_readable_test() ->
    Opts = #{
        size => 3, min_size => 1, max_idle => infinity, disconnected => fail, connection => #{}
    },
    ?assertEqual(Opts, minato_secret:seal_options(Opts)).

a_misshapen_pool_in_the_environment_fails_at_boot_without_logging_the_password_test_() ->
    {timeout, 60, fun() ->
        [booted_without_leaking(pools, Opts) || Opts <- misshapen()]
    end}.

a_misshapen_listener_in_the_environment_fails_at_boot_without_logging_the_password_test() ->
    booted_without_leaking(listeners, #{
        connection => maps:remove(password, connection()), password => ?PROBE
    }).

a_misshapen_pool_is_refused_for_the_reason_it_always_was_test_() ->
    [?_test(refused(Opts, Reason)) || {Opts, Reason} <- refused()].

%% Asked when the pool starts, so it does not start and retry a password that
%% can never work.
a_pool_with_a_password_that_is_not_text_does_not_start_test_() ->
    [
        ?_test(
            refused(
                #{connection => (connection())#{password => NotText}}, {invalid_option, password}
            )
        )
     || NotText <- [binary_to_list(?PROBE) ++ [16#110000], binary_to_list(?PROBE) ++ [nope]]
    ].

a_caller_fun_for_tls_options_is_kept_as_given_test() ->
    Options = fun() -> [{verify, verify_none}] end,
    Connection = #{user => ~"u", ssl => true, ssl_options => Options},
    #{connection := Sealed} = minato_secret:seal_options(#{connection => Connection}),
    ?assertEqual(Connection, Sealed).

a_key_that_is_not_an_atom_seals_the_options_whole_test_() ->
    Plain = maps:remove(password, connection()),
    [
        ?_assert(is_function(minato_secret:seal_options(Opts), 0))
     || Opts <- [
            #{connection => Plain#{?PROBE => password}}, #{connection => Plain, ?PROBE => size}
        ]
    ].

the_tls_options_are_sealed_whole_test() ->
    Options = [{verify, verify_none}],
    #{ssl_options := Sealed} = minato_secret:connection(#{user => ~"u", ssl_options => Options}),
    ?assert(is_function(Sealed, 0)),
    ?assertEqual(Options, minato_secret:revealed(Sealed)).

options_without_secrets_are_unchanged_test() ->
    Connection = #{user => ~"u", ssl => true, host => "db"},
    ?assertEqual(Connection, minato_secret:connection(Connection)),
    ?assertEqual(not_sealed, minato_secret:revealed(not_sealed)).

sealing_twice_seals_once_test() ->
    Options = [{verify, verify_none}],
    Once = minato_secret:connection(#{user => ~"u", ssl_options => Options, password => ?PROBE}),
    Twice = minato_secret:connection(Once),
    ?assertEqual(Options, minato_secret:revealed(maps:get(ssl_options, Twice))),
    ?assertEqual(?PROBE, minato_secret:password(maps:get(password, Twice))).

-spec not_passwords() -> [dynamic()].
not_passwords() ->
    [binary_to_atom(?PROBE), {?PROBE}, [?PROBE], 42].

%% Each of `misshapen/0` with the reason the pool has always refused it for.
-spec refused() -> [{dynamic(), term()}].
refused() ->
    lists:zip(misshapen(), [
        invalid_connection,
        {invalid_option, password},
        {invalid_option, passwd},
        invalid_opts,
        {invalid_option, password},
        {invalid_option, ssl_options},
        {invalid_option, password},
        {invalid_option, not_an_atom}
    ]).

%% Options as they arrive from a configuration file, which no type describes.
-spec misspelt() -> dynamic().
misspelt() ->
    #{user => ~"u", passwd => ?PROBE}.

-spec misshapen() -> [dynamic()].
misshapen() ->
    Plain = maps:remove(password, connection()),
    [
        #{connection => [{user, ~"u"}, {password, ?PROBE}]},
        #{connection => Plain, password => ?PROBE},
        #{connection => Plain#{passwd => ?PROBE}},
        [{connection, connection()}],
        #{connection => Plain#{password => binary_to_atom(?PROBE)}},
        #{connection => Plain#{ssl_options => #{password => ?PROBE}}},
        #{connection => Plain, password => binary_to_atom(?PROBE)},
        #{connection => Plain#{?PROBE => password}}
    ].

refused(Opts, Reason) ->
    {ok, _Started} = application:ensure_all_started(minato),
    try
        ?assertEqual({error, Reason}, minato:start_pool(?POOL, Opts))
    after
        ok = application:stop(minato)
    end.

%% The connection is opened a key at a time by whatever uses it.
unsealed(#{connection := #{} = Connection} = Opts) ->
    Opts#{connection := maps:map(fun(_Key, Value) -> minato_secret:inner(Value) end, Connection)};
unsealed(Opts) ->
    Opts.

booted_without_leaking(Key, Opts) ->
    {ok, _Started} = application:ensure_all_started(minato),
    ok = application:stop(minato),
    ok = application:set_env(minato, Key, #{?POOL => Opts}),
    try
        Logged = captured(fun() ->
            ?assertMatch({error, _}, application:ensure_all_started(minato))
        end),
        ?assertNotEqual([], Logged),
        ?assertEqual([], leaking(Logged))
    after
        _ = application:stop(minato),
        ok = application:unset_env(minato, Key)
    end.

probe_password() ->
    ?PROBE.

tls_secrets(Key) ->
    [
        {key, {'RSAPrivateKey', Key}},
        {certs_keys, [#{key => {'RSAPrivateKey', Key}, password => ?PROBE}]},
        {password, ?PROBE},
        {verify, verify_none}
    ].

secrets(Key) ->
    [?PROBE, {der, Key}].

%% minato refuses a key that does not decode before anything prints it, so the
%% key looked for has to be a real one.
key() ->
    public_key:der_encode('RSAPrivateKey', public_key:generate_key({rsa, 1024, 65537})).

restarted(Pid, kill) ->
    Monitor = erlang:monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Monitor, process, Pid, _} -> ok
    end,
    wait_for_restart(Pid, 50);
restarted(Pid, Reason) ->
    ok = sys:terminate(Pid, Reason),
    wait_for_restart(Pid, 50).

wait_for_restart(_Old, 0) ->
    error(not_restarted);
wait_for_restart(Old, Tries) ->
    case whereis(?POOL) of
        New when is_pid(New), New =/= Old ->
            ok;
        _NotYet ->
            timer:sleep(20),
            wait_for_restart(Old, Tries - 1)
    end.

captured(Run) ->
    #{level := Level} = logger:get_primary_config(),
    ok = logger:set_primary_config(level, debug),
    ok = logger:add_handler(?HANDLER, ?MODULE, #{level => all, config => #{pid => self()}}),
    try
        Run(),
        timer:sleep(100)
    after
        _ = logger:remove_handler(?HANDLER),
        ok = logger:set_primary_config(level, Level)
    end,
    drained([]).

drained(Logged) ->
    receive
        {logged, Event} -> drained([Event | Logged])
    after 0 -> lists:reverse(Logged)
    end.

leaking(Logged) ->
    [Event || Event <- Logged, holds(Event) orelse holds(formatted(Event))].

formatted(Event) ->
    logger_formatter:format(Event, #{single_line => true, max_size => unlimited, depth => unlimited}).

crash_report(#{msg := {report, #{label := {gen_server, terminate}}}}) -> true;
crash_report(#{msg := {report, #{label := {proc_lib, crash}}}}) -> true;
crash_report(_Event) -> false.

holds(Term) ->
    holds(Term, ?PROBE).

%% The private exponent, which no certificate holds, looked for as the bytes of
%% the DER and as the integer of a decoded key.
holds(Term, {der, Der}) ->
    #'RSAPrivateKey'{privateExponent = Exponent} = public_key:der_decode('RSAPrivateKey', Der),
    Part = binary:part(binary:encode_unsigned(Exponent), 10, 24),
    Bytes = string:join([integer_to_list(Byte) || <<Byte>> <= Part], ","),
    Printed = io_lib:format("~0tp", [Term]),
    string:find(Printed, Bytes) =/= nomatch orelse
        string:find(Printed, integer_to_list(Exponent)) =/= nomatch;
holds(Term, Secret) ->
    string:find(io_lib:format("~0tp", [Term]), binary_to_list(Secret)) =/= nomatch.

pool() ->
    #{size => 1, min_size => 0, connection => connection()}.

connection() ->
    #{
        host => "127.0.0.1",
        port => 1,
        user => ~"u",
        password => ?PROBE,
        database => ~"d",
        connect_timeout => 100
    }.
