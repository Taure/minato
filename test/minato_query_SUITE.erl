-module(minato_query_SUITE).
-moduledoc """
Running SQL, against a real PostgreSQL.

The two query paths are worth proving against the server rather than a stub,
because most of what can go wrong is the server disagreeing: a parameter encoded
in a format the server did not expect, a result decoded as text when binary
bytes arrived, a failed statement leaving the connection in a state the next
query cannot use.

The last of those is the case this suite cares most about. A driver that returns
an error and leaves the connection unusable turns one failing statement into a
pool of dead connections, so every failure case here runs a second statement on
the same connection afterwards and requires it to work.

Skips when no server answers.
""".

-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    a_simple_query_returns_rows/1,
    a_simple_query_runs_every_statement_it_was_given/1,
    a_simple_query_reports_what_a_statement_changed/1,
    a_failing_simple_query_leaves_the_connection_usable/1,
    parameters_round_trip_through_the_binary_format/1,
    a_null_parameter_round_trips/1,
    an_array_parameter_round_trips/1,
    a_type_without_a_codec_arrives_as_text/1,
    an_insert_reports_the_rows_it_wrote/1,
    a_failing_statement_leaves_the_connection_usable/1,
    the_wrong_number_of_parameters_raises/1,
    rows_can_be_maps/1,
    a_prepared_statement_runs_more_than_once/1,
    a_closed_statement_is_gone/1,
    an_empty_statement_is_not_an_error/1,
    a_statement_past_its_deadline_is_cancelled/1,
    a_result_still_arriving_at_its_deadline_is_cancelled/1,
    a_cancelled_statement_leaves_the_connection_usable/1,
    the_connection_timeout_is_the_default_deadline/1,
    a_transaction_survives_a_cancelled_statement/1,
    a_second_statement_is_not_decoded_with_the_first_ones_plan/1,
    a_failed_statement_does_not_leave_a_decoder_behind/1,
    a_simple_query_after_a_row_returning_one_is_decoded_correctly/1,
    each_statement_of_a_simple_query_is_decoded_with_its_own_columns/1,
    a_simple_query_mixing_shapes_and_nulls_decodes_each_statement/1,
    a_parameter_that_will_not_encode_leaves_the_connection_ready/1,
    a_parameter_that_will_not_encode_leaves_nothing_open_on_the_server/1,
    a_cached_statement_refused_over_a_parameter_keeps_nothing/1,
    a_prepared_statement_refused_over_a_parameter_runs_again/1,
    a_value_that_will_not_decode_is_read_past/1,
    a_value_that_will_not_decode_in_a_simple_query_is_read_past/1,
    a_value_that_will_not_decode_keeps_the_transaction/1,
    a_notification_waiting_on_the_connection_does_not_stop_a_statement/1,
    named_columns_decode_in_microseconds_on_every_path/1
]).

-define(TIMEOUT, 10000).

-spec all() -> [atom()].
all() ->
    [
        a_simple_query_returns_rows,
        a_simple_query_runs_every_statement_it_was_given,
        a_simple_query_reports_what_a_statement_changed,
        a_failing_simple_query_leaves_the_connection_usable,
        parameters_round_trip_through_the_binary_format,
        a_null_parameter_round_trips,
        an_array_parameter_round_trips,
        a_type_without_a_codec_arrives_as_text,
        an_insert_reports_the_rows_it_wrote,
        a_failing_statement_leaves_the_connection_usable,
        the_wrong_number_of_parameters_raises,
        rows_can_be_maps,
        a_prepared_statement_runs_more_than_once,
        a_closed_statement_is_gone,
        an_empty_statement_is_not_an_error,
        a_statement_past_its_deadline_is_cancelled,
        a_result_still_arriving_at_its_deadline_is_cancelled,
        a_cancelled_statement_leaves_the_connection_usable,
        the_connection_timeout_is_the_default_deadline,
        a_transaction_survives_a_cancelled_statement,
        a_second_statement_is_not_decoded_with_the_first_ones_plan,
        a_failed_statement_does_not_leave_a_decoder_behind,
        a_simple_query_after_a_row_returning_one_is_decoded_correctly,
        each_statement_of_a_simple_query_is_decoded_with_its_own_columns,
        a_simple_query_mixing_shapes_and_nulls_decodes_each_statement,
        a_parameter_that_will_not_encode_leaves_the_connection_ready,
        a_parameter_that_will_not_encode_leaves_nothing_open_on_the_server,
        a_cached_statement_refused_over_a_parameter_keeps_nothing,
        a_prepared_statement_refused_over_a_parameter_runs_again,
        a_value_that_will_not_decode_is_read_past,
        a_value_that_will_not_decode_in_a_simple_query_is_read_past,
        a_value_that_will_not_decode_keeps_the_transaction,
        a_notification_waiting_on_the_connection_does_not_stop_a_statement,
        named_columns_decode_in_microseconds_on_every_path
    ].

-spec init_per_suite([{atom(), term()}]) -> [{atom(), term()}] | {skip, term()}.
init_per_suite(Config) ->
    case minato_conn:connect(opts()) of
        {ok, Conn} ->
            {ok, _Results, Ready} = minato_query:simple(Conn, schema()),
            ok = minato_conn:close(Ready),
            Config;
        {error, Reason} ->
            {skip, {no_server, Reason}}
    end.

-spec end_per_suite([{atom(), term()}]) -> ok.
end_per_suite(_Config) ->
    case minato_conn:connect(opts()) of
        {ok, Conn} ->
            {ok, _Results, Ready} = minato_query:simple(Conn, ~"DROP TABLE IF EXISTS minato_rows"),
            minato_conn:close(Ready);
        {error, _Reason} ->
            ok
    end.

-spec init_per_testcase(atom(), [{atom(), term()}]) -> [{atom(), term()}].
init_per_testcase(_Case, Config) ->
    {ok, Conn} = minato_conn:connect(opts()),
    {ok, _Results, Ready} = minato_query:simple(Conn, ~"TRUNCATE minato_rows"),
    [{conn, Ready} | Config].

-spec end_per_testcase(atom(), [{atom(), term()}]) -> ok.
end_per_testcase(_Case, Config) ->
    minato_conn:close(conn(Config)).

-spec named_columns_decode_in_microseconds_on_every_path([{atom(), term()}]) -> ok.
named_columns_decode_in_microseconds_on_every_path(Config) ->
    Sql =
        ~"SELECT '2026-12-19 08:00:00.123456+00'::timestamptz AS exact, '2026-12-19 08:00:00.123456+00'::timestamptz AS seen",
    Opts = #{microsecond_columns => [~"exact"]},
    Row = {1797667200123456, {{2026, 12, 19}, {8, 0, 0}}},
    {ok, Unnamed, C1} = minato_query:query(conn(Config), Sql, [], Opts),
    ?assertEqual([Row], maps:get(rows, Unnamed)),
    {ok, Cached, C2} = minato_query:cached(C1, Sql, [], #{}),
    ?assertEqual(
        [{{{2026, 12, 19}, {8, 0, 0}}, {{2026, 12, 19}, {8, 0, 0}}}], maps:get(rows, Cached)
    ),
    {ok, Again, C3} = minato_query:cached(C2, Sql, [], Opts),
    ?assertEqual([Row], maps:get(rows, Again)),
    {ok, Statement, C4} = minato_query:prepare(C3, ~"exact_named", Sql),
    {ok, Prepared, C5} = minato_query:execute(C4, Statement, [], Opts),
    ?assertEqual([Row], maps:get(rows, Prepared)),
    {ok, [Simple], C6} = minato_query:simple(C5, Sql, Opts),
    ?assertEqual([Row], maps:get(rows, Simple)),
    Other = <<Sql/binary, " ">>,
    {ok, First, C7} = minato_query:cached(C6, Other, [], Opts),
    ?assertEqual([Row], maps:get(rows, First)),
    {ok, Plain, _Conn} = minato_query:cached(C7, Other, [], #{}),
    ?assertEqual(
        [{{{2026, 12, 19}, {8, 0, 0}}, {{2026, 12, 19}, {8, 0, 0}}}], maps:get(rows, Plain)
    ),
    ok.

-spec a_second_statement_is_not_decoded_with_the_first_ones_plan([{atom(), term()}]) -> ok.
a_second_statement_is_not_decoded_with_the_first_ones_plan(Config) ->
    {ok, First, Read} = minato_query:query(conn(Config), ~"SELECT 1, 'ok'", []),
    ?assertMatch(#{rows := [{1, ~"ok"}]}, First),
    {ok, Second, Next} = minato_query:query(Read, ~"SELECT 'text', 2, true", []),
    ?assertMatch(#{rows := [{~"text", 2, true}]}, Second),
    {ok, Third, _Conn} = minato_query:query(Next, ~"SELECT 3.5::float8", []),
    ?assertMatch(#{rows := [{3.5}]}, Third).

-spec a_failed_statement_does_not_leave_a_decoder_behind([{atom(), term()}]) -> ok.
a_failed_statement_does_not_leave_a_decoder_behind(Config) ->
    {ok, _First, Read} = minato_query:query(conn(Config), ~"SELECT 1, 'ok'", []),
    {error, {pgsql_error, _Fields}, Recovered} = minato_query:query(Read, ~"SELECT nope", []),
    {ok, After, _Conn} = minato_query:query(Recovered, ~"SELECT 'text', 2", []),
    ?assertMatch(#{rows := [{~"text", 2}]}, After).

-spec a_simple_query_after_a_row_returning_one_is_decoded_correctly([{atom(), term()}]) -> ok.
a_simple_query_after_a_row_returning_one_is_decoded_correctly(Config) ->
    {ok, _Result, Read} = minato_query:query(conn(Config), ~"SELECT 1, 'ok'", []),
    {ok, [Simple], _Conn} = minato_query:simple(Read, ~"SELECT 'plain', 9"),
    ?assertMatch(#{rows := [{~"plain", 9}]}, Simple).

-spec each_statement_of_a_simple_query_is_decoded_with_its_own_columns([{atom(), term()}]) -> ok.
each_statement_of_a_simple_query_is_decoded_with_its_own_columns(Config) ->
    SQL = ~"SELECT 1, 'one'; SELECT 'two', 2, true; SELECT 3.5::float8; SELECT 4",
    {ok, Results, _Conn} = minato_query:simple(conn(Config), SQL),
    ?assertEqual(
        [[{1, ~"one"}], [{~"two", 2, true}], [{3.5}], [{4}]],
        [Rows || #{rows := Rows} <- Results]
    ).

-spec a_simple_query_mixing_shapes_and_nulls_decodes_each_statement([{atom(), term()}]) -> ok.
a_simple_query_mixing_shapes_and_nulls_decodes_each_statement(Config) ->
    Wide = ~"SELECT g, repeat('x', 4) FROM generate_series(1, 200) g; ",
    Nulls = ~"SELECT NULL::int4, NULL::text; ",
    Narrow = ~"SELECT g::int8 FROM generate_series(1, 200) g",
    SQL = <<Wide/binary, Nulls/binary, Narrow/binary>>,
    {ok, [First, Middle, Last], _Conn} = minato_query:simple(conn(Config), SQL),
    ?assertEqual(200, length(maps:get(rows, First))),
    ?assertEqual({1, ~"xxxx"}, hd(maps:get(rows, First))),
    ?assertEqual([{null, null}], maps:get(rows, Middle)),
    ?assertEqual(200, length(maps:get(rows, Last))),
    ?assertEqual({200}, lists:last(maps:get(rows, Last))).

-spec a_simple_query_returns_rows([{atom(), term()}]) -> ok.
a_simple_query_returns_rows(Config) ->
    {ok, [Result], _Conn} = minato_query:simple(conn(Config), ~"SELECT 1, 'ok'"),
    ?assertMatch(#{command := select, num_rows := 1, rows := [{1, ~"ok"}]}, Result).

-spec a_simple_query_runs_every_statement_it_was_given([{atom(), term()}]) -> ok.
a_simple_query_runs_every_statement_it_was_given(Config) ->
    {ok, Results, _Conn} = minato_query:simple(conn(Config), ~"SELECT 1; SELECT 2; SELECT 3"),
    ?assertEqual([[{1}], [{2}], [{3}]], [Rows || #{rows := Rows} <- Results]).

-spec a_simple_query_reports_what_a_statement_changed([{atom(), term()}]) -> ok.
a_simple_query_reports_what_a_statement_changed(Config) ->
    Sql = ~"INSERT INTO minato_rows (name, count) VALUES ('a', 1), ('b', 2)",
    {ok, [Result], _Conn} = minato_query:simple(conn(Config), Sql),
    ?assertMatch(#{command := insert, num_rows := 2}, Result).

-spec a_failing_simple_query_leaves_the_connection_usable([{atom(), term()}]) -> ok.
a_failing_simple_query_leaves_the_connection_usable(Config) ->
    {error, Reason, Conn} = minato_query:simple(conn(Config), ~"SELECT * FROM no_such_table"),
    ?assertMatch({pgsql_error, #{code := ~"42P01"}}, Reason),
    ?assertMatch({ok, [#{rows := [{1}]}], _Conn}, minato_query:simple(Conn, ~"SELECT 1")).

-spec parameters_round_trip_through_the_binary_format([{atom(), term()}]) -> ok.
parameters_round_trip_through_the_binary_format(Config) ->
    Sql = ~"SELECT $1::int4, $2::text, $3::bool, $4::float8, $5::uuid, $6::bytea",
    Uuid = ~"0196f0a9-1c4f-7e21-9b3a-6d2c5e8f1a44",
    Given = [42, ~"hello", true, 1.5, Uuid, ~"\x00\x01\xff"],
    {ok, #{rows := [Row]}, _Conn} = minato_query:query(conn(Config), Sql, Given),
    ?assertEqual({42, ~"hello", true, 1.5, Uuid, ~"\x00\x01\xff"}, Row).

-spec a_null_parameter_round_trips([{atom(), term()}]) -> ok.
a_null_parameter_round_trips(Config) ->
    Sql = ~"SELECT $1::int4, $1::int4 IS NULL",
    {ok, #{rows := [Row]}, _Conn} = minato_query:query(conn(Config), Sql, [null]),
    ?assertEqual({null, true}, Row).

-spec an_array_parameter_round_trips([{atom(), term()}]) -> ok.
an_array_parameter_round_trips(Config) ->
    Sql = ~"SELECT $1::int4[]",
    {ok, #{rows := [Row]}, _Conn} = minato_query:query(conn(Config), Sql, [[1, 2, 3]]),
    ?assertEqual({[1, 2, 3]}, Row).

-spec a_type_without_a_codec_arrives_as_text([{atom(), term()}]) -> ok.
a_type_without_a_codec_arrives_as_text(Config) ->
    {ok, #{rows := [Row]}, _Conn} = minato_query:query(
        conn(Config), ~"SELECT '1 year'::interval", []
    ),
    ?assertEqual({~"1 year"}, Row).

-spec an_insert_reports_the_rows_it_wrote([{atom(), term()}]) -> ok.
an_insert_reports_the_rows_it_wrote(Config) ->
    Sql = ~"INSERT INTO minato_rows (name, count) VALUES ($1, $2), ($3, $4)",
    {ok, Result, Conn} = minato_query:query(conn(Config), Sql, [~"a", 1, ~"b", 2]),
    ?assertMatch(#{command := insert, num_rows := 2, rows := []}, Result),
    {ok, #{rows := Rows}, _Read} = minato_query:query(
        Conn, ~"SELECT name, count FROM minato_rows ORDER BY name", []
    ),
    ?assertEqual([{~"a", 1}, {~"b", 2}], Rows).

-spec a_failing_statement_leaves_the_connection_usable([{atom(), term()}]) -> ok.
a_failing_statement_leaves_the_connection_usable(Config) ->
    Sql = ~"INSERT INTO minato_rows (name, count) VALUES ($1, $2)",
    {ok, _Result, Conn} = minato_query:query(conn(Config), Sql, [~"a", 1]),
    {error, Reason, Again} = minato_query:query(Conn, Sql, [~"a", 2]),
    ?assertMatch({pgsql_error, #{code := ~"23505"}}, Reason),
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Again, ~"SELECT 1", [])).

-spec the_wrong_number_of_parameters_raises([{atom(), term()}]) -> ok.
the_wrong_number_of_parameters_raises(Config) ->
    Conn = conn(Config),
    ?assertError(
        {minato_query, #{reason := parameter_count_mismatch}},
        minato_query:query(Conn, ~"SELECT $1::int4, $2::int4", [1])
    ),
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Conn, ~"SELECT 1", [])).

-spec rows_can_be_maps([{atom(), term()}]) -> ok.
rows_can_be_maps(Config) ->
    Opts = #{return_rows_as_maps => true, column_name_as_atom => true},
    Sql = ~"SELECT 1 AS one, 'ok'::text AS word",
    {ok, #{rows := [Row]}, _Conn} = minato_query:query(conn(Config), Sql, [], Opts),
    ?assertEqual(#{one => 1, word => ~"ok"}, Row).

-spec a_prepared_statement_runs_more_than_once([{atom(), term()}]) -> ok.
a_prepared_statement_runs_more_than_once(Config) ->
    Sql = ~"INSERT INTO minato_rows (name, count) VALUES ($1, $2)",
    {ok, Statement, Conn} = minato_query:prepare(conn(Config), ~"insert_row", Sql),
    {ok, _First, Once} = minato_query:execute(Conn, Statement, [~"a", 1]),
    {ok, _Second, Twice} = minato_query:execute(Once, Statement, [~"b", 2]),
    {ok, #{rows := Rows}, _Read} = minato_query:query(
        Twice, ~"SELECT count FROM minato_rows ORDER BY name", []
    ),
    ?assertEqual([{1}, {2}], Rows).

-spec a_closed_statement_is_gone([{atom(), term()}]) -> ok.
a_closed_statement_is_gone(Config) ->
    {ok, Statement, Conn} = minato_query:prepare(conn(Config), ~"one", ~"SELECT 1"),
    {ok, Closed} = minato_query:close(Conn, Statement),
    {error, Reason, Usable} = minato_query:execute(Closed, Statement, []),
    ?assertMatch({pgsql_error, #{code := ~"26000"}}, Reason),
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Usable, ~"SELECT 1", [])).

-spec an_empty_statement_is_not_an_error([{atom(), term()}]) -> ok.
an_empty_statement_is_not_an_error(Config) ->
    {ok, Result, _Conn} = minato_query:query(conn(Config), ~"", []),
    ?assertMatch(#{command := empty, rows := []}, Result).

-spec a_statement_past_its_deadline_is_cancelled([{atom(), term()}]) -> ok.
a_statement_past_its_deadline_is_cancelled(Config) ->
    Started = erlang:monotonic_time(millisecond),
    Answer = minato_query:query(conn(Config), ~"SELECT pg_sleep(30)", [], #{timeout => 300}),
    Elapsed = erlang:monotonic_time(millisecond) - Started,
    ?assertMatch({error, {pgsql_error, #{code := ~"57014"}}, _Conn}, Answer),
    ?assert(Elapsed < 5000).

%% Rows that have not stopped arriving when the deadline passes, which a read
%% that timed out never notices. A PostgreSQL that is only sending a long
%% result takes the cancel, so the statement comes back cancelled and the
%% connection is kept; `minato_hostile_server_tests` has the server that does
%% not.
-spec a_result_still_arriving_at_its_deadline_is_cancelled([{atom(), term()}]) -> ok.
a_result_still_arriving_at_its_deadline_is_cancelled(Config) ->
    Sql = ~"SELECT i, repeat('x', 100) FROM generate_series(1, 100000000) AS i",
    Started = erlang:monotonic_time(millisecond),
    Answer = minato_query:query(conn(Config), Sql, [], #{timeout => 300}),
    Elapsed = erlang:monotonic_time(millisecond) - Started,
    ?assertMatch({error, {pgsql_error, #{code := ~"57014"}}, _Conn}, Answer),
    ?assert(Elapsed < 5000),
    {error, _Reason, Cancelled} = Answer,
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Cancelled, ~"SELECT 1", [])).

-spec a_cancelled_statement_leaves_the_connection_usable([{atom(), term()}]) -> ok.
a_cancelled_statement_leaves_the_connection_usable(Config) ->
    Sql = ~"SELECT pg_sleep(30)",
    {error, _Reason, Cancelled} = minato_query:query(conn(Config), Sql, [], #{timeout => 300}),
    ?assertEqual(idle, minato_txn:status(Cancelled)),
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Cancelled, ~"SELECT 1", [])).

-spec the_connection_timeout_is_the_default_deadline([{atom(), term()}]) -> ok.
the_connection_timeout_is_the_default_deadline(_Config) ->
    {ok, Conn} = minato_conn:connect((opts())#{timeout => 300}),
    Answer = minato_query:query(Conn, ~"SELECT pg_sleep(30)", []),
    ?assertMatch({error, {pgsql_error, #{code := ~"57014"}}, _Conn}, Answer),
    {error, _Reason, Usable} = Answer,
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Usable, ~"SELECT 1", [])),
    ok = minato_conn:close(Usable).

-spec a_transaction_survives_a_cancelled_statement([{atom(), term()}]) -> ok.
a_transaction_survives_a_cancelled_statement(Config) ->
    {ok, Open} = minato_txn:open(conn(Config)),
    Sql = ~"SELECT pg_sleep(30)",
    {error, _Reason, Cancelled} = minato_query:query(Open, Sql, [], #{timeout => 300}),
    ?assertEqual(failed, minato_txn:status(Cancelled)),
    {ok, Rolled} = minato_txn:rollback(Cancelled),
    ?assertEqual(idle, minato_txn:status(Rolled)),
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Rolled, ~"SELECT 1", [])).

%%----------------------------------------------------------------------
%% A value that does not fit is the caller's mistake, not the connection's
%%----------------------------------------------------------------------

%% The caller of a function that raised still holds the connection it passed
%% in, and nothing newer, so every case here carries on with that one.
-spec a_parameter_that_will_not_encode_leaves_the_connection_ready([{atom(), term()}]) -> ok.
a_parameter_that_will_not_encode_leaves_the_connection_ready(Config) ->
    Conn = conn(Config),
    ?assertError(
        {minato_codec, #{type := int4}},
        minato_query:query(Conn, ~"SELECT $1::int4", [~"not a number"])
    ),
    ?assertMatch({ok, [#{rows := [{1}]}], _Read}, minato_query:simple(Conn, ~"SELECT 1")),
    ?assertMatch({ok, #{rows := [{2}]}, _Read}, minato_query:query(Conn, ~"SELECT $1::int4", [2])).

%% The `Parse` was sent before the parameter was looked at, and the server
%% keeps the exchange, and the transaction it runs in, open until `Sync`. From
%% a second connection that is a backend that never went back to idle.
-spec a_parameter_that_will_not_encode_leaves_nothing_open_on_the_server([{atom(), term()}]) ->
    ok.
a_parameter_that_will_not_encode_leaves_nothing_open_on_the_server(Config) ->
    Conn = conn(Config),
    {ok, #{rows := [{Backend}]}, _Read} = minato_query:query(Conn, ~"SELECT pg_backend_pid()", []),
    ?assertError(
        {minato_codec, _Report},
        minato_query:query(Conn, ~"SELECT $1::int4", [~"not a number"])
    ),
    ?assertEqual([{~"idle", null}], activity(Backend)).

%% A statement parsed for the call is named from a counter in the connection,
%% and the connection that counted went with the raise. Left on the server, the
%% next statement would be parsed under the same name and refused with 42P05.
-spec a_cached_statement_refused_over_a_parameter_keeps_nothing([{atom(), term()}]) -> ok.
a_cached_statement_refused_over_a_parameter_keeps_nothing(Config) ->
    Conn = conn(Config),
    ?assertError(
        {minato_codec, _Report},
        minato_query:cached(Conn, ~"SELECT $1::int4", [~"not a number"])
    ),
    ?assertError(
        {minato_query, #{reason := parameter_count_mismatch}},
        minato_query:cached(Conn, ~"SELECT $1::int4, $2::int4", [1])
    ),
    {ok, [#{rows := [{Kept}]}], _Read} =
        minato_query:simple(Conn, ~"SELECT count(*) FROM pg_prepared_statements"),
    ?assertEqual(0, Kept),
    {ok, #{rows := [{3}]}, Cached} = minato_query:cached(Conn, ~"SELECT $1::int4 + 1", [2]),
    ?assertEqual({1, 64}, minato_conn:statements(Cached)).

-spec a_prepared_statement_refused_over_a_parameter_runs_again([{atom(), term()}]) -> ok.
a_prepared_statement_refused_over_a_parameter_runs_again(Config) ->
    {ok, Statement, Conn} = minato_query:prepare(conn(Config), ~"by_number", ~"SELECT $1::int4"),
    ?assertError({minato_codec, _Report}, minato_query:execute(Conn, Statement, [~"no"])),
    ?assertMatch({ok, #{rows := [{4}]}, _Read}, minato_query:execute(Conn, Statement, [4])).

%% A numeric too large for a float is one the server sends and the options
%% asked for cannot hold. It arrives in the middle of a result that takes many
%% reads, so most of the answer is still on its way when the raise happens.
-spec a_value_that_will_not_decode_is_read_past([{atom(), term()}]) -> ok.
a_value_that_will_not_decode_is_read_past(Config) ->
    Conn = conn(Config),
    Sql =
        ~"SELECT CASE WHEN i = 7 THEN '1e400'::numeric ELSE i::numeric END FROM generate_series(1, 50000) AS i",
    ?assertError(
        {minato_codec, #{type := numeric}},
        minato_query:query(Conn, Sql, [], #{numeric_format => float})
    ),
    ?assertMatch({ok, #{rows := [{1}]}, _Read}, minato_query:query(Conn, ~"SELECT 1", [])),
    ?assertError(
        {minato_codec, #{type := numeric}},
        minato_query:cached(Conn, Sql, [], #{numeric_format => float})
    ),
    ?assertMatch({ok, #{rows := [{2}]}, _Read}, minato_query:cached(Conn, ~"SELECT 2", [])).

-spec a_value_that_will_not_decode_in_a_simple_query_is_read_past([{atom(), term()}]) -> ok.
a_value_that_will_not_decode_in_a_simple_query_is_read_past(Config) ->
    Conn = conn(Config),
    Sql = ~"SELECT 1; SELECT '1e400'::numeric FROM generate_series(1, 50000); SELECT 3",
    ?assertError(
        {minato_codec, #{type := numeric}},
        minato_query:simple(Conn, Sql, #{numeric_format => float})
    ),
    ?assertMatch({ok, [#{rows := [{4}]}], _Read}, minato_query:simple(Conn, ~"SELECT 4")).

%% The statement ran; it is the answer that could not be read. A transaction
%% it ran in is therefore still open and still good.
-spec a_value_that_will_not_decode_keeps_the_transaction([{atom(), term()}]) -> ok.
a_value_that_will_not_decode_keeps_the_transaction(Config) ->
    {ok, Open} = minato_txn:open(conn(Config)),
    {ok, _Result, Written} = minato_query:query(
        Open, ~"INSERT INTO minato_rows (name, count) VALUES ($1, $2)", [~"kept", 1]
    ),
    ?assertError(
        {minato_codec, _Report},
        minato_query:query(Written, ~"SELECT '1e400'::numeric", [], #{numeric_format => float})
    ),
    {ok, Committed} = minato_txn:commit(Written),
    ?assertMatch(
        {ok, #{rows := [{~"kept"}]}, _Read},
        minato_query:query(Committed, ~"SELECT name FROM minato_rows", [])
    ).

%% A session that ran `LISTEN` is sent a `NotificationResponse` whenever one
%% is raised, and an idle one finds it in front of the answer to its next
%% statement.
-spec a_notification_waiting_on_the_connection_does_not_stop_a_statement([{atom(), term()}]) ->
    ok.
a_notification_waiting_on_the_connection_does_not_stop_a_statement(_Config) ->
    {ok, Conn} = minato_conn:connect(opts()),
    {ok, _Listening, Listening} = minato_query:simple(Conn, ~"LISTEN minato_waiting"),
    {ok, Other} = minato_conn:connect(opts()),
    {ok, _Notified, Notified} = minato_query:simple(Other, ~"NOTIFY minato_waiting, 'one'"),
    ok = minato_conn:close(Notified),
    ok = timer:sleep(200),
    {ok, #{rows := Unnamed}, Read} = minato_query:query(Listening, ~"SELECT $1::int4", [1]),
    {ok, _Again, Again} = minato_query:simple(Read, ~"NOTIFY minato_waiting, 'two'"),
    {ok, Statement, Prepared} = minato_query:prepare(Again, ~"waiting", ~"SELECT $1::int4"),
    {ok, #{rows := Named}, Done} = minato_query:execute(Prepared, Statement, [2]),
    ok = minato_conn:close(Done),
    ?assertEqual({[{1}], [{2}]}, {Unnamed, Named}).

activity(Backend) ->
    {ok, Observer} = minato_conn:connect(opts()),
    {ok, #{rows := Rows}, Read} = minato_query:query(
        Observer, ~"SELECT state, xact_start::text FROM pg_stat_activity WHERE pid = $1", [Backend]
    ),
    ok = minato_conn:close(Read),
    Rows.

%%----------------------------------------------------------------------
%% Where the server is
%%----------------------------------------------------------------------

conn(Config) ->
    {conn, Conn} = lists:keyfind(conn, 1, Config),
    Conn.

schema() ->
    ~"""
    DROP TABLE IF EXISTS minato_rows;
    CREATE TABLE minato_rows (
        name text PRIMARY KEY,
        count int4 NOT NULL
    )
    """.

opts() ->
    #{
        host => env("MINATO_PG_HOST", "127.0.0.1"),
        port => list_to_integer(env("MINATO_PG_PORT", "55432")),
        user => list_to_binary(env("MINATO_PG_USER", "minato")),
        password => list_to_binary(env("MINATO_PG_PASSWORD", "minato")),
        database => list_to_binary(env("MINATO_PG_DATABASE", "minato_test")),
        timeout => ?TIMEOUT
    }.

env(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        "" -> Default;
        Value -> Value
    end.
