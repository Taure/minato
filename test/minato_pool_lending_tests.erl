-module(minato_pool_lending_tests).
-moduledoc false.

-include_lib("eunit/include/eunit.hrl").

%% Idle connections as the pool keeps them, newest first, each given back at the
%% time it is named after.
-spec idle([integer()]) -> dynamic().
idle(Times) ->
    [{{conn, Since}, Since, []} || Since <- Times].

lent(Times, Cutoff) ->
    {{Conn, _Since, _Expected}, Rest} = minato_pool:rested(idle(Times), Cutoff),
    {Conn, [Kept || {Kept, _KeptSince, _KeptExpected} <- Rest]}.

the_newest_connection_is_lent_once_it_has_rested_test() ->
    ?assertEqual({{conn, 30}, [{conn, 20}, {conn, 10}]}, lent([30, 20, 10], 30)).

a_connection_still_being_reset_is_passed_over_for_one_that_has_rested_test() ->
    ?assertEqual({{conn, 20}, [{conn, 30}, {conn, 10}]}, lent([30, 20, 10], 25)).

the_newest_of_those_that_have_rested_is_lent_test() ->
    ?assertEqual({{conn, 20}, [{conn, 40}, {conn, 30}, {conn, 10}]}, lent([40, 30, 20, 10], 25)).

when_none_has_rested_the_one_that_has_waited_longest_is_lent_test() ->
    ?assertEqual({{conn, 10}, [{conn, 30}, {conn, 20}]}, lent([30, 20, 10], 5)).

a_single_connection_is_lent_whether_or_not_it_has_rested_test() ->
    ?assertEqual({{conn, 30}, []}, lent([30], 5)),
    ?assertEqual({{conn, 30}, []}, lent([30], 40)).
