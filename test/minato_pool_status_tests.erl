-module(minato_pool_status_tests).
-moduledoc false.

-include_lib("eunit/include/eunit.hrl").

-define(POOL, minato_pool_status_tests).

-define(READY, [
    authentication_ok,
    {parameter_status, ~"server_version", ~"17.4"},
    {backend_key_data, 4242, 777},
    {ready_for_query, idle}
]).

%% A connection given back keeps the statements it cached, keyed by their SQL,
%% and the key a cancel is sent with. Neither is in the pool's status, from its
%% idle connections or from the `sys` log of the checkin that gave it back. The
%% `sys` debug term next to it is OTP's own and is not formatted by the pool.
a_connection_given_back_shows_no_statement_and_no_cancel_key_test_() ->
    {timeout, 30, fun() ->
        {ok, _Started} = application:ensure_all_started(minato),
        _ = minato:stop_pool(?POOL),
        Server = minato_backend_server:start(script()),
        {ok, _Pid} = minato_owned:pool(?POOL, #{
            size => 1,
            min_size => 1,
            connection => #{
                password => ~"pencil",
                host => "127.0.0.1",
                port => minato_backend_server:port(Server),
                user => ~"minato",
                timeout => 1000
            }
        }),
        try
            {ok, Conn} = minato_pool:checkout(?POOL, 1000),
            ok = sys:log(?POOL, true),
            Kept = minato_conn:remember(Conn, ~"SELECT 'kept-statement'", statement),
            ok = minato_pool:checkin(?POOL, Kept),
            ?assertMatch(#{idle := 1}, minato:stats(?POOL)),
            ?assertMatch(#{idle := 1}, minato_pool:stats(?POOL, 1000)),
            {status, _Server, _Module, [_Dictionary, _Sys, _Parent, _Debug, Formatted]} =
                sys:get_status(?POOL),
            Status = lists:flatten(io_lib:format("~p", [Formatted])),
            ?assertEqual(nomatch, string:find(Status, "kept-statement")),
            ?assertEqual(nomatch, string:find(Status, "{4242,777}")),
            ?assertEqual(nomatch, string:find(Status, "password")),
            ?assertNotEqual(nomatch, string:find(Status, "server_version")),
            Message = lists:flatten(
                io_lib:format("~p", [
                    minato_pool:format_status(#{message => {checkin, self(), Kept}})
                ])
            ),
            ?assertEqual(nomatch, string:find(Message, "kept-statement")),
            ?assertNotEqual(nomatch, string:find(Message, "server_version"))
        after
            ok = minato:stop_pool(?POOL),
            minato_backend_server:stop(Server)
        end
    end}.

%% A crash report prints the mailbox without formatting it.
a_pool_keeps_its_mailbox_out_of_a_crash_report_test_() ->
    {timeout, 30, fun() ->
        {ok, _Started} = application:ensure_all_started(minato),
        _ = minato:stop_pool(?POOL),
        {ok, _Pool} = minato_owned:pool(?POOL, #{
            size => 1,
            min_size => 0,
            connection => #{host => "127.0.0.1", port => 1, user => ~"minato"}
        }),
        try
            Pid = pool(),
            ok = sys:suspend(Pid),
            Pid ! {queued, ~"kept-statement"},
            ?assertEqual({message_queue_len, 1}, erlang:process_info(Pid, message_queue_len)),
            ?assertEqual({messages, []}, erlang:process_info(Pid, messages)),
            ok = sys:resume(Pid)
        after
            ok = minato:stop_pool(?POOL)
        end
    end}.

pool() ->
    case whereis(?POOL) of
        Pid when is_pid(Pid) -> Pid
    end.

script() ->
    [?READY | lists:duplicate(8, {reply, {minato_pool_growth_tests, answered}})].

stats_waits_only_as_long_as_asked_test() ->
    Name = minato_pool_status_tests_silent,
    Pid = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    true = register(Name, Pid),
    try
        {Micros, Exit} = timer:tc(fun() ->
            try
                minato_pool:stats(Name, 50)
            catch
                exit:Reason -> {'EXIT', Reason}
            end
        end),
        ?assertMatch({'EXIT', {timeout, _}}, Exit),
        ?assert(Micros < 1000000)
    after
        Pid ! stop
    end.
