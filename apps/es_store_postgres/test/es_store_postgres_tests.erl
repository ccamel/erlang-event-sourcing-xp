-module(es_store_postgres_tests).

-include_lib("eunit/include/eunit.hrl").

postgres_store_test_() ->
    case os:getenv("ES_POSTGRES_TEST") of
        "true" ->
            {setup, fun setup/0, fun teardown/1, fun store_contract/1};
        _ ->
            []
    end.

postgres_snapshot_store_test_() ->
    case os:getenv("ES_POSTGRES_TEST") of
        "true" ->
            Backend = #{
                module => es_store_postgres,
                corrupt => fun corrupt_snapshot/1,
                reopen => fun() ->
                    ok = application:stop(es_store_postgres),
                    ok = es_store_postgres:start()
                end
            },
            Cases = [
                {"revisions beyond BIGINT are rejected", fun snapshot_revision_range/0},
                {"a stopped store reports failures", fun stopped_snapshot_store/0}
            ],
            {setup, fun setup/0, fun teardown/1,
                es_snapshot_store_cases:test_cases(Backend) ++ Cases};
        _ ->
            []
    end.

corrupt_snapshot(StreamId) ->
    {ok, Connection} = epgsql:connect(test_connection_options()),
    try
        {ok, 1} = epgsql:equery(
            Connection,
            "UPDATE es_snapshots SET snapshot = $2 WHERE stream_id = $1",
            [term_to_binary(StreamId, [compressed, deterministic]), <<"not an external term">>]
        )
    after
        ok = epgsql:close(Connection)
    end.

snapshot_revision_range() ->
    Stream = {postgres_store_test, out_of_range},
    ?assertEqual(
        {error, {invalid_snapshot, revision_out_of_range}},
        es_store_postgres:store(es_contract_snapshot:new(Stream, 1 bsl 63, 1, 0, state))
    ).

stopped_snapshot_store() ->
    ok = application:stop(es_store_postgres),
    Stream = {postgres_store_test, stopped},
    ?assertMatch(
        {error, {storage_failure, _}},
        es_store_postgres:store(es_contract_snapshot:new(Stream, 1, 1, 0, state))
    ),
    ?assertMatch({error, {storage_failure, _}}, es_store_postgres:load_latest(Stream, 1)),
    ok = es_store_postgres:start().

setup() ->
    configure_store(),
    {ok, _Started} = application:ensure_all_started(es_store_postgres),
    UniqueId = iolist_to_binary([
        integer_to_binary(erlang:system_time(microsecond)),
        $-,
        integer_to_binary(erlang:unique_integer([positive]))
    ]),
    {postgres_store_test, UniqueId}.

teardown(_StreamId) ->
    ok = application:stop(es_store_postgres),
    unset_store_configuration().

store_contract(StreamId) ->
    Metadata = #{
        correlation_id => <<"postgres-round-trip">>,
        timestamp => <<"business time">>,
        recorded_at => 99
    },
    Envelope = es_contract_command_envelope:new(
        StreamId, es_contract_command:new(create, 1, #{}), #{metadata => Metadata}
    ),
    Event1 = es_contract_event_envelope:new(Envelope, 1, 1, es_contract_event:new(created, 1, #{})),
    Event2 = event(StreamId, 2, updated),
    Unversioned = Event2#{data := maps:remove(schema_version, maps:get(data, Event2))},
    Event3 = event(StreamId, 3, <<"archived">>),
    InvalidEvent = event(StreamId, 3, skipped),
    StaleEvent = event(StreamId, 1, stale),
    ConcurrentStreamId = {postgres_store_test, {concurrent, element(2, StreamId)}},
    ConcurrentEventA = event(ConcurrentStreamId, 1, concurrent_a),
    ConcurrentEventB = event(ConcurrentStreamId, 1, concurrent_b),
    [
        ?_assertEqual(ok, es_store_postgres:start()),
        ?_assertEqual({ok, 0}, es_store_postgres:append(StreamId, 0, [])),
        ?_assertEqual(
            {error, {wrong_expected_sequence, 1, 0}},
            es_store_postgres:append(StreamId, 1, [])
        ),
        ?_assertEqual(
            {error, invalid_event_envelope},
            es_store_postgres:append(StreamId, 0, [Event1, Unversioned])
        ),
        ?_assertEqual({ok, []}, stored_events(StreamId)),
        ?_assertEqual({ok, 1}, es_store_postgres:append(StreamId, 0, [Event1])),
        ?_assertEqual(
            {ok, {<<"postgres_store_test">>, <<"created">>, 1}},
            indexed_event_fields(StreamId)
        ),
        ?_assertEqual({ok, [Event1]}, stored_events(StreamId)),
        ?_assertEqual({ok, 1}, es_store_postgres:append(StreamId, 1, [])),
        ?_assertEqual(
            {error, {wrong_expected_sequence, 0, 1}},
            es_store_postgres:append(StreamId, 0, [])
        ),
        ?_assertEqual(
            {error, invalid_sequence}, es_store_postgres:append(StreamId, 1, [InvalidEvent])
        ),
        ?_assertEqual(
            {error, duplicate_event},
            es_store_postgres:append(StreamId, 1, [Event2, Event2])
        ),
        ?_assertEqual(
            {error, {wrong_expected_sequence, 0, 1}},
            es_store_postgres:append(StreamId, 0, [StaleEvent])
        ),
        ?_assertEqual({ok, [created]}, event_types(StreamId)),
        ?_assertEqual({ok, 2}, es_store_postgres:append(StreamId, 1, [Event2])),
        ?_assertEqual({ok, [updated]}, event_types(StreamId, es_contract_range:new(2, 3))),
        ?_assertEqual({ok, [created, updated]}, event_types(StreamId)),
        ?_assert(positions_are_increasing(StreamId)),
        ?_assert(global_range_is_bounded(StreamId, Event1)),
        ?_assertEqual(
            {error, {error, stream_callback_failed}},
            es_store_postgres:fold(
                StreamId,
                fun(_Event, _Sequence, _Acc) -> error(stream_callback_failed) end,
                [],
                es_contract_range:new(0, infinity)
            )
        ),
        ?_assertEqual(
            {error, {error, global_callback_failed}},
            es_store_postgres:fold_all(
                fun(_Event, _Position, _Acc) -> error(global_callback_failed) end,
                [],
                es_contract_range:new(0, infinity)
            )
        ),
        ?_assertEqual({ok, 3}, es_store_postgres:append(StreamId, 2, [Event3])),
        ?_assertEqual({ok, [created, updated, <<"archived">>]}, event_types(StreamId)),
        ?_test(concurrent_append_is_atomic(ConcurrentStreamId, ConcurrentEventA, ConcurrentEventB)),
        ?_test(raw_history_survives_reopen({postgres_store_test, {history, element(2, StreamId)}})),
        ?_test(corrupt_rows_are_not_rewritten(StreamId))
    ].

configure_store() ->
    application:set_env(
        es_store_postgres,
        host,
        unicode:characters_to_binary(env("ES_POSTGRES_TEST_HOST", "127.0.0.1"))
    ),
    application:set_env(
        es_store_postgres, port, integer_to_list(env_port("ES_POSTGRES_TEST_PORT", 5432))
    ),
    application:set_env(es_store_postgres, database, env("ES_POSTGRES_TEST_DATABASE", "es_xp")),
    application:set_env(es_store_postgres, username, env("ES_POSTGRES_TEST_USERNAME", "es_xp")),
    application:set_env(es_store_postgres, password, env("ES_POSTGRES_TEST_PASSWORD", "es_xp")).

unset_store_configuration() ->
    lists:foreach(
        fun(Key) -> application:unset_env(es_store_postgres, Key) end,
        [host, port, database, username, password]
    ).

env(Key, Default) ->
    case os:getenv(Key) of
        false -> Default;
        Value -> Value
    end.

env_port(Key, Default) ->
    case os:getenv(Key) of
        false -> Default;
        Value -> list_to_integer(Value)
    end.

test_connection_options() ->
    [
        {host, env("ES_POSTGRES_TEST_HOST", "127.0.0.1")},
        {port, env_port("ES_POSTGRES_TEST_PORT", 5432)},
        {database, env("ES_POSTGRES_TEST_DATABASE", "es_xp")},
        {username, env("ES_POSTGRES_TEST_USERNAME", "es_xp")},
        {password, env("ES_POSTGRES_TEST_PASSWORD", "es_xp")}
    ].

event(StreamId, Sequence, Type) ->
    Command = es_contract_command_envelope:new(StreamId, es_contract_command:new(change, 1, #{})),
    es_contract_event_envelope:new(
        Command, Sequence, Sequence, es_contract_event:new(Type, 1, #{})
    ).

indexed_event_fields(StreamId) ->
    {ok, Connection} = epgsql:connect(test_connection_options()),
    try
        case
            epgsql:equery(
                Connection,
                "SELECT aggregate_type, event_type, recorded_at FROM es_events WHERE stream_id = $1",
                [term_to_binary(StreamId, [compressed, deterministic])]
            )
        of
            {ok, _Columns, [Fields]} ->
                {ok, Fields};
            {ok, _Columns, []} ->
                {error, not_found};
            {error, Reason} ->
                {error, Reason}
        end
    after
        ok = epgsql:close(Connection)
    end.

event_types(StreamId) ->
    event_types(StreamId, es_contract_range:new(0, infinity)).

event_types(StreamId, Range) ->
    case
        es_store_postgres:fold(
            StreamId,
            fun(#{data := #{type := Type}}, _Sequence, Types) -> [Type | Types] end,
            [],
            Range
        )
    of
        {ok, Types} ->
            {ok, lists:reverse(Types)};
        {error, _Reason} = Error ->
            Error
    end.

stored_events(StreamId) ->
    case
        es_store_postgres:fold(
            StreamId,
            fun(Event, _Sequence, Events) -> [Event | Events] end,
            [],
            es_contract_range:new(0, infinity)
        )
    of
        {ok, Events} ->
            {ok, lists:reverse(Events)};
        {error, _Reason} = Error ->
            Error
    end.

positions_are_increasing(StreamId) ->
    case stream_positions(StreamId) of
        {ok, [LaterPosition, EarlierPosition]} ->
            EarlierPosition < LaterPosition;
        _ ->
            false
    end.

global_range_is_bounded(StreamId, FirstEvent) ->
    case stream_positions(StreamId) of
        {ok, [LaterPosition, EarlierPosition]} ->
            case
                global_events(
                    StreamId, es_contract_range:new(EarlierPosition, LaterPosition)
                )
            of
                {ok, [FirstEvent]} ->
                    true;
                _ ->
                    false
            end;
        _ ->
            false
    end.

stream_positions(StreamId) ->
    es_store_postgres:fold_all(
        fun
            (#{headers := #{stream_id := EventStreamId}}, Position, Positions) when
                EventStreamId =:= StreamId
            ->
                [Position | Positions];
            (_Event, _Position, Positions) ->
                Positions
        end,
        [],
        es_contract_range:new(0, infinity)
    ).

global_events(StreamId, Range) ->
    case
        es_store_postgres:fold_all(
            fun
                (#{headers := #{stream_id := EventStreamId}} = Event, _Position, Events) when
                    EventStreamId =:= StreamId
                ->
                    [Event | Events];
                (_Event, _Position, Events) ->
                    Events
            end,
            [],
            Range
        )
    of
        {ok, Events} ->
            {ok, lists:reverse(Events)};
        {error, _Reason} = Error ->
            Error
    end.

raw_history_survives_reopen(StreamId) ->
    Command = es_contract_command_envelope:new(
        StreamId,
        es_contract_command:new(change, 9, #{}),
        #{id => <<0:128>>, metadata => #{<<"tags">> => [<<0, 255>>], recorded_at => 0}}
    ),
    History = [
        es_contract_event_envelope:new(
            Command, Sequence, 100, es_contract_event:new(<<"changed">>, Version, Payload)
        )
     || {Sequence, Version, Payload} <- [
            {1, 1, 17},
            {2, 2, #{amount => 17}},
            {3, 3, #{1 => 17, 1.0 => 17.0}}
        ]
    ],
    ?assertEqual({ok, 3}, es_store_postgres:append(StreamId, 0, History)),
    ok = application:stop(es_store_postgres),
    ok = es_store_postgres:start(),
    ?assertEqual({ok, History}, stored_events(StreamId)),
    ?assertEqual({ok, History}, global_events(StreamId, es_contract_range:new(0, infinity))).

corrupt_rows_are_not_rewritten(StreamId) ->
    %% Shadow the journal on the store's own session. No malformed row is ever
    %% visible to other tests, including global readers on another connection.
    #{connection := Connection} = sys:get_state(es_store_postgres),
    {ok, _, []} = epgsql:squery(Connection, "BEGIN"),
    try
        {ok, _, []} = epgsql:squery(
            Connection, "CREATE TEMP TABLE es_events (LIKE es_events INCLUDING ALL)"
        ),
        Legacy = #{
            aggregate_type => postgres_store_test,
            stream_id => StreamId,
            sequence => 1,
            event_id => <<1:128>>,
            type => created,
            metadata => #{timestamp => 1},
            payload => #{}
        },
        #{data := Data} = Event = event(StreamId, 2, created),
        Unversioned = Event#{data := maps:remove(schema_version, Data)},
        Mismatched = event(StreamId, 4, created),
        lists:foreach(
            fun({Sequence, Bytes}) ->
                assert_corrupt_row(Connection, StreamId, Sequence, Bytes)
            end,
            [
                {1, term_to_binary(Legacy)},
                {2, term_to_binary(Unversioned)},
                {3, term_to_binary(Mismatched)},
                {4, <<"not an external term">>},
                {5, <<(term_to_binary(event(StreamId, 5, created)))/binary, 0>>}
            ]
        )
    after
        {ok, _, []} = epgsql:squery(Connection, "ROLLBACK")
    end.

assert_corrupt_row(Connection, StreamId, Sequence, Bytes) ->
    {ok, 1, _, [{Position}]} = epgsql:equery(
        Connection,
        "INSERT INTO pg_temp.es_events "
        "(aggregate_type, event_type, recorded_at, stream_id, sequence, event) "
        "VALUES ('postgres_store_test', 'created', $1, $2, $1, $3) RETURNING position",
        [Sequence, term_to_binary(StreamId, [compressed, deterministic]), Bytes]
    ),
    Fail = fun(_, _, _) -> error(delivered_corrupt_event) end,
    ?assertMatch(
        {error, {corrupted_event, _}},
        es_store_postgres:fold(StreamId, Fail, [], es_contract_range:new(Sequence, Sequence + 1))
    ),
    ?assertMatch(
        {error, {corrupted_event, _}},
        es_store_postgres:fold_all(Fail, [], es_contract_range:new(Position, Position + 1))
    ),
    ?assertMatch(
        {ok, _, [{Bytes}]},
        epgsql:equery(Connection, "SELECT event FROM pg_temp.es_events WHERE position = $1", [
            Position
        ])
    ).

concurrent_append_is_atomic(StreamId, EventA, EventB) ->
    Results = concurrent_append_results(StreamId, EventA, EventB),
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    ?assertEqual(
        [{error, {wrong_expected_sequence, 0, 1}}, {ok, 1}],
        lists:sort(Results)
    ),
    ?assertEqual(
        {ok, 1},
        es_store_postgres:fold(
            StreamId,
            fun(_Event, _Sequence, Count) -> Count + 1 end,
            0,
            es_contract_range:new(0, infinity)
        )
    ).

concurrent_append_results(StreamId, EventA, EventB) ->
    Parent = self(),
    RefA = make_ref(),
    RefB = make_ref(),
    PidA = spawn(fun() -> append_from_connection(Parent, RefA, StreamId, EventA) end),
    PidB = spawn(fun() -> append_from_connection(Parent, RefB, StreamId, EventB) end),
    await_append_ready(RefA),
    await_append_ready(RefB),
    PidA ! {append, RefA},
    PidB ! {append, RefB},
    [await_append_result(RefA), await_append_result(RefB)].

append_from_connection(Parent, Ref, StreamId, Event) ->
    case epgsql:connect(test_connection_options()) of
        {ok, Connection} ->
            try
                Parent ! {append_ready, Ref},
                receive
                    {append, Ref} ->
                        try
                            {reply, Result, _State} = es_store_postgres:handle_call(
                                {append, StreamId, 0, [Event]},
                                undefined,
                                #{connection => Connection}
                            ),
                            Parent ! {append_result, Ref, Result}
                        catch
                            Class:Reason ->
                                Parent ! {append_connection_error, Ref, {Class, Reason}}
                        end
                end
            after
                ok = epgsql:close(Connection)
            end;
        {error, Reason} ->
            Parent ! {append_connection_error, Ref, Reason}
    end.

await_append_ready(Ref) ->
    receive
        {append_ready, Ref} ->
            ok;
        {append_connection_error, Ref, Reason} ->
            error({postgres_connection_failed, Reason})
    end.

await_append_result(Ref) ->
    receive
        {append_result, Ref, Result} ->
            Result;
        {append_connection_error, Ref, Reason} ->
            error({postgres_append_failed, Reason})
    end.
