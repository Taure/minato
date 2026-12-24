-module(minato_pool_lending_tests).
-moduledoc false.

-include_lib("eunit/include/eunit.hrl").
-include_lib("proctor/include/wait.hrl").

-define(POOL, minato_pool_lending_tests).

-define(READY, [
    authentication_ok,
    {parameter_status, ~"server_version", ~"17.4"},
    {backend_key_data, 4242, 777},
    {ready_for_query, idle}
]).

%% Idle connections as the pool keeps them, newest first, each given back at the
%% time it is named after.
-spec idle([integer()]) -> dynamic().
idle(Times) ->
    [{{conn, Since}, Since, []} || Since <- Times].

lent(Times, Now) ->
    {{Conn, _Since, _Expected}, Rest} = minato_pool:rested(idle(Times), Now),
    {Conn, [Kept || {Kept, _KeptSince, _KeptExpected} <- Rest]}.

closed(Times, Now, MaxIdle, Floor) ->
    {Kept, Stale} = minato_pool:stale(idle(Times), Now, MaxIdle, Floor),
    {[Conn || {Conn, _Since, _Expected} <- Kept], Stale}.

the_newest_connection_is_lent_once_it_has_rested_test() ->
    ?assertEqual({{conn, 30}, [{conn, 20}, {conn, 10}]}, lent([30, 20, 10], 2030)).

a_connection_still_being_reset_is_passed_over_for_one_that_has_rested_test() ->
    ?assertEqual({{conn, 20}, [{conn, 30}, {conn, 10}]}, lent([30, 20, 10], 2025)).

the_newest_of_those_that_have_rested_is_lent_test() ->
    ?assertEqual(
        {{conn, 20}, [{conn, 40}, {conn, 30}, {conn, 10}]}, lent([40, 30, 20, 10], 2025)
    ).

when_none_has_rested_the_one_that_has_waited_longest_is_lent_test() ->
    ?assertEqual({{conn, 10}, [{conn, 30}, {conn, 20}]}, lent([30, 20, 10], 2005)).

a_single_connection_is_lent_whether_or_not_it_has_rested_test() ->
    ?assertEqual({{conn, 30}, []}, lent([30], 2005)),
    ?assertEqual({{conn, 30}, []}, lent([30], 2040)).

a_connection_has_rested_two_milliseconds_after_it_came_back_test() ->
    ?assertEqual({{conn, 8000}, [{conn, 1000}]}, lent([8000, 1000], 10000)),
    ?assertEqual({{conn, 1000}, [{conn, 8001}]}, lent([8001, 1000], 10000)).

a_connection_idle_for_max_idle_is_kept_test() ->
    ?assertEqual({[{conn, 9000}, {conn, 0}], []}, closed([9000, 0], 1000000, 1000, 0)).

a_connection_idle_for_longer_than_max_idle_is_closed_test() ->
    ?assertEqual({[{conn, 9000}], [{conn, -1}]}, closed([9000, -1], 1000000, 1000, 0)).

the_floor_is_kept_whatever_its_age_test() ->
    ?assertEqual({[{conn, -1}], [{conn, -2}]}, closed([-1, -2], 1000000, 1000, 1)).

%% A pool against a server that answers every reset, with both its connections
%% given back: the one past `max_idle` is closed, and its server told so, and
%% the floor kept. The server reads the `Terminate` from its socket in its own
%% time, which on a loaded Windows runner can take longer than `received/1`
%% waits for quiet.
a_connection_given_back_is_closed_once_max_idle_has_passed_test_() ->
    {timeout, 30, fun() ->
        {Pool, Server} = grown(1),
        try
            timer:sleep(20),
            Pool ! sweep,
            ?assertMatch(#{idle := 1}, minato:stats(?POOL)),
            Closed = ?wait_match(
                [_ | _], [terminate || terminate <- minato_backend_server:received(Server, 50)]
            ),
            ?assertEqual([terminate], Closed),
            ?assertEqual([], [terminate || terminate <- minato_backend_server:received(Server)])
        after
            stopped(Server)
        end
    end}.

%% A code change stamps every idle connection with the time of the change, so
%% stamps an older version made, in another unit, are not read in this one.
a_code_change_stamps_the_idle_connections_afresh_test_() ->
    {timeout, 30, fun() ->
        {Pool, Server} = grown(60000),
        try
            Before = erlang:monotonic_time(microsecond),
            {ok, Changed} = minato_pool:code_change(previous, held(Pool), []),
            After = erlang:monotonic_time(microsecond),
            Stamps = stamps(Changed),
            ?assertEqual(2, length(Stamps)),
            ?assert(lists:all(fun(Since) -> Since >= Before andalso Since =< After end, Stamps))
        after
            stopped(Server)
        end
    end}.

grown(MaxIdle) ->
    {ok, _Started} = application:ensure_all_started(minato),
    _ = minato:stop_pool(?POOL),
    Server = minato_backend_server:start(script()),
    {ok, _Pid} = minato_owned:pool(?POOL, #{
        size => 2,
        min_size => 1,
        max_idle => MaxIdle,
        connection => #{
            host => "127.0.0.1",
            port => minato_backend_server:port(Server),
            user => ~"minato",
            timeout => 1000
        }
    }),
    {ok, One} = minato_pool:checkout(?POOL, 1000),
    {ok, Two} = minato_pool:checkout(?POOL, 1000),
    ok = minato_pool:checkin(?POOL, One),
    ok = minato_pool:checkin(?POOL, Two),
    ?assertMatch(#{idle := 2}, minato:stats(?POOL)),
    {whereis(?POOL), Server}.

script() ->
    [?READY | lists:duplicate(8, {reply, {minato_pool_growth_tests, answered}})].

stopped(Server) ->
    ok = minato:stop_pool(?POOL),
    minato_backend_server:stop(Server).

held(Pool) ->
    sys:get_state(Pool).

%% The idle stamps in the pool's state, found as the one field that is a list
%% of `{Conn, Since, Expected}`.
stamps(State) ->
    [
        Since
     || [{_Conn, _, Expected} | _] = Idle <- tuple_to_list(State),
        is_list(Expected),
        {_Held, Since, _Kept} <- Idle
    ].
