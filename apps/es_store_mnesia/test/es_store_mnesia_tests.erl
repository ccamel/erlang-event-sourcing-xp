-module(es_store_mnesia_tests).

-include_lib("eunit/include/eunit.hrl").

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
        fun replace_legacy_snapshot_table/0
    ]}.

snapshot_store_test_() ->
    Backend = #{
        module => es_store_mnesia,
        corrupt => fun corrupt_snapshot/1,
        reopen => fun() ->
            ok = es_store_mnesia:stop(),
            ok = es_store_mnesia:start()
        end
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

reject_corrupted_event() ->
    Stream = {user, <<"corrupt">>},
    #{data := Data} = Event = event(Stream),
    Key = es_contract_event_envelope:key(Event),
    {ok, 1} = es_store_mnesia:append(Stream, 0, [Event]),
    [Row] = mnesia:dirty_read(?EVENT_TABLE, Key),
    Corrupt = setelement(6, Row, Event#{data := maps:remove(schema_version, Data)}),
    ok = mnesia:dirty_write(?EVENT_TABLE, Corrupt),
    Range = es_contract_range:new(0, infinity),
    ?assertMatch(
        {error, {corrupted_event, _}}, es_store_mnesia:fold(Stream, fun collect/3, [], Range)
    ),
    ?assertMatch({error, {corrupted_event, _}}, es_store_mnesia:fold_all(fun collect/3, [], Range)),
    ?assertMatch({error, {corrupted_event, _}}, es_store_mnesia:append(Stream, 1, [])),
    ?assertEqual([Corrupt], mnesia:dirty_read(?EVENT_TABLE, Key)).

event(Stream) ->
    Command = es_contract_command_envelope:new(Stream, es_contract_command:new(test, 1, #{})),
    es_contract_event_envelope:new(Command, 1, 0, es_contract_event:new(created, 2, #{})).

collect(Event, _, Acc) ->
    [Event | Acc].
