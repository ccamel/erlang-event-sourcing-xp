-module(es_store_mnesia_tests).

-include_lib("eunit/include/eunit.hrl").

-export([run_case/1]).

-define(EVENT_TABLE, es_store_mnesia_cache_test_events).
-define(SNAPSHOT_TABLE, es_store_mnesia_cache_test_snapshots).
-define(POSITION_COUNTER_TABLE, es_store_mnesia_cache_test_position_counter).

-define(EVENT_TABLE_NAME_KEY, {es_store_mnesia, event_table_name}).
-define(SNAPSHOT_TABLE_NAME_KEY, {es_store_mnesia, snapshot_table_name}).
-define(POSITION_COUNTER_TABLE_NAME_KEY, {es_store_mnesia, position_counter_table_name}).

store_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun table_name_cache/0,
        fun exact_stream_keys/0,
        fun reject_legacy_table/0,
        fun reject_corrupted_event/0,
        fun reject_nested_transactions/0,
        fun reject_mismatched_positions/0,
        fun replace_legacy_snapshot_table/0
    ]}.

event_store_test_() ->
    {setup, fun es_mnesia_barrier:start/0, fun peer:stop/1, fun(Peer) ->
        [
            {Name,
                {timeout, 20, fun() ->
                    ok = peer:call(Peer, ?MODULE, run_case, [Name], 18000)
                end}}
         || {Name, _} <- cases()
        ]
    end}.

cases() ->
    Driver = #{
        module => es_store_mnesia,
        reopen => fun reopen/0,
        gap => fun gap/0,
        corrupt => fun corrupt/2,
        fail => fun read_only/1,
        interrupt => fun interrupt/2
    },
    es_event_store_cases:test_cases(Driver) ++
        [
            {"death before the first lock", fun before_lock/0},
            {"head conflicts and a retry dies", fun retry/0},
            {"head during decided coordinator recovery", fun recovery/0},
            {"late redo cannot overwrite a newer head", fun late_redo/0}
        ].

run_case(Name) ->
    {Name, Test} = lists:keyfind(Name, 1, cases()),
    ok = setup(),
    {ok, Session} = erl_debugger:register(self()),
    try
        Test(),
        ok
    after
        ok = erl_debugger:unregister(self(), Session),
        teardown(ok)
    end.

reopen() ->
    ok = es_store_mnesia:stop(),
    es_store_mnesia:start().

gap() ->
    {atomic, ok} = mnesia:transaction(fun() ->
        [Row] = mnesia:read(?POSITION_COUNTER_TABLE, 1, write),
        ok = mnesia:delete(?POSITION_COUNTER_TABLE, 1, write),
        mnesia:write(?POSITION_COUNTER_TABLE, setelement(2, Row, 3), write)
    end).

read_only(Append) ->
    {atomic, ok} = mnesia:change_table_access_mode(?EVENT_TABLE, read_only),
    try
        Append()
    after
        {atomic, ok} = mnesia:change_table_access_mode(?EVENT_TABLE, read_write)
    end.

interrupt(publishing, Append) ->
    %% Stop between two physical writes, after the commit decision.
    Point = {do_update_op, 3},
    {Pid, Ref, Resume} = es_mnesia_barrier:pause(Point, Append),
    ok = es_mnesia_barrier:arm(Point),
    Resume(),
    ok = es_mnesia_barrier:kill({Pid, Ref, es_mnesia_barrier:await(Point, Pid)}),
    fun mnesia_tm:sync/0;
interrupt(Point, Append) ->
    ok = es_mnesia_barrier:kill(es_mnesia_barrier:pause(Point, Append)),
    fun mnesia_tm:sync/0.

before_lock() ->
    S = {user, make_ref()},
    E = event(S),
    Writer = es_mnesia_barrier:pause({apply_fun, 3}, fun() -> es_store_mnesia:append(S, 0, [E]) end),
    ok = es_mnesia_barrier:kill(Writer),
    ?assertEqual({ok, 0}, es_store_mnesia:head(S)),
    ?assertEqual({ok, 1}, es_store_mnesia:append(S, 0, [E])).

retry() ->
    S = {user, make_ref()},
    E = event(S),
    Write = fun() -> es_store_mnesia:append(S, 0, [E]) end,
    Holder = es_mnesia_barrier:pause(before_publish, Write),
    %% A younger transaction conflicts with the still-held write lock.
    Restart = {restart, 9},
    Parent = self(),
    {Reader, Monitor, ReadAgain} = es_mnesia_barrier:pause(Restart, fun() ->
        Parent ! {head, es_store_mnesia:head(S)}
    end),
    {Pid, Ref, Retry} = es_mnesia_barrier:pause(Restart, Write),
    Body = {apply_fun, 3},
    ok = es_mnesia_barrier:arm(Body),
    Retry(),
    ok = es_mnesia_barrier:kill({Pid, Ref, es_mnesia_barrier:await(Body, Pid)}),
    ok = es_mnesia_barrier:kill(Holder),
    ReadAgain(),
    receive
        {head, Result} -> ?assertEqual({ok, 0}, Result)
    end,
    receive
        {'DOWN', Monitor, process, Reader, normal} -> ok
    end,
    ?assertEqual({ok, 1}, Write()).

recovery() ->
    S = {user, make_ref()},
    E = event(S),
    {Writer, _, _} =
        Pending = es_mnesia_barrier:pause(decided, fun() ->
            es_store_mnesia:append(S, 0, [E])
        end),
    Recover = {recover_coordinator, 2},
    ok = es_mnesia_barrier:arm(Recover),
    ok = es_mnesia_barrier:kill(Pending),
    Finish = es_mnesia_barrier:await(Recover, whereis(mnesia_tm)),
    Locks = mnesia:system_info(held_locks),
    ?assert(
        lists:member(Writer, [
            P
         || {{?POSITION_COUNTER_TABLE, global_position}, write, {tid, _, P}} <- Locks
        ])
    ),
    %% The manager cannot answer start_outer while resolving the dead writer.
    Parent = self(),
    {Reader, Monitor} = spawn_monitor(fun() ->
        receive
            go -> Parent ! {head, es_store_mnesia:head(S)}
        end
    end),
    1 = erlang:trace(Reader, true, [send]),
    Reader ! go,
    receive
        {trace, Reader, send, {{Reader, _}, start_outer}, _} -> ok
    end,
    receive
        {head, Premature} -> error({unresolved_head, Premature})
    after 0 -> ok
    end,
    Finish(),
    receive
        {head, Result} -> ?assertEqual({ok, 1}, Result)
    end,
    receive
        {'DOWN', Monitor, process, Reader, normal} -> ok
    end,
    ?assertEqual({ok, [{0, E}]}, es_store_mnesia:read_all({0, infinity}, 2)).

late_redo() ->
    S = {user, make_ref()},
    A = event(S),
    B = event(S, 2),
    C = event(S, 3),
    Pending = es_mnesia_barrier:pause(before_reply, fun() -> es_store_mnesia:append(S, 0, [A]) end),
    ?assertEqual({ok, 2}, es_store_mnesia:append(S, 1, [B])),
    ok = es_mnesia_barrier:kill(Pending),
    ok = mnesia_tm:sync(),
    ?assertEqual({ok, 2}, es_store_mnesia:head(S)),
    ?assertEqual({ok, 1}, es_store_mnesia:global_head()),
    ?assertEqual({ok, 3}, es_store_mnesia:append(S, 2, [C])),
    ?assertEqual({ok, [{0, A}, {1, B}, {2, C}]}, es_store_mnesia:read_all({0, infinity}, 3)).

snapshot_store_test_() ->
    Backend = #{
        module => es_store_mnesia,
        corrupt => fun corrupt_snapshot/1,
        reopen => fun reopen/0
    },
    {foreach, fun setup/0, fun teardown/1, es_snapshot_store_cases:test_cases(Backend)}.

corrupt_snapshot(Stream) ->
    [Row] = mnesia:dirty_read(?SNAPSHOT_TABLE, Stream),
    ok = mnesia:dirty_write(?SNAPSHOT_TABLE, setelement(4, Row, garbage)).

replace_legacy_snapshot_table() ->
    {atomic, ok} = mnesia:delete_table(?SNAPSHOT_TABLE),
    {atomic, ok} = mnesia:create_table(?SNAPSHOT_TABLE, [
        {attributes, [stream_id, sequence, timestamp, snapshot]},
        {record_name, snapshot_record},
        {type, set}
    ]),
    Stream = {user, <<"legacy">>},
    ok = mnesia:dirty_write(?SNAPSHOT_TABLE, {snapshot_record, Stream, 1, 0, #{state => old}}),
    ok = es_store_mnesia:start(),
    ?assertEqual(not_found, es_store_mnesia:load_latest(Stream, 1)),
    Snapshot = es_contract_snapshot:new(Stream, 1, 1, 0, state),
    ?assertEqual(ok, es_store_mnesia:store(Snapshot)),
    ?assertEqual({ok, Snapshot}, es_store_mnesia:load_latest(Stream, 1)),
    %% A snapshot table name pointing at other data must not drop it.
    application:set_env(es_store_mnesia, snapshot_table_name, ?POSITION_COUNTER_TABLE),
    ?assertError(
        {incompatible_snapshot_table, ?POSITION_COUNTER_TABLE}, es_store_mnesia:start()
    ),
    ?assert(lists:member(?POSITION_COUNTER_TABLE, mnesia:system_info(tables))).

setup() ->
    mnesia:start(),
    application:set_env(es_store_mnesia, event_table_name, ?EVENT_TABLE),
    application:set_env(es_store_mnesia, snapshot_table_name, ?SNAPSHOT_TABLE),
    application:set_env(
        es_store_mnesia, position_counter_table_name, ?POSITION_COUNTER_TABLE
    ),
    ok = es_store_mnesia:start().

teardown(_) ->
    ok = es_store_mnesia:stop(),
    application:unset_env(es_store_mnesia, event_table_name),
    application:unset_env(es_store_mnesia, snapshot_table_name),
    application:unset_env(es_store_mnesia, position_counter_table_name),
    {atomic, ok} = mnesia:delete_table(?EVENT_TABLE),
    {atomic, ok} = mnesia:delete_table(?SNAPSHOT_TABLE),
    {atomic, ok} = mnesia:delete_table(?POSITION_COUNTER_TABLE),
    ok.

table_name_cache() ->
    application:set_env(es_store_mnesia, event_table_name, ignored_event_table),
    application:set_env(es_store_mnesia, snapshot_table_name, ignored_snapshot_table),
    application:set_env(
        es_store_mnesia, position_counter_table_name, ignored_position_counter_table
    ),
    ?assertEqual(?EVENT_TABLE, persistent_term:get(?EVENT_TABLE_NAME_KEY)),
    ?assertEqual(?SNAPSHOT_TABLE, persistent_term:get(?SNAPSHOT_TABLE_NAME_KEY)),
    ?assertEqual(
        ?POSITION_COUNTER_TABLE,
        persistent_term:get(?POSITION_COUNTER_TABLE_NAME_KEY)
    ).

exact_stream_keys() ->
    Streams = [{user, 1}, {user, 1.0}, {user, '_'}, {user, #{a => 1}}, {user, #{a => 1, b => 2}}],
    Events = [{Stream, event(Stream)} || Stream <- Streams],
    lists:foreach(
        fun({Stream, Event}) ->
            ?assertEqual({ok, 1}, es_store_mnesia:append(Stream, 0, [Event]))
        end,
        Events
    ),
    ok = es_store_mnesia:stop(),
    ok = es_store_mnesia:start(),
    Range = es_contract_range:new(0, infinity),
    lists:foreach(
        fun({Stream, Event}) ->
            ?assertEqual({ok, [Event]}, es_store_mnesia:fold(Stream, fun collect/3, [], Range))
        end,
        Events
    ).

reject_legacy_table() ->
    Stream = {user, <<"legacy">>},
    Key = {Stream, 1},
    Legacy = #{stream_id => Stream, sequence => 1, event_id => <<1:128>>, payload => #{}},
    Row = {event_record, Key, Stream, 1, 0, Legacy},
    {atomic, ok} = mnesia:delete_table(?EVENT_TABLE),
    {atomic, ok} = mnesia:create_table(?EVENT_TABLE, [
        {attributes, [key, stream_id, sequence, position, event]},
        {record_name, event_record},
        {type, ordered_set}
    ]),
    ok = mnesia:dirty_write(?EVENT_TABLE, Row),
    ?assertError({incompatible_journal, ?EVENT_TABLE}, es_store_mnesia:start()),
    ?assertEqual([Row], mnesia:dirty_read(?EVENT_TABLE, Key)).

reject_nested_transactions() ->
    S = {user, make_ref()},
    E = event(S),
    {atomic, Results} = mnesia:transaction(fun() ->
        [es_store_mnesia:append(S, 0, [E]), es_store_mnesia:head(S)]
    end),
    Error = {error, {storage_failure, nested_transaction}},
    ?assertEqual([Error, Error], Results),
    ?assertEqual({ok, empty}, es_store_mnesia:global_head()).

reject_mismatched_positions() ->
    S = {user, make_ref()},
    {ok, 1} = es_store_mnesia:append(S, 0, [event(S)]),
    ok = mnesia:dirty_write(
        ?POSITION_COUNTER_TABLE, {journal_position, global_position, make_ref()}
    ),
    ?assertError({incompatible_journal, ?EVENT_TABLE}, es_store_mnesia:start()),
    ?assertMatch({error, {storage_failure, _}}, es_store_mnesia:head(S)),
    ?assertMatch({error, {storage_failure, _}}, es_store_mnesia:global_head()).

corrupt(Stream, Seq) ->
    Key = {#{Stream => true}, Seq},
    [{journal_row, Key, #{data := Data} = Event}] = mnesia:dirty_read(?EVENT_TABLE, Key),
    Corrupt = {journal_row, Key, Event#{data := maps:remove(schema_version, Data)}},
    ok = mnesia:dirty_write(?EVENT_TABLE, Corrupt),
    Corrupt.

reject_corrupted_event() ->
    Stream = {user, <<"corrupt">>},
    {ok, 1} = es_store_mnesia:append(Stream, 0, [event(Stream)]),
    {_, Key, _} = Corrupt = corrupt(Stream, 1),
    Range = es_contract_range:new(0, infinity),
    ?assertMatch(
        {error, {corrupted_event, _}}, es_store_mnesia:fold(Stream, fun collect/3, [], Range)
    ),
    ?assertMatch({error, {corrupted_event, _}}, es_store_mnesia:fold_all(fun collect/3, [], Range)),
    ?assertMatch(
        {error, {storage_failure, {corrupted_event, _}}}, es_store_mnesia:append(Stream, 1, [])
    ),
    ?assertEqual([Corrupt], mnesia:dirty_read(?EVENT_TABLE, Key)).

event(Stream) ->
    event(Stream, 1).

event(Stream, Seq) ->
    Command = es_contract_command_envelope:new(Stream, es_contract_command:new(test, 1, #{})),
    es_contract_event_envelope:new(Command, Seq, 0, es_contract_event:new(created, 2, #{})).

collect(Event, _, Acc) ->
    [Event | Acc].
