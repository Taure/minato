-module(minato_listener_tests).
-moduledoc """
`m:minato_listener` against a server that says exactly what each case needs.

`minato_listener_SUITE` has a real PostgreSQL publish and end backends. What is
asked here is which statements the listener sends for each subscriber that
comes and goes, and what it makes of answers a real server only gives when
something has already gone wrong.
""".

-include_lib("eunit/include/eunit.hrl").

-export([served/1, published/1, published_at_length/1, refusing/1, garbled/1, deaf/1]).
-export([interrupting/1, turning/1]).

%% How long one attempt at a socket that closes at once may add to a wait.
-define(ATTEMPT, 50).
-define(LISTENER, minato_listener_tests_listener).
-define(TURNED, minato_listener_tests_turned).

-define(READY, [
    authentication_ok,
    {parameter_status, ~"server_version", ~"17.4"},
    {backend_key_data, 4242, 777},
    {ready_for_query, idle}
]).
-define(IDLE, {ready_for_query, idle}).

%%----------------------------------------------------------------------
%% Subscribing
%%----------------------------------------------------------------------

a_channel_is_listened_to_once_however_many_subscribe_test_() ->
    listening({?MODULE, served}, fun(Server) ->
        Other = subscriber(~"jobs"),
        ?assertEqual(ok, minato_listener:listen(?LISTENER, ~"jobs")),
        ?assertEqual(ok, minato_listener:listen(?LISTENER, ~"jobs")),
        ?assertEqual(#{~"jobs" => 2}, minato_listener:channels(?LISTENER)),
        ?assertEqual([~"LISTEN \"jobs\""], statements(Server)),
        ok = stopped(Other)
    end).

a_channel_is_left_when_its_last_subscriber_goes_test_() ->
    listening({?MODULE, served}, fun(Server) ->
        Other = subscriber(~"jobs"),
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        ?assertEqual(ok, minato_listener:unlisten(?LISTENER, ~"jobs")),
        ?assertEqual(ok, minato_listener:unlisten(?LISTENER, ~"jobs")),
        ?assertEqual(#{~"jobs" => 1}, minato_listener:channels(?LISTENER)),
        ?assertEqual([~"LISTEN \"jobs\""], statements(Server)),
        ok = stopped(Other),
        ?assertEqual(#{}, channels_once_quiet()),
        ?assertEqual([~"UNLISTEN \"jobs\""], statements(Server))
    end).

leaving_a_channel_nobody_listens_to_asks_nothing_test_() ->
    listening({?MODULE, served}, fun(Server) ->
        ?assertEqual(ok, minato_listener:unlisten(?LISTENER, ~"jobs")),
        ?assertEqual([], statements(Server))
    end).

a_subscriber_that_dies_is_dropped_from_every_channel_test_() ->
    listening({?MODULE, served}, fun(Server) ->
        Other = subscriber(~"jobs"),
        Other ! {listen, ~"mail"},
        ok = minato_listener:listen(?LISTENER, ~"mail"),
        ?assertEqual(#{~"jobs" => 1, ~"mail" => 2}, channels_once(2)),
        ok = stopped(Other),
        ?assertEqual(#{~"mail" => 1}, channels_once_quiet()),
        ?assertEqual(
            [~"LISTEN \"jobs\"", ~"LISTEN \"mail\"", ~"UNLISTEN \"jobs\""], statements(Server)
        )
    end).

a_channel_name_is_quoted_test_() ->
    listening({?MODULE, served}, fun(Server) ->
        ok = minato_listener:listen(?LISTENER, ~"a \"b\"; DROP TABLE t"),
        ?assertEqual([~"LISTEN \"a \"\"b\"\"; DROP TABLE t\""], statements(Server))
    end).

%% A name from outside can be anything. One that cannot be a channel is the
%% caller's to hear about, and nobody else's notifications to pay for.
a_name_that_cannot_be_a_channel_is_refused_and_costs_the_listener_nothing_test_() ->
    [
        listening({?MODULE, served}, fun(Server) ->
            Other = subscriber(~"jobs"),
            ?assertEqual({error, {invalid_channel, Why}}, Asks(Name)),
            ?assertEqual(ok, minato_listener:listen(?LISTENER, ~"mail")),
            ?assertEqual(#{~"jobs" => 1, ~"mail" => 1}, minato_listener:channels(?LISTENER)),
            Read = minato_backend_server:received(Server, 20),
            ?assertEqual(
                [~"LISTEN \"jobs\"", ~"LISTEN \"mail\""], [Sql || {query, Sql} <- Read]
            ),
            ?assertEqual(1, length([Startup || {startup, _} = Startup <- Read])),
            ok = stopped(Other)
        end)
     || {Name, Why} <- [
            {<<"jo", 0, "bs">>, null_byte},
            {"jobs", not_a_binary},
            {jobs, not_a_binary},
            {undefined, not_a_binary}
        ],
        Asks <- [
            fun(Channel) -> minato_listener:listen(?LISTENER, unchecked(Channel)) end,
            fun(Channel) -> minato_listener:unlisten(?LISTENER, unchecked(Channel)) end
        ]
    ].

%% A name the type forbids, because what is checked is that it is refused at
%% run time too.
-spec unchecked(term()) -> dynamic().
unchecked(Name) ->
    Name.

a_listen_the_server_refuses_is_an_error_and_no_subscription_test_() ->
    listening({?MODULE, refusing}, fun(_Server) ->
        ?assertMatch(
            {error, {pgsql_error, #{code := ~"42501"}}}, minato_listener:listen(?LISTENER, ~"jobs")
        ),
        ?assertEqual(#{}, minato_listener:channels(?LISTENER))
    end).

what_is_not_a_request_is_answered_as_one_test_() ->
    listening({?MODULE, served}, fun(_Server) ->
        ?assertEqual(
            {error, {unknown_call, hello}}, gen_server:call(?LISTENER, hello)
        ),
        ok = gen_server:cast(?LISTENER, hello),
        ?LISTENER ! hello,
        ?assertEqual(#{}, minato_listener:channels(?LISTENER))
    end).

%%----------------------------------------------------------------------
%% Delivering
%%----------------------------------------------------------------------

a_notification_reaches_every_subscriber_of_its_channel_test_() ->
    listening({?MODULE, published}, fun(_Server) ->
        ok = minato_listener:listen(?LISTENER, ~"quiet"),
        Other = subscriber(~"jobs"),
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        ?assertEqual([{~"jobs", ~"ready", 7}], notifications(1)),
        ?assertEqual([{~"jobs", ~"ready", 7}], told(Other)),
        ok = stopped(Other)
    end).

%% What a subscriber is sent is cut out of what was read off the socket. Kept
%% as it came, it would keep the whole read alive for as long as the subscriber
%% keeps the payload.
a_notification_holds_on_to_nothing_but_itself_test_() ->
    listening({?MODULE, published_at_length}, fun(_Server) ->
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        [{Channel, Payload, 7}] = notifications(1),
        ?assertEqual(~"jobs", Channel),
        ?assertEqual(200, byte_size(Payload)),
        ?assertEqual(byte_size(Payload), binary:referenced_byte_size(Payload)),
        ?assertEqual(byte_size(Channel), binary:referenced_byte_size(Channel))
    end).

%%----------------------------------------------------------------------
%% Losing the connection
%%----------------------------------------------------------------------

a_listener_with_nothing_to_connect_to_says_so_and_goes_on_trying_test_() ->
    {timeout, 30, fun() ->
        Server = minato_backend_server:start(script({?MODULE, served})),
        Port = minato_backend_server:port(Server),
        minato_backend_server:stop(Server),
        {ok, Pid} = minato_listener:start_link(?LISTENER, #{
            connection => (connection(Port))#{connect_timeout => 200}
        }),
        try
            ?assertEqual({error, not_connected}, minato_listener:listen(?LISTENER, ~"jobs")),
            ?assertEqual(ok, minato_listener:unlisten(?LISTENER, ~"jobs")),
            Pid ! {tcp, port, ~"nothing to read it"},
            ?assertEqual(#{}, minato_listener:channels(?LISTENER))
        after
            ok = minato_listener:stop(?LISTENER)
        end
    end}.

%% Every listener that lost the same server would otherwise ask for it again
%% at the same instants, each time the wait doubled. A listener is a sensitive
%% process and cannot be traced, so the waits are read off when its attempts
%% arrive at a socket that takes each one and closes it: each is in the upper
%% half of what the backoff allows, give or take the attempt itself.
a_listener_that_cannot_connect_waits_a_time_of_its_own_test_() ->
    {timeout, 30, fun() ->
        {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, loopback}]),
        {ok, Port} = inet:port(Listen),
        {ok, _Pid} = minato_listener:start_link(?LISTENER, #{
            connection => (connection(Port))#{connect_timeout => 200}
        }),
        try
            Waits = gaps(attempts(Listen, 4)),
            ?assertEqual([], outside(Waits, [100, 200, 400]), Waits)
        after
            ok = minato_listener:stop(?LISTENER),
            gen_tcp:close(Listen)
        end
    end}.

attempts(_Listen, 0) ->
    [];
attempts(Listen, Count) ->
    {ok, Socket} = gen_tcp:accept(Listen, 5000),
    At = erlang:monotonic_time(millisecond),
    ok = gen_tcp:close(Socket),
    [At | attempts(Listen, Count - 1)].

%% When each of the listener's next attempts reached the server, as it said so.
started(_Server, 0) ->
    [];
started(#{pid := Pid} = Server, Count) ->
    receive
        {minato_backend_server, Pid, {startup, _Parameters}} ->
            [erlang:monotonic_time(millisecond) | started(Server, Count - 1)];
        {minato_backend_server, Pid, _Other} ->
            started(Server, Count)
    after 5000 -> []
    end.

listener() ->
    case whereis(?LISTENER) of
        Pid when is_pid(Pid) -> Pid
    end.

gaps([First, Second | Rest]) ->
    [Second - First | gaps([Second | Rest])];
gaps(_Last) ->
    [].

a_connection_that_drops_is_listened_on_again_and_announced_test_() ->
    listening({?MODULE, garbled}, fun(Server) ->
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        ok = minato_listener:listen(?LISTENER, ~"mail"),
        ?assertMatch({error, _Reason}, minato_listener:listen(?LISTENER, ~"garbled")),
        ?assertEqual([resubscribed, resubscribed], announcements(2)),
        ?assertEqual(#{~"jobs" => 1, ~"mail" => 1}, minato_listener:channels(?LISTENER)),
        ?assertEqual(
            [
                ~"LISTEN \"garbled\"",
                ~"LISTEN \"jobs\"",
                ~"LISTEN \"jobs\"",
                ~"LISTEN \"mail\"",
                ~"LISTEN \"mail\""
            ],
            lists:sort(statements(Server))
        )
    end).

%% Nothing was asked, so there is no caller to tell: the listener has to take
%% it as a connection that dropped and still be there afterwards.
bytes_nobody_asked_for_that_are_not_a_message_lose_the_connection_test_() ->
    listening({?MODULE, interrupting}, fun(_Server) ->
        Listener = whereis(?LISTENER),
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        ?assertEqual([resubscribed], announcements(1)),
        ?assertEqual(Listener, whereis(?LISTENER)),
        ?assertEqual(#{~"jobs" => 1}, minato_listener:channels(?LISTENER))
    end).

%% Told to connect when it already has, the listener keeps the connection it
%% has, and still goes for another when that one is lost.
a_listener_told_to_reconnect_while_connected_opens_nothing_test_() ->
    listening({?MODULE, garbled}, fun(Server) ->
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        whereis(?LISTENER) ! reconnect,
        ?assertEqual(#{~"jobs" => 1}, minato_listener:channels(?LISTENER)),
        ?assertEqual(1, startups(minato_backend_server:received(Server, 100))),
        ?assertMatch({error, _Reason}, minato_listener:listen(?LISTENER, ~"garbled")),
        ?assertEqual([resubscribed], announcements(1)),
        ?assertEqual(1, startups(minato_backend_server:received(Server, 100)))
    end).

%% A connection lost while its channels are being listened to again is lost
%% once, however many places notice, so one wait is started for it and each
%% wait is the first: none of them is the doubled one a second would be.
a_connection_lost_while_resubscribing_is_waited_for_once_test_() ->
    listening({?MODULE, turning}, fun(Server) ->
        ok = minato_listener:listen(?LISTENER, ~"jobs"),
        _ = minato_backend_server:received(Server, 0),
        try
            ?TURNED = ets:new(?TURNED, [named_table]),
            ?assertMatch({error, _Reason}, minato_listener:listen(?LISTENER, ~"mail")),
            Waits = gaps(started(Server, 5)),
            ?assertEqual([], outside(Waits, [100, 100, 100, 100]), Waits)
        after
            true = ets:delete(?TURNED)
        end,
        ?assertEqual([resubscribed], announcements(1)),
        ?assertEqual(#{~"jobs" => 1}, minato_listener:channels(?LISTENER))
    end).

a_listen_that_gets_no_answer_loses_the_connection_test_() ->
    listening({?MODULE, deaf}, #{timeout => 200}, fun(Server) ->
        ?assertMatch({error, _Reason}, minato_listener:listen(?LISTENER, ~"jobs")),
        ?assertEqual(#{}, minato_listener:channels(?LISTENER)),
        ?assert(lists:member(terminate, minato_backend_server:received(Server)))
    end).

an_invalid_connection_stops_the_listener_without_its_options_test_() ->
    [
        fun() ->
            Trapping = process_flag(trap_exit, true),
            try
                ?assertEqual(
                    {error, invalid_connection}, minato_listener:start_link(?LISTENER, Opts)
                ),
                receive
                    {'EXIT', _Pid, Reason} -> ?assertEqual(invalid_connection, Reason)
                after 0 -> ok
                end
            after
                process_flag(trap_exit, Trapping)
            end
        end
     || Opts <- invalid()
    ].

misspelt() ->
    #{connection => #{user => ~"minato", channel_binding => sometimes}}.

invalid() ->
    [#{}, #{connection => #{host => "127.0.0.1"}}, #{connection => []}].

a_connection_with_an_option_that_is_refused_stops_the_listener_test() ->
    Trapping = process_flag(trap_exit, true),
    try
        ?assertEqual(
            {error, {invalid_option, channel_binding}},
            minato_listener:start_link(?LISTENER, misspelt())
        ),
        receive
            {'EXIT', _Pid, Reason} -> ?assertEqual({invalid_option, channel_binding}, Reason)
        after 0 -> ok
        end
    after
        process_flag(trap_exit, Trapping)
    end.

%% A supervisor stops a child with an exit signal, and the listener has a
%% connection to close when it gets one.
a_listener_shut_down_by_its_parent_says_so_to_the_server_test_() ->
    {timeout, 30, fun() ->
        Server = minato_backend_server:start(script({?MODULE, served})),
        Trapping = process_flag(trap_exit, true),
        try
            {ok, Pid} = minato_listener:start_link(?LISTENER, #{
                connection => connection(minato_backend_server:port(Server))
            }),
            exit(Pid, shutdown),
            receive
                {'EXIT', Pid, shutdown} -> ok
            after 1000 -> error(never_stopped)
            end,
            ?assert(lists:member(terminate, minato_backend_server:received(Server)))
        after
            process_flag(trap_exit, Trapping),
            minato_backend_server:stop(Server)
        end
    end}.

the_cancel_key_is_not_in_the_status_test_() ->
    listening({?MODULE, served}, fun(_Server) ->
        {status, _Pid, _Module, Items} = sys:get_status(?LISTENER),
        Printed = lists:flatten(io_lib:format("~p", [Items])),
        ?assertEqual(nomatch, string:find(Printed, "{4242,777}")),
        ?assertEqual(nomatch, string:find(Printed, "password")),
        ?assertNotEqual(nomatch, string:find(Printed, "server_version"))
    end).

a_listener_keeps_its_mailbox_out_of_a_crash_report_test_() ->
    listening({?MODULE, served}, fun(_Server) ->
        Pid = listener(),
        ok = sys:suspend(Pid),
        Pid ! {queued, ~"payload"},
        ?assertEqual({message_queue_len, 1}, erlang:process_info(Pid, message_queue_len)),
        ?assertEqual({messages, []}, erlang:process_info(Pid, messages)),
        ok = sys:resume(Pid)
    end).

a_status_with_no_state_is_kept_test() ->
    Formatted = minato_listener:format_status(#{message => {connection, kept}}),
    ?assertEqual(#{message => {connection, kept}}, Formatted).

the_password_is_not_in_the_status_test_() ->
    listening({?MODULE, served}, fun(_Server) ->
        {status, _Pid, _Module, Items} = sys:get_status(?LISTENER),
        ?assertEqual(nomatch, string:find(io_lib:format("~p", [Items]), "s3cret"))
    end).

%%----------------------------------------------------------------------
%% What the server says
%%----------------------------------------------------------------------

served({query, <<"LISTEN ", _/binary>>}) -> [{command_complete, ~"LISTEN"}, ?IDLE];
served({query, <<"UNLISTEN ", _/binary>>}) -> [{command_complete, ~"UNLISTEN"}, ?IDLE];
served(_Message) -> [].

%% A server on which somebody publishes to `jobs` as soon as it is listened to.
published({query, ~"LISTEN \"jobs\""} = Listen) ->
    {then, served(Listen), 50, [
        {notification_response, 7, ~"jobs", ~"ready"},
        {notification_response, 8, ~"nobody", ~"unheard"}
    ]};
published(Message) ->
    served(Message).

published_at_length({query, ~"LISTEN \"jobs\""} = Listen) ->
    {then, served(Listen), 50, [{notification_response, 7, ~"jobs", binary:copy(~"x", 200)}]};
published_at_length(Message) ->
    served(Message).

refusing({query, _Sql}) ->
    [
        {error_response, #{severity => ~"ERROR", code => ~"42501", message => ~"denied"}},
        ?IDLE
    ];
refusing(_Message) ->
    [].

%% A server whose answer to one channel is not a message.
garbled({query, ~"LISTEN \"garbled\""}) -> {raw, <<"?", 0, 0, 0, 1>>};
garbled(Message) -> served(Message).

%% A server that says something that is not a message, a moment after `jobs`
%% is listened to.
interrupting({query, ~"LISTEN \"jobs\""} = Listen) ->
    {then, served(Listen), 50, {raw, <<"?", 0, 0, 0, 1>>}};
interrupting(Message) ->
    served(Message).

%% A server that answers every `LISTEN` with something that is not a message
%% for as long as a table of the test's is there, which is no longer than the
%% test is.
turning({query, <<"LISTEN ", _/binary>>} = Listen) ->
    case ets:whereis(?TURNED) of
        undefined -> served(Listen);
        _Turned -> {raw, <<"?", 0, 0, 0, 1>>}
    end;
turning(Message) ->
    served(Message).

deaf(_Message) -> [].

%%----------------------------------------------------------------------
%% Helpers
%%----------------------------------------------------------------------

script(Reply) ->
    [?READY | lists:duplicate(50, {reply, Reply})].

listening(Reply, Fun) ->
    listening(Reply, #{}, Fun).

listening(Reply, Opts, Fun) ->
    {timeout, 30, fun() ->
        Server = minato_backend_server:start(script(Reply)),
        Connection = maps:merge(connection(minato_backend_server:port(Server)), Opts),
        {ok, _Pid} = minato_listener:start_link(?LISTENER, #{connection => Connection}),
        try
            Fun(Server)
        after
            ok = minato_listener:stop(?LISTENER),
            minato_backend_server:stop(Server)
        end
    end}.

connection(Port) ->
    #{
        host => "127.0.0.1",
        port => Port,
        user => ~"minato",
        password => ~"s3cret",
        timeout => 1000
    }.

%% The listener answers its caller once the server has answered it, and what
%% it sends on its own is waited for before this is asked.
startups(Read) ->
    length([Startup || {startup, _Parameters} = Startup <- Read]).

statements(Server) ->
    [Sql || {query, Sql} <- minato_backend_server:received(Server, 20)].

%% Another process subscribed to a channel, which reports what it is sent.
subscriber(Channel) ->
    Self = self(),
    Pid = spawn_link(fun() ->
        ok = minato_listener:listen(?LISTENER, Channel),
        Self ! {subscribed, self()},
        subscribed(Self)
    end),
    receive
        {subscribed, Pid} -> Pid
    after 1000 -> error(not_subscribed)
    end.

subscribed(Owner) ->
    receive
        {listen, Channel} ->
            ok = minato_listener:listen(?LISTENER, Channel),
            subscribed(Owner);
        {minato_notification, Channel, Payload, From} ->
            Owner ! {told, self(), {Channel, Payload, From}},
            subscribed(Owner);
        stop ->
            ok
    end.

told(Pid) ->
    receive
        {told, Pid, Notification} -> [Notification]
    after 1000 -> []
    end.

stopped(Pid) ->
    Monitor = erlang:monitor(process, Pid),
    Pid ! stop,
    receive
        {'DOWN', Monitor, process, Pid, _Reason} -> ok
    after 1000 -> error(not_stopped)
    end.

notifications(Count) ->
    [
        receive
            {minato_notification, Channel, Payload, From} -> {Channel, Payload, From}
        after 1000 -> missing
        end
     || _Each <- lists:seq(1, Count)
    ].

%% The waits that are not in the upper half of the longest each could be.
outside(Waits, Longest) ->
    [
        Wait
     || {Wait, Most} <- lists:zip(Waits, Longest), Wait < Most div 2 orelse Wait > Most + ?ATTEMPT
    ].

announcements(Count) ->
    [
        receive
            {minato_listener, ?LISTENER, What} -> What
        after 1000 -> missing
        end
     || _Each <- lists:seq(1, Count)
    ].

channels_once(Count) ->
    channels_once(Count, 50).

channels_once(Count, Tries) ->
    case minato_listener:channels(?LISTENER) of
        Channels when map_size(Channels) =:= Count; Tries =:= 0 ->
            Channels;
        _Other ->
            timer:sleep(20),
            channels_once(Count, Tries - 1)
    end.

%% The listener hears of a subscriber's death in a message of its own, so the
%% question is asked after it has had the chance to read it.
channels_once_quiet() ->
    timer:sleep(100),
    minato_listener:channels(?LISTENER).
