-module(minato_listener).
-moduledoc """
`LISTEN` on a connection of its own, delivered to subscribing processes.

A notification arrives when the server decides, not when a caller asks, so
somebody has to be holding the connection and reading it. That is what this
process is. It owns one connection, keeps it under `minato_conn:activate/1` so
the bytes arrive as messages, and sends what it decodes to whoever subscribed.

```erlang
ok = minato_listener:listen(events, ~"job_ready"),
receive
    {minato_notification, ~"job_ready", Payload, _Pid} -> Payload
end.
```

The connection is this process's and nothing else runs on it. `LISTEN` is
session state: a notification is delivered to the session that registered for
it, so a pooled connection would deliver to whichever caller happened to hold it
next, which is to say nowhere.

## Subscribers

Subscribing is per process, and the process is monitored: a subscriber that dies
is dropped, and a channel nobody is left listening to is `UNLISTEN`ed. Otherwise
a supervisor restarting a worker in a loop leaves the server delivering to a
session where nothing is waiting.

## Notifications get missed

A connection that drops takes its subscriptions with it, and anything the server
published while it was gone is gone: `NOTIFY` is fire and forget, with no
replay. This process reconnects with backoff, each wait a random time in the
upper half of what the backoff allows, `LISTEN`s again for every channel
that still has a subscriber, and then tells each subscriber
`{minato_listener, Name, resubscribed}`.

A connection is dropped by more than the socket closing. A `LISTEN` or
`UNLISTEN` that gets no answer, and bytes from the server that are not a
message, end it the same way: closed, reconnected, resubscribed and announced.
`listen/2` on a connection lost that way answers `{error, Reason}`, the
socket's own or `{minato_protocol, Why}`, and the
caller subscribes again once it is back, as it would after `{error,
not_connected}`.

That message is the point. A consumer that treats notifications as the only way
it learns anything will silently stall; one that is told it was disconnected can
go and look. `NOTIFY` is a hint that something changed, and a poll it makes
faster - never the only path.
""".

-behaviour(gen_server).

-export([start_link/2, listen/2, unlisten/2, channels/1, stop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

-include_lib("kernel/include/logger.hrl").

-define(MINIMUM_BACKOFF, 100).
-define(MAXIMUM_BACKOFF, 30000).
-define(CALL_TIMEOUT, 5000).

-record(state, {
    name :: name(),
    opts :: minato_conn:opts(),
    conn :: minato_conn:conn() | undefined,
    channels = #{} :: #{binary() => #{pid() => reference()}},
    backoff = ?MINIMUM_BACKOFF :: pos_integer(),
    retrying = false :: boolean()
}).

-doc "How the listener is registered and asked for.".
-type name() :: atom().

-doc """
What to connect to.

```erlang
#{connection := minato_conn:opts()}
```

Passed to `minato_conn:connect/1` unchanged. One connection, held for the life
of the listener. A `connection` that is missing, not a map, or has no `user`
stops the listener with `invalid_connection`, and one with an option
`minato_conn:validate/1` refuses stops it with `{invalid_option, Key}`, as does
any key here other than `connection`: `{invalid_option, not_an_atom}` for one
that is not an atom.
""".
-type opts() :: #{connection := minato_conn:opts()}.

-doc """
What a subscriber receives.

The payload is whatever `NOTIFY` was given, and the pid is the server side
process that sent it, which is how a subscriber tells its own writes from
somebody else's. Both binaries are copies, so keeping one keeps nothing else.

PostgreSQL asks for no privilege to `NOTIFY`: any role that can connect to the
database can publish on any channel, with any payload. A payload is input from
whoever that is, to be checked like any other, and never a statement of fact.
""".
-type notification() ::
    {minato_notification, Channel :: binary(), Payload :: binary(), From :: integer()}.

-export_type([name/0, opts/0, notification/0]).

-doc "Start a listener under a supervisor.".
-spec start_link(name(), opts()) -> gen_server:start_ret().
start_link(Name, Opts) ->
    gen_server:start_link({local, Name}, ?MODULE, {Name, Opts}, []).

-doc """
Subscribe the calling process to a channel.

Answers `ok` once the server has acknowledged the `LISTEN`, so a caller that
gets `ok` is registered rather than about to be. A channel already listened to
costs no round trip.

The name is quoted rather than interpolated, so a channel name from outside is
a channel name and not a statement. The server cuts a name off at 63 bytes and
publishes under what is left, so a longer one is subscribed to and never heard
from.

A name that is not a binary, or that holds a null byte, cannot be a channel:
`{error, {invalid_channel, not_a_binary}}` and `{error, {invalid_channel,
null_byte}}`. The listener is not asked, so neither costs it its connection or
another subscriber a notification.
""".
-spec listen(name(), binary()) -> ok | {error, term()}.
listen(Name, Channel) ->
    case channel(Channel) of
        ok -> call(Name, {listen, Channel, self()});
        {error, Reason} -> {error, Reason}
    end.

-doc """
Stop the calling process's subscription.

The channel is `UNLISTEN`ed when the last subscriber to it goes. A name that
cannot be a channel is refused as `listen/2` refuses it.
""".
-spec unlisten(name(), binary()) -> ok | {error, term()}.
unlisten(Name, Channel) ->
    case channel(Channel) of
        ok -> call(Name, {unlisten, Channel, self()});
        {error, Reason} -> {error, Reason}
    end.

-spec channel(term()) -> ok | {error, {invalid_channel, not_a_binary | null_byte}}.
channel(Channel) when is_binary(Channel) ->
    case binary:match(Channel, <<0>>) of
        nomatch -> ok;
        _Found -> {error, {invalid_channel, null_byte}}
    end;
channel(_NotText) ->
    {error, {invalid_channel, not_a_binary}}.

-doc "Every channel with a subscriber, and how many each has.".
-spec channels(name()) -> #{binary() => non_neg_integer()}.
channels(Name) ->
    call(Name, channels).

-spec call(name(), term()) -> dynamic().
call(Name, Message) ->
    gen_server:call(Name, Message, ?CALL_TIMEOUT).

-doc "Stop the listener and close its connection.".
-spec stop(name()) -> ok.
stop(Name) ->
    gen_server:stop(Name).

%%----------------------------------------------------------------------
%% gen_server
%%----------------------------------------------------------------------

-doc false.
-spec format_status(gen_server:format_status()) -> gen_server:format_status().
format_status(Status) ->
    minato_conn:scrubbed(Status).

%% Options can come from the environment, so anything reaches here. The reason
%% never carries the options: they hold the password.
-doc false.
-spec init({name(), dynamic()}) ->
    {ok, #state{}} | {stop, invalid_connection | {invalid_option, atom()}}.
%% A crash report prints the mailbox as it is, without `format_status/1`, and a
%% connection queued there holds the SQL of its statements and its cancel key.
%% A sensitive process has no mailbox to print, and cannot be traced.
init({Name, Opts}) ->
    _ = process_flag(sensitive, true),
    starting(Name, minato_secret:opened(Opts)).

-spec starting(name(), dynamic()) ->
    {ok, #state{}} | {stop, invalid_connection | {invalid_option, atom()}}.
starting(Name, #{connection := #{user := _} = Connection} = Opts) ->
    Others = lists:sort(maps:keys(maps:remove(connection, Opts))),
    case {Others, minato_conn:validate(Connection)} of
        {[], ok} ->
            process_flag(trap_exit, true),
            {ok, connect(#state{name = Name, opts = minato_secret:connection(Connection)})};
        {[Key | _Others], _Connection} when is_atom(Key) ->
            {stop, {invalid_option, Key}};
        {[_NotAnAtom | _Others], _Connection} ->
            {stop, {invalid_option, not_an_atom}};
        {[], {error, Reason}} ->
            {stop, Reason}
    end;
starting(_Name, _Opts) ->
    {stop, invalid_connection}.

-type request() ::
    {listen, binary(), pid()}
    | {unlisten, binary(), pid()}
    | channels.

-doc false.
-spec handle_call(request(), gen_server:from(), #state{}) -> {reply, term(), #state{}}.
handle_call({listen, Channel, Pid}, _From, State) ->
    subscribe(State, Channel, Pid);
handle_call({unlisten, Channel, Pid}, _From, State) ->
    unsubscribe(State, Channel, Pid);
handle_call(channels, _From, #state{channels = Channels} = State) ->
    {reply, maps:map(fun(_Channel, Subscribers) -> map_size(Subscribers) end, Channels), State};
handle_call(Message, _From, State) ->
    {reply, {error, {unknown_call, Message}}, State}.

-doc false.
-spec handle_cast(term(), #state{}) -> {noreply, #state{}}.
handle_cast(_Message, State) ->
    {noreply, State}.

-type info() ::
    reconnect
    | {'DOWN', reference(), process, pid(), term()}
    | {tcp | ssl, term(), binary()}
    | {tcp_closed | ssl_closed, term()}
    | {tcp_error | ssl_error, term(), term()}.

-doc false.
-spec handle_info(info(), #state{}) -> {noreply, #state{}}.
handle_info(reconnect, #state{conn = undefined} = State) ->
    {noreply, connect(State#state{retrying = false})};
handle_info(reconnect, State) ->
    {noreply, State#state{retrying = false}};
handle_info({'DOWN', _Ref, process, Pid, _Reason}, State) ->
    {noreply, reactivated(gone(State, Pid))};
handle_info(_Message, #state{conn = undefined} = State) ->
    {noreply, State};
%% Bytes that are not a message leave nothing after them that can be read, so
%% they are a connection that dropped, not a reason to stop: a listener that
%% stopped would take every subscription with it and tell nobody.
handle_info(Message, #state{conn = Conn} = State) ->
    try minato_conn:handle_message(Conn, Message) of
        {messages, Messages, Read} -> {noreply, delivered(State#state{conn = Read}, Messages)};
        {closed, _Reason} -> {noreply, dropped(State)};
        ignore -> {noreply, State}
    catch
        error:{minato_protocol, #{reason := _Reason}} -> {noreply, dropped(State)}
    end.

-doc false.
-spec terminate(term(), #state{}) -> ok.
terminate(_Reason, #state{conn = undefined}) ->
    ok;
terminate(_Reason, #state{conn = Conn}) ->
    minato_conn:close(Conn).

%%----------------------------------------------------------------------
%% Subscribing
%%----------------------------------------------------------------------

-spec subscribe(#state{}, binary(), pid()) -> {reply, ok | {error, term()}, #state{}}.
subscribe(#state{channels = Channels} = State, Channel, Pid) ->
    case maps:get(Channel, Channels, unlistened) of
        unlistened ->
            listened(State, Channel, Pid);
        Subscribers ->
            Watching = State#state{channels = Channels#{Channel => watched(Subscribers, Pid)}},
            {reply, ok, reactivated(Watching)}
    end.

-spec listened(#state{}, binary(), pid()) -> {reply, ok | {error, term()}, #state{}}.
listened(#state{conn = undefined} = State, _Channel, _Pid) ->
    {reply, {error, not_connected}, State};
listened(#state{channels = Channels} = State, Channel, Pid) ->
    case statement(State, <<"LISTEN ", (quoted(Channel))/binary>>) of
        {ok, Listening} ->
            Subscribers = watched(#{}, Pid),
            Watching = Listening#state{channels = Channels#{Channel => Subscribers}},
            {reply, ok, reactivated(Watching)};
        {error, Reason, Failed} ->
            {reply, {error, Reason}, reactivated(Failed)}
    end.

-spec unsubscribe(#state{}, binary(), pid()) -> {reply, ok, #state{}}.
unsubscribe(#state{channels = Channels} = State, Channel, Pid) ->
    case maps:get(Channel, Channels, unlistened) of
        unlistened -> {reply, ok, reactivated(State)};
        Subscribers -> {reply, ok, reactivated(without(State, Channel, Subscribers, Pid))}
    end.

-spec without(#state{}, binary(), #{pid() => reference()}, pid()) -> #state{}.
without(#state{channels = Channels} = State, Channel, Subscribers, Pid) ->
    case maps:get(Pid, Subscribers, unsubscribed) of
        unsubscribed ->
            State#state{channels = Channels};
        Monitor ->
            true = erlang:demonitor(Monitor, [flush]),
            remaining(State, Channel, maps:remove(Pid, Subscribers))
    end.

-spec remaining(#state{}, binary(), #{pid() => reference()}) -> #state{}.
remaining(#state{channels = Channels} = State, Channel, Subscribers) when
    map_size(Subscribers) > 0
->
    State#state{channels = Channels#{Channel => Subscribers}};
remaining(#state{channels = Channels} = State, Channel, _None) ->
    Dropped = State#state{channels = maps:remove(Channel, Channels)},
    case statement(Dropped, <<"UNLISTEN ", (quoted(Channel))/binary>>) of
        {ok, Quiet} -> Quiet;
        {error, _Reason, Failed} -> Failed
    end.

-spec watched(#{pid() => reference()}, pid()) -> #{pid() => reference()}.
watched(Subscribers, Pid) ->
    case maps:is_key(Pid, Subscribers) of
        true -> Subscribers;
        false -> Subscribers#{Pid => erlang:monitor(process, Pid)}
    end.

-spec gone(#state{}, pid()) -> #state{}.
gone(#state{channels = Channels} = State, Pid) ->
    Listening = [Channel || Channel := Subscribers <- Channels, maps:is_key(Pid, Subscribers)],
    dropped_from(State, Listening, Pid).

-spec dropped_from(#state{}, [binary()], pid()) -> #state{}.
dropped_from(State, [], _Pid) ->
    State;
dropped_from(#state{channels = Channels} = State, [Channel | Rest], Pid) ->
    Subscribers = maps:get(Channel, Channels, #{}),
    dropped_from(without(State, Channel, Subscribers, Pid), Rest, Pid).

%%----------------------------------------------------------------------
%% Delivering
%%----------------------------------------------------------------------

-spec delivered(#state{}, [minato_protocol:backend()]) -> #state{}.
delivered(State, []) ->
    reactivated(State);
delivered(State, [{notification_response, From, Channel, Payload} | Rest]) ->
    ok = notify(State, Channel, Payload, From),
    delivered(State, Rest);
delivered(State, [_Message | Rest]) ->
    delivered(State, Rest).

-spec notify(#state{}, binary(), binary(), integer()) -> ok.
notify(#state{name = Name, channels = Channels}, Read, Carried, From) ->
    Subscribers = maps:get(Read, Channels, #{}),
    Channel = binary:copy(Read),
    Payload = binary:copy(Carried),
    _ = [Pid ! {minato_notification, Channel, Payload, From} || Pid := _Monitor <- Subscribers],
    minato_telemetry:event(
        [minato, notification, received],
        #{subscribers => map_size(Subscribers), bytes => byte_size(Payload)},
        #{listener => Name, channel => Channel}
    ).

-spec announce(#state{}) -> ok.
announce(#state{name = Name, channels = Channels} = State) ->
    ?LOG_WARNING(
        #{
            event => listener_resubscribed,
            listener => Name,
            channels => maps:keys(Channels),
            missed => notifications_while_disconnected
        },
        #{domain => [minato]}
    ),
    ok = minato_telemetry:event(
        [minato, listener, reconnected],
        #{channels => map_size(Channels)},
        #{listener => Name}
    ),
    announced(State).

-spec announced(#state{}) -> ok.
announced(#state{name = Name, channels = Channels}) ->
    _ = [
        Pid ! {minato_listener, Name, resubscribed}
     || _Channel := Subscribers <- Channels, Pid := _Monitor <- Subscribers
    ],
    ok.

%%----------------------------------------------------------------------
%% The connection
%%----------------------------------------------------------------------

-spec connect(#state{}) -> #state{}.
connect(#state{opts = Opts} = State) ->
    case minato_conn:attempt(Opts) of
        {ok, Conn} -> resubscribe(State#state{conn = Conn, backoff = ?MINIMUM_BACKOFF});
        {error, _Reason} -> retry(State#state{conn = undefined})
    end.

-spec resubscribe(#state{}) -> #state{}.
resubscribe(#state{channels = Channels} = State) ->
    case listening(State, maps:keys(Channels)) of
        {ok, Listening} ->
            ok = announce(Listening),
            reactivated(Listening);
        {error, _Reason, Failed} ->
            retry(disconnected(Failed))
    end.

-spec listening(#state{}, [binary()]) -> {ok, #state{}} | {error, term(), #state{}}.
listening(State, []) ->
    {ok, State};
listening(State, [Channel | Rest]) ->
    case statement(State, <<"LISTEN ", (quoted(Channel))/binary>>) of
        {ok, Listening} -> listening(Listening, Rest);
        {error, Reason, Failed} -> {error, Reason, Failed}
    end.

-spec statement(#state{}, binary()) -> {ok, #state{}} | {error, term(), #state{}}.
statement(#state{conn = undefined} = State, _Sql) ->
    {error, not_connected, State};
%% A statement that comes back without a connection has lost it, to the socket
%% or to an answer that was not one. Either way the connection is closed and
%% another is on its way, so the channels still subscribed are listened to
%% again and their subscribers are told.
statement(#state{conn = Conn} = State, Sql) ->
    try reading(Conn, Sql) of
        {ok, _Results, Ran} -> {ok, State#state{conn = Ran}};
        {error, Reason, Ran} -> {error, Reason, State#state{conn = Ran}};
        {error, Reason} -> {error, Reason, dropped(State)}
    catch
        error:{minato_protocol, #{reason := Reason}} ->
            {error, {minato_protocol, Reason}, dropped(State)}
    end.

-spec reading(minato_conn:conn(), binary()) ->
    {ok, [minato_protocol:result()], minato_conn:conn()}
    | {error, term(), minato_conn:conn()}
    | {error, term()}.
reading(Conn, Sql) ->
    case minato_conn:deactivate(Conn) of
        {ok, Passive} -> minato_query:simple(Passive, Sql);
        {error, Reason} -> {error, Reason}
    end.

-spec reactivated(#state{}) -> #state{}.
reactivated(#state{conn = undefined} = State) ->
    State;
reactivated(#state{conn = Conn} = State) ->
    case minato_conn:activate(Conn) of
        {ok, Active} -> State#state{conn = Active};
        {error, _Reason} -> dropped(State)
    end.

-spec dropped(#state{}) -> #state{}.
dropped(State) ->
    retry(disconnected(State)).

-spec disconnected(#state{}) -> #state{}.
disconnected(#state{conn = undefined} = State) ->
    State;
disconnected(#state{conn = Conn} = State) ->
    ok = minato_conn:close(Conn),
    State#state{conn = undefined}.

-spec retry(#state{}) -> #state{}.
retry(#state{retrying = true} = State) ->
    State;
retry(#state{backoff = Delay} = State) ->
    _ = erlang:send_after(minato_backoff:spread(Delay), self(), reconnect),
    State#state{backoff = longer(Delay), retrying = true}.

-spec longer(pos_integer()) -> pos_integer().
longer(Delay) when Delay * 2 >= ?MAXIMUM_BACKOFF ->
    ?MAXIMUM_BACKOFF;
longer(Delay) ->
    Delay * 2.

-spec quoted(binary()) -> binary().
quoted(Channel) ->
    Escaped = binary:replace(Channel, ~"\"", ~"\"\"", [global]),
    <<$", Escaped/binary, $">>.
