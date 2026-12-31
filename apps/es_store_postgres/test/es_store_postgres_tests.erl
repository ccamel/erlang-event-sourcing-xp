-module(es_store_postgres_tests).

-include_lib("eunit/include/eunit.hrl").

postgres_store_test_() ->
    case os:getenv("ES_POSTGRES_TEST") of
        "true" ->
            {setup, fun setup/0, fun teardown/1, fun store_contract/1};
        _ ->
            []
    end.

postgres_event_store_test_() ->
    case os:getenv("ES_POSTGRES_TEST") of
        "true" ->
            Driver = #{
                module => es_store_postgres,
                reopen => fun reopen/0,
                gap => fun gap/0,
                fail => fun fail_insert/1,
                corrupt => fun corrupt_event/2,
                interrupt => fun interrupt/2
            },
            Cases = [
                {"post-lock reads see the preceding commit", fun fresh_reads/0},
                {"head waits after borrower death during COMMIT", fun recovery_barrier/0},
                {"borrower killed waiting for the journal lock", fun delayed_borrower/0},
                {"manager killed with an open transaction", fun() -> manager_loss(insert) end},
                {"manager killed after COMMIT submission", fun() -> manager_loss(commit) end},
                {"disconnected before COMMIT", fun() -> disconnect(insert) end},
                {"disconnected during COMMIT", fun() -> disconnect(commit) end},
                {"COMMIT reply lost after publication", fun lost_ack/0},
                {"COMMIT rejected by a deferred constraint", fun rejected_commit/0},
                {"legacy journals are not backfilled", fun incompatible/0},
                {"unsupported terms and limits", fun representation/0}
            ],
            {foreach, fun setup/0, fun teardown/1,
                es_event_store_cases:test_cases(Driver) ++ Cases};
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

postgres_snapshot_isolation_test_() ->
    case os:getenv("ES_POSTGRES_TEST") of
        "true" ->
            {foreach, fun() -> setup(unopened) end, fun teardown/1, [
                {"snapshots work without a journal", fun snapshots_only/0},
                {"abandoned snapshot opens retain bounded slots", fun blocked_snapshot_opens/0},
                {"snapshot reads do not delay publication", fun blocked_snapshot_read/0},
                {"late writes cannot starve or regress history", fun abandoned_snapshot_writes/0}
            ]};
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

%% The global log must be empty for every case. Never clear a configured
%% journal: use the CI login to create a distinct disposable database.
setup() ->
    setup(journal).

setup(Mode) ->
    Name = "es_test_" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12), lowercase)),
    admin("CREATE DATABASE " ++ Name ++ " TEMPLATE template0"),
    configure_store(),
    application:set_env(es_store_postgres, database, Name),
    try
        ok = es_store_postgres:start(),
        case Mode of
            journal -> {ok, empty} = es_store_postgres:global_head();
            unopened -> ok
        end,
        Name
    catch
        Class:Reason:Stack ->
            teardown(Name),
            erlang:raise(Class, Reason, Stack)
    end.

teardown("es_test_" ++ _ = Name) ->
    ok = es_store_postgres:stop(),
    unset_store_configuration(),
    admin("DROP DATABASE " ++ Name ++ " WITH (FORCE)").

admin(Sql) ->
    {ok, C} = epgsql:connect(connection_options(env("ES_POSTGRES_TEST_DATABASE", "es_xp"))),
    try
        {ok, [], []} = epgsql:squery(C, Sql)
    after
        epgsql:close(C)
    end.

reopen() ->
    ok = es_store_postgres:stop(),
    es_store_postgres:start().

store_contract(Name) ->
    StreamId = {postgres_store_test, list_to_binary(Name)},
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
    [
        ?_assertEqual(ok, es_store_postgres:start()),
        ?_assertEqual({ok, 0}, es_store_postgres:append(StreamId, 0, [])),
        ?_assertEqual(
            {error, {wrong_expected_revision, 1, 0}},
            es_store_postgres:append(StreamId, 1, [])
        ),
        ?_assertEqual(
            {error, {invalid_batch, invalid_message_fields}},
            es_store_postgres:append(StreamId, 0, [Event1, Unversioned])
        ),
        ?_assertEqual({ok, []}, es_store_postgres:read_stream(StreamId, {0, infinity}, 1)),
        ?_assertEqual({ok, 1}, es_store_postgres:append(StreamId, 0, [Event1])),
        ?_assertEqual(
            {ok, {<<"postgres_store_test">>, <<"created">>, 1}},
            indexed_event_fields(StreamId)
        ),
        ?_assertEqual({ok, [Event1]}, es_store_postgres:read_stream(StreamId, {0, infinity}, 2)),
        ?_assertEqual({ok, 1}, es_store_postgres:append(StreamId, 1, [])),
        ?_assertEqual(
            {error, {wrong_expected_revision, 0, 1}},
            es_store_postgres:append(StreamId, 0, [])
        ),
        ?_assertEqual(
            {error, {invalid_batch, invalid_sequence}},
            es_store_postgres:append(StreamId, 1, [InvalidEvent])
        ),
        ?_assertEqual(
            {error, {invalid_batch, invalid_sequence}},
            es_store_postgres:append(StreamId, 1, [Event2, Event2])
        ),
        ?_assertEqual(
            {error, {wrong_expected_revision, 0, 1}},
            es_store_postgres:append(StreamId, 0, [StaleEvent])
        ),
        ?_assertEqual({ok, [Event1]}, es_store_postgres:read_stream(StreamId, {0, infinity}, 2)),
        ?_assertEqual({ok, 2}, es_store_postgres:append(StreamId, 1, [Event2])),
        ?_assertEqual({ok, [Event2]}, es_store_postgres:read_stream(StreamId, {2, 3}, 2)),
        ?_assertEqual(
            {ok, [Event1, Event2]}, es_store_postgres:read_stream(StreamId, {0, infinity}, 3)
        ),
        ?_test(global_range(Event1, Event2)),
        ?_assertEqual({ok, 3}, es_store_postgres:append(StreamId, 2, [Event3])),
        ?_assertEqual(
            {ok, [Event1, Event2, Event3]},
            es_store_postgres:read_stream(StreamId, {0, infinity}, 4)
        ),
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
    {ok, Name} = application:get_env(es_store_postgres, database),
    connection_options(Name).

connection_options(Name) ->
    [
        {host, env("ES_POSTGRES_TEST_HOST", "127.0.0.1")},
        {port, env_port("ES_POSTGRES_TEST_PORT", 5432)},
        {database, Name},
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

global_range(Event1, Event2) ->
    {ok, [{First, Event1}, {Second, Event2}]} = es_store_postgres:read_all({0, infinity}, 3),
    ?assert(First < Second),
    ?assertEqual({ok, [{First, Event1}]}, es_store_postgres:read_all({First, Second}, 2)).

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
    {ok, Previous} = es_store_postgres:global_head(),
    ?assertEqual({ok, 3}, es_store_postgres:append(StreamId, 0, History)),
    ok = application:stop(es_store_postgres),
    ok = es_store_postgres:start(),
    ?assertEqual({ok, History}, es_store_postgres:read_stream(StreamId, {0, infinity}, 4)),
    {ok, Rows} = es_store_postgres:read_all({Previous + 1, infinity}, 4),
    ?assertEqual(History, [Event || {_, Event} <- Rows]).

corrupt_rows_are_not_rewritten({Type, Name}) ->
    StreamId = {Type, {corrupt, Name}},
    {ok, Connection} = epgsql:connect(test_connection_options()),
    try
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
        ok = epgsql:close(Connection)
    end.

assert_corrupt_row(Connection, StreamId, Sequence, Bytes) ->
    {ok, 1, _, [{Position}]} = epgsql:equery(
        Connection,
        "INSERT INTO es_events "
        "(aggregate_type, event_type, recorded_at, stream_id, sequence, event, command_id) "
        "VALUES ('postgres_store_test', 'created', $1, $2, $1, $3, $4) RETURNING position",
        [Sequence, term_to_binary(StreamId, [compressed, deterministic]), Bytes, <<Sequence:128>>]
    ),
    ?assertMatch(
        {error, {corrupted_event, _}},
        es_store_postgres:read_stream(StreamId, {Sequence, Sequence + 1}, 1)
    ),
    ?assertMatch(
        {error, {corrupted_event, _}},
        es_store_postgres:read_all({Position, Position + 1}, 1)
    ),
    ?assertMatch(
        {ok, _, [{Bytes}]},
        epgsql:equery(Connection, "SELECT event FROM es_events WHERE position = $1", [
            Position
        ])
    ).

observe(Fun) ->
    {ok, C} = epgsql:connect(test_connection_options()),
    try
        Fun(C)
    after
        epgsql:close(C)
    end.

sql(C, Statement) ->
    {ok, _, Rows} = epgsql:squery(C, Statement),
    Rows.

gap() ->
    observe(fun(C) ->
        [_] = sql(C, "SELECT nextval(pg_get_serial_sequence('es_events','position'))")
    end).

corrupt_event(Stream, Seq) ->
    observe(fun(C) ->
        {ok, 1} = epgsql:equery(
            C,
            "UPDATE es_events SET event = $1 WHERE stream_id = $2 AND sequence = $3",
            [<<"bad">>, term_to_binary(Stream, [compressed, deterministic]), Seq]
        )
    end).

fail_insert(Append) ->
    observe(fun(C) ->
        [] = sql(C, "ALTER TABLE es_events ADD CONSTRAINT fail_second CHECK (sequence <> 2)"),
        try
            Append()
        after
            [] = sql(C, "ALTER TABLE es_events DROP CONSTRAINT fail_second")
        end
    end).

incompatible() ->
    S = stream(),
    E = event(S, 1, created),
    {ok, 1} = es_store_postgres:append(S, 0, [E]),
    observe(fun(C) ->
        [] = sql(C, "ALTER TABLE es_events DROP COLUMN command_id"),
        ok = reopen(),
        ?assertMatch(
            {error, {storage_failure, {incompatible_journal, _}}}, es_store_postgres:head(S)
        ),
        ?assertMatch(
            {error, {storage_failure, {incompatible_journal, _}}},
            es_store_postgres:read_stream(S, {0, infinity}, 1)
        ),
        ?assertMatch(
            {error, {storage_failure, {incompatible_journal, _}}},
            es_store_postgres:read_all({0, infinity}, 1)
        ),
        {ok, _, [{Bytes}]} = epgsql:equery(C, "SELECT event FROM es_events"),
        ?assertEqual(E, binary_to_term(Bytes, [safe])),
        ?assertEqual(
            [],
            sql(
                C,
                "SELECT column_name FROM information_schema.columns "
                "WHERE table_name = 'es_events' AND column_name = 'command_id'"
            )
        )
    end).

representation() ->
    S = stream(),
    #{headers := H} = E = event(S, 1, created),
    Bad = {postgres_store_test, #{nested => [make_ref()]}},
    ?assertMatch({error, {storage_failure, {encoding_failed, _}}}, es_store_postgres:head(Bad)),
    ?assertMatch(
        {error, {storage_failure, {encoding_failed, _}}},
        es_store_postgres:command_committed(Bad, <<0:128>>)
    ),
    lists:foreach(
        fun(Invalid) ->
            ?assertMatch(
                {error, {storage_failure, {encoding_failed, _}}},
                es_store_postgres:append(S, 0, [Invalid])
            )
        end,
        [
            E#{headers := H#{recorded_at := 1 bsl 63}},
            E#{metadata := #{observer => self()}},
            E#{data := es_contract_event:new(created, 1, #{key => fun stream/0})}
        ]
    ),
    ?assertEqual({ok, empty}, es_store_postgres:global_head()),
    {ok, 1} = es_store_postgres:append(S, 0, [E]),
    ?assertEqual({ok, [E]}, es_store_postgres:read_stream(S, {0, 1 bsl 70}, 1 bsl 70)).

stream() -> {postgres_store_test, crypto:strong_rand_bytes(16)}.

%% Only the observer owns these session locks. A deferred constraint trigger
%% cannot run until PostgreSQL actually receives COMMIT.
-define(GATE, "441,442").
-define(JOURNAL, "1211474465,1896208284").
-define(SNAPSHOT_SCHEMA, "1211474465,1896208285").

gate(C, insert) ->
    trigger(C, "BEFORE INSERT ON es_events", "PERFORM pg_advisory_xact_lock(" ?GATE ");");
gate(C, commit) ->
    trigger(
        C,
        "AFTER INSERT ON es_events DEFERRABLE INITIALLY DEFERRED",
        "PERFORM pg_advisory_xact_lock(" ?GATE ");"
    ).

trigger(C, Clause, Body) ->
    [] = sql(C, [
        "CREATE FUNCTION hold_batch() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN ",
        Body,
        " RETURN NEW; END $$"
    ]),
    Kind =
        case Clause of
            "BEFORE" ++ _ -> "";
            _ -> "CONSTRAINT "
        end,
    [] = sql(C, [
        "CREATE ",
        Kind,
        "TRIGGER hold_batch ",
        Clause,
        " FOR EACH ROW WHEN (NEW.sequence = 1) EXECUTE FUNCTION hold_batch()"
    ]).

hold(C, Lock) ->
    [_] = sql(C, ["SELECT pg_advisory_lock(", Lock, ")"]).

unlock(C, Lock) ->
    [{<<"t">>}] = sql(C, ["SELECT pg_advisory_unlock(", Lock, ")"]).

%% Observe a real server wait, not a timer or a notification just before SQL.
waiting(C, Lock, Count) ->
    [Class, Object] = string:split(Lock, ","),
    Statement = [
        "SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND NOT granted "
        "AND database = (SELECT oid FROM pg_database WHERE datname = current_database()) "
        "AND classid = ",
        Class,
        " AND objid = ",
        Object
    ],
    await_waiters(C, Statement, Count, erlang:monotonic_time(millisecond) + 3000).

await_waiters(C, Statement, Count, Deadline) ->
    {ok, _, Rows} = epgsql:equery(C, Statement),
    case length(Rows) of
        Count ->
            [Pid || {Pid} <- Rows];
        _ ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> await_waiters(C, Statement, Count, Deadline);
                false -> error({lock_not_reached, Statement, Count, Rows})
            end
    end.

worker(Fun) ->
    Parent = self(),
    spawn_monitor(fun() -> Parent ! {result, self(), Fun()} end).

result({Pid, Ref}) ->
    receive
        {result, Pid, Response} ->
            receive
                {'DOWN', Ref, process, Pid, normal} -> Response
            end;
        {'DOWN', Ref, process, Pid, Reason} ->
            error({worker_died, Reason})
    end.

kill({Pid, Ref}) ->
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, killed} -> ok
    end.

%% A fresh fixture has exactly one idle driver. Match its server PID to the
%% wait observed independently before interrupting anything.
blocked(C, Phase, Append) ->
    Lock =
        case Phase of
            journal ->
                ?JOURNAL;
            _ ->
                gate(C, Phase),
                ?GATE
        end,
    hold(C, Lock),
    {Driver, Backend} = es_store_postgres_pool:run(fun(D) -> {D, epgsql:get_backend_pid(D)} end),
    _ = sys:get_state(es_store_postgres),
    Writer = worker(Append),
    [Backend] = waiting(C, Lock, 1),
    ?assertEqual([], published(C)),
    {Writer, Driver, Backend}.

published(C) ->
    {ok, _, Rows} = epgsql:equery(C, "SELECT event FROM es_events ORDER BY position"),
    [binary_to_term(Bytes, [safe]) || {Bytes} <- Rows].

socket_down(Driver, Ref) ->
    receive
        {'DOWN', Ref, process, Driver, _} -> ok
    end.

%% The new loan must be a different socket, not an abandoned session marked
%% idle while its reply is still in flight.
replaced(Driver) ->
    ?assertNotEqual(Driver, es_store_postgres_pool:run(fun(D) -> D end)),
    ?assertNot(is_process_alive(Driver)),
    ok.

interrupt(Point, Append) ->
    observe(fun(C) ->
        Phase =
            case Point of
                before_publish -> insert;
                _ -> commit
            end,
        {Writer, Driver, _} = blocked(C, Phase, Append),
        Ref = monitor(process, Driver),
        case Point of
            before_reply ->
                suppress_ack(C, Driver),
                ?assertEqual(2, length(published(C)));
            _ ->
                ok
        end,
        kill(Writer),
        socket_down(Driver, Ref),
        case Point of
            before_reply -> ok;
            _ -> unlock(C, ?GATE)
        end,
        fun() -> replaced(Driver) end
    end).

%% Suspend reception, not transmission. Acquiring the conflicting journal
%% lock proves the server finished COMMIT before the driver can see its reply.
suppress_ack(C, Driver) ->
    ok = sys:suspend(Driver),
    unlock(C, ?GATE),
    [_] = sql(C, "SELECT pg_advisory_xact_lock(" ?JOURNAL ")").

batch(S) ->
    Command = es_contract_command_envelope:new(S, es_contract_command:new(change, 1, #{})),
    [
        es_contract_event_envelope:new(Command, I, I, es_contract_event:new(created, 1, I))
     || I <- [1, 2]
    ].

check_history(C, S, [#{headers := #{command_id := Id}} | _] = Batch, Expected) ->
    ?assertEqual({ok, length(Expected)}, es_store_postgres:head(S)),
    ?assertEqual(Expected, published(C)),
    ?assertEqual({ok, Expected}, es_store_postgres:read_stream(S, {0, infinity}, 3)),
    ?assertEqual({ok, Expected =:= Batch}, es_store_postgres:command_committed(S, Id)),
    {ok, Rows} = es_store_postgres:read_all({0, infinity}, 3),
    ?assertEqual(Expected, [E || {_, E} <- Rows]),
    Last =
        case Rows of
            [] -> empty;
            _ -> element(1, lists:last(Rows))
        end,
    ?assertEqual({ok, Last}, es_store_postgres:global_head()).

snapshots_only() ->
    observe(fun(C) ->
        hold(C, ?JOURNAL),
        S = stream(),
        Snapshot = es_contract_snapshot:new(S, 1, 1, 0, state),
        ?assertEqual(ok, es_store_postgres:store(Snapshot)),
        ?assertEqual({ok, Snapshot}, es_store_postgres:load_latest(S, 1)),
        ?assertEqual([{null}], sql(C, "SELECT to_regclass('es_events')"))
    end).

publish_and_recover(C, S) ->
    Batch = batch(S),
    ?assertEqual({ok, 2}, es_store_postgres:append(S, 0, Batch)),
    check_history(C, S, Batch, Batch).

blocked_snapshot_opens() ->
    observe(fun(C) ->
        hold(C, ?SNAPSHOT_SCHEMA),
        S = stream(),
        Load = fun() -> es_store_postgres:load_latest(S, 2) end,
        Abandoned = [worker(Load) || _ <- lists:seq(1, 32)],
        Backends = lists:sort(waiting(C, ?SNAPSHOT_SCHEMA, 32)),
        lists:foreach(fun kill/1, Abandoned),
        ?assertEqual({error, {storage_failure, capacity_exceeded}}, Load()),
        publish_and_recover(C, S),
        ?assertEqual([{null}], sql(C, "SELECT to_regclass('es_snapshots')")),
        ?assertEqual(Backends, lists:sort(waiting(C, ?SNAPSHOT_SCHEMA, 32))),
        unlock(C, ?SNAPSHOT_SCHEMA),
        [_] = sql(C, "SELECT pg_advisory_xact_lock(" ?SNAPSHOT_SCHEMA ")"),
        ?assertEqual(not_found, await_capacity(Load, erlang:monotonic_time(millisecond) + 3000)),
        Snapshot = es_contract_snapshot:new(S, 2, 1, 0, state),
        ?assertEqual(ok, es_store_postgres:store(Snapshot)),
        ?assertEqual({ok, Snapshot}, Load())
    end).

%% The server has released the schema locks but the abandoned queries may
%% still be completing. Probe for actual admission, not just a free SQL lock.
await_capacity(Load, Deadline) ->
    case Load() of
        {error, {storage_failure, capacity_exceeded}} ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> await_capacity(Load, Deadline);
                false -> error(snapshot_capacity_not_recovered)
            end;
        Result ->
            Result
    end.

blocked_snapshot_read() ->
    observe(fun(C) ->
        S = stream(),
        Snapshot = es_contract_snapshot:new(S, 0, 1, 0, initial),
        ok = es_store_postgres:store(Snapshot),
        [] = sql(C, "BEGIN"),
        [] = sql(C, "LOCK TABLE es_snapshots IN ACCESS EXCLUSIVE MODE"),
        Reader = worker(fun() -> es_store_postgres:load_latest(S, 2) end),
        [_] = await_waiters(
            C,
            "SELECT pid FROM pg_locks WHERE NOT granted AND relation = 'es_snapshots'::regclass "
            "AND database = (SELECT oid FROM pg_database WHERE datname = current_database())",
            1,
            erlang:monotonic_time(millisecond) + 3000
        ),
        publish_and_recover(C, S),
        [] = sql(C, "COMMIT"),
        ?assertEqual({ok, Snapshot}, result(Reader))
    end).

abandoned_snapshot_writes() ->
    observe(fun(C) ->
        S = stream(),
        not_found = es_store_postgres:load_latest(S, 0),
        trigger(C, "BEFORE INSERT ON es_snapshots", "PERFORM pg_advisory_xact_lock(" ?GATE ");"),
        hold(C, ?GATE),
        Stale = es_contract_snapshot:new(S, 1, 1, 0, stale),
        Writers = [worker(fun() -> es_store_postgres:store(Stale) end) || _ <- lists:seq(1, 4)],
        Backends = lists:sort(waiting(C, ?GATE, 4)),
        lists:foreach(fun kill/1, Writers),
        publish_and_recover(C, S),
        Latest = es_contract_snapshot:new(S, 2, 1, 1, latest),
        ok = es_store_postgres:store(Latest),
        ?assertEqual(Backends, lists:sort(waiting(C, ?GATE, 4))),
        unlock(C, ?GATE),
        %% All earlier waiters release their transaction locks before this one.
        [_] = sql(C, "SELECT pg_advisory_xact_lock(" ?GATE ")"),
        ?assertEqual({ok, Latest}, es_store_postgres:load_latest(S, 2))
    end).

fresh_reads() ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        {First, _, _} = blocked(C, commit, fun() -> es_store_postgres:append(S, 0, Batch) end),
        Head = worker(fun() -> es_store_postgres:head(S) end),
        Duplicate = worker(fun() -> es_store_postgres:append(S, 0, Batch) end),
        Other = worker(fun() -> es_store_postgres:append(S, 0, batch(S)) end),
        waiting(C, ?JOURNAL, 3),
        unlock(C, ?GATE),
        ?assertEqual({ok, 2}, result(First)),
        ?assertEqual({ok, 2}, result(Head)),
        ?assertEqual({error, command_already_committed}, result(Duplicate)),
        ?assertEqual({error, {wrong_expected_revision, 0, 2}}, result(Other)),
        check_history(C, S, Batch, Batch)
    end).

recovery_barrier() ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        {Writer, Driver, _} = blocked(C, commit, fun() -> es_store_postgres:append(S, 0, Batch) end),
        Ref = monitor(process, Driver),
        kill(Writer),
        socket_down(Driver, Ref),
        %% Both Erlang processes are gone, but the server is still in COMMIT.
        Head = worker(fun() -> es_store_postgres:head(S) end),
        waiting(C, ?JOURNAL, 1),
        unlock(C, ?GATE),
        {ok, H} = result(Head),
        Expected =
            case H of
                0 -> [];
                2 -> Batch
            end,
        check_history(C, S, Batch, Expected),
        replaced(Driver)
    end).

delayed_borrower() ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        {Writer, Driver, _} = blocked(C, journal, fun() -> es_store_postgres:append(S, 0, Batch) end),
        Ref = monitor(process, Driver),
        kill(Writer),
        socket_down(Driver, Ref),
        unlock(C, ?JOURNAL),
        check_history(C, S, Batch, []),
        replaced(Driver),
        ?assertEqual({ok, 2}, es_store_postgres:append(S, 0, Batch)),
        check_history(C, S, Batch, Batch)
    end).

manager_loss(Phase) ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        {Writer, Driver, _} = blocked(C, Phase, fun() -> es_store_postgres:append(S, 0, Batch) end),
        Manager = whereis(es_store_postgres),
        Ref = monitor(process, Driver),
        kill({Manager, monitor(process, Manager)}),
        socket_down(Driver, Ref),
        Expected =
            case Phase of
                insert -> storage_failure;
                commit -> outcome_unknown
            end,
        ?assertMatch({error, {Expected, _}}, result(Writer)),
        unlock(C, ?GATE),
        Children = supervisor:which_children(es_store_postgres_sup),
        {es_store_postgres, New, worker, _} = lists:keyfind(es_store_postgres, 1, Children),
        ?assert(is_pid(New) andalso New =/= Manager),
        {ok, H} = es_store_postgres:head(S),
        History =
            case {Phase, H} of
                {insert, 0} -> [];
                {commit, 0} -> [];
                {commit, 2} -> Batch
            end,
        check_history(C, S, Batch, History),
        replaced(Driver)
    end).

disconnect(Phase) ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        {Writer, Driver, Backend} = blocked(C, Phase, fun() ->
            es_store_postgres:append(S, 0, Batch)
        end),
        Ref = monitor(process, Driver),
        {ok, _, [{true}]} = epgsql:equery(C, "SELECT pg_terminate_backend($1)", [Backend]),
        Expected =
            case Phase of
                insert -> storage_failure;
                commit -> outcome_unknown
            end,
        ?assertMatch({error, {Expected, _}}, result(Writer)),
        socket_down(Driver, Ref),
        unlock(C, ?GATE),
        check_history(C, S, Batch, []),
        replaced(Driver)
    end).

lost_ack() ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        {Writer, Driver, _} = blocked(C, commit, fun() -> es_store_postgres:append(S, 0, Batch) end),
        suppress_ack(C, Driver),
        ?assertEqual(Batch, published(C)),
        kill({Driver, monitor(process, Driver)}),
        ?assertMatch({error, {outcome_unknown, _}}, result(Writer)),
        check_history(C, S, Batch, Batch),
        replaced(Driver),
        ?assertEqual({error, command_already_committed}, es_store_postgres:append(S, 0, Batch)),
        ?assertEqual(Batch, published(C))
    end).

rejected_commit() ->
    observe(fun(C) ->
        S = stream(),
        Batch = batch(S),
        trigger(
            C,
            "AFTER INSERT ON es_events DEFERRABLE INITIALLY DEFERRED",
            "RAISE EXCEPTION 'reject';"
        ),
        ?assertMatch({error, {storage_failure, _}}, es_store_postgres:append(S, 0, Batch)),
        check_history(C, S, Batch, [])
    end).
