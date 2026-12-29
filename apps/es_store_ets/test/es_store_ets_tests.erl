-module(es_store_ets_tests).

-include_lib("eunit/include/eunit.hrl").

-define(EVENT_TABLE, es_store_ets_test_events).
-define(SNAPSHOT_TABLE, es_store_ets_test_snapshots).
-define(POSITION_COUNTER_TABLE, es_store_ets_test_position_counter).
-define(STREAM_SEQUENCE_TABLE, es_store_ets_test_stream_sequences).

store_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun stop_is_idempotent/0,
        fun rebuild_stream_heads/0,
        fun exact_stream_keys/0,
        fun reject_legacy_table/0,
        fun reject_corrupted_event/0
    ]}.

snapshot_store_test_() ->
    Backend = #{
        module => es_store_ets,
        corrupt => fun corrupt_snapshot/1,
        reopen => fun() -> ok = es_store_ets:start() end
    },
    Setup = fun() ->
        setup(),
        ok = es_store_ets:start()
    end,
    Stopped = {"a stopped store reports failures", fun stopped_snapshot_store/0},
    {foreach, Setup, fun teardown/1, [Stopped | es_snapshot_store_cases:test_cases(Backend)]}.

corrupt_snapshot(Stream) ->
    [Row] = ets:lookup(?SNAPSHOT_TABLE, Stream),
    true = ets:insert(?SNAPSHOT_TABLE, setelement(4, Row, garbage)).

stopped_snapshot_store() ->
    ok = es_store_ets:stop(),
    Stream = {user, <<"stopped">>},
    ?assertMatch(
        {error, {storage_failure, _}},
        es_store_ets:store(es_contract_snapshot:new(Stream, 1, 1, 0, state))
    ),
    ?assertMatch({error, {storage_failure, _}}, es_store_ets:load_latest(Stream, 1)).

setup() ->
    application:set_env(es_store_ets, event_table_name, ?EVENT_TABLE),
    application:set_env(es_store_ets, snapshot_table_name, ?SNAPSHOT_TABLE),
    application:set_env(es_store_ets, position_counter_table_name, ?POSITION_COUNTER_TABLE),
    application:set_env(es_store_ets, stream_sequence_table_name, ?STREAM_SEQUENCE_TABLE),
    ok = es_store_ets:stop().

teardown(_) ->
    ok = es_store_ets:stop(),
    application:unset_env(es_store_ets, event_table_name),
    application:unset_env(es_store_ets, snapshot_table_name),
    application:unset_env(es_store_ets, position_counter_table_name),
    application:unset_env(es_store_ets, stream_sequence_table_name).

stop_is_idempotent() ->
    ok = es_store_ets:start(),
    ok = es_store_ets:stop(),
    ?assertEqual(undefined, ets:info(?EVENT_TABLE)),
    ?assertEqual(undefined, ets:info(?SNAPSHOT_TABLE)),
    ?assertEqual(undefined, ets:info(?POSITION_COUNTER_TABLE)),
    ?assertEqual(undefined, ets:info(?STREAM_SEQUENCE_TABLE)),
    ?assertEqual(ok, es_store_ets:stop()).

rebuild_stream_heads() ->
    Stream = {user, <<"rebuild">>},
    First = event(Stream, 1, created),
    Second = event(Stream, 2, updated),
    ok = es_store_ets:start(),
    ?assertEqual({ok, 1}, es_store_ets:append(Stream, 0, [First])),
    true = ets:delete(?STREAM_SEQUENCE_TABLE),
    ok = es_store_ets:start(),
    ?assertEqual({ok, 2}, es_store_ets:append(Stream, 1, [Second])).

exact_stream_keys() ->
    ok = es_store_ets:start(),
    Streams = [{user, 1}, {user, 1.0}, {user, '_'}, {user, #{a => 1}}, {user, #{a => 1, b => 2}}],
    Events = [{Stream, event(Stream, 1, created)} || Stream <- Streams],
    lists:foreach(
        fun({Stream, Event}) -> ?assertEqual({ok, 1}, es_store_ets:append(Stream, 0, [Event])) end,
        Events
    ),
    Range = es_contract_range:new(0, infinity),
    lists:foreach(
        fun({Stream, Event}) ->
            ?assertEqual({ok, [Event]}, es_store_ets:fold(Stream, fun collect/3, [], Range))
        end,
        Events
    ).

reject_legacy_table() ->
    Stream = {user, <<"legacy">>},
    Key = {Stream, 1},
    Legacy = #{stream_id => Stream, sequence => 1, event_id => <<1:128>>, payload => #{}},
    Row = {event_record, Key, Stream, 1, 0, Legacy},
    _ = ets:new(?EVENT_TABLE, [ordered_set, named_table, public, {keypos, 2}]),
    true = ets:insert(?EVENT_TABLE, Row),
    ?assertError({incompatible_journal, ?EVENT_TABLE}, es_store_ets:start()),
    ?assertEqual([Row], ets:lookup(?EVENT_TABLE, Key)).

reject_corrupted_event() ->
    ok = es_store_ets:start(),
    Stream = {user, <<"corrupt">>},
    #{data := Data} = Event = event(Stream, 1, created),
    Key = es_contract_event_envelope:key(Event),
    {ok, 1} = es_store_ets:append(Stream, 0, [Event]),
    [Row] = ets:lookup(?EVENT_TABLE, Key),
    Corrupt = setelement(6, Row, Event#{data := maps:remove(schema_version, Data)}),
    true = ets:insert(?EVENT_TABLE, Corrupt),
    Range = es_contract_range:new(0, infinity),
    ?assertMatch(
        {error, {corrupted_event, _}}, es_store_ets:fold(Stream, fun collect/3, [], Range)
    ),
    ?assertMatch({error, {corrupted_event, _}}, es_store_ets:fold_all(fun collect/3, [], Range)),
    true = ets:delete(?STREAM_SEQUENCE_TABLE),
    ?assertError({corrupted_event, _}, es_store_ets:start()),
    ?assertEqual([Corrupt], ets:lookup(?EVENT_TABLE, Key)).

event(Stream, Sequence, Type) ->
    Command = es_contract_command_envelope:new(Stream, es_contract_command:new(test, 1, #{})),
    es_contract_event_envelope:new(Command, Sequence, 0, es_contract_event:new(Type, 2, #{})).

collect(Event, _, Acc) ->
    [Event | Acc].
