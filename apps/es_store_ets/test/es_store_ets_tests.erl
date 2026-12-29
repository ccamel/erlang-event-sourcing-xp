-module(es_store_ets_tests).

-include_lib("eunit/include/eunit.hrl").

-define(EVENT_TABLE, es_store_ets_test_events).
-define(SNAPSHOT_TABLE, es_store_ets_test_snapshots).

store_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun stop_is_idempotent/0,
        fun reject_legacy_table/0,
        fun reject_corrupted_event/0,
        fun table_loss/0,
        fun owner_loss/0,
        fun starter_is_not_owner/0
    ]}.

event_store_test_() ->
    Driver = #{
        module => es_store_ets,
        reopen => fun es_store_ets:start/0,
        corrupt => fun corrupt/2,
        gap => fun gap/0,
        fail => fun collision/1,
        interrupt => fun interrupt/2
    },
    {foreach, fun start/0, fun teardown/1, es_event_store_cases:test_cases(Driver)}.

snapshot_store_test_() ->
    Backend = #{
        module => es_store_ets,
        corrupt => fun corrupt_snapshot/1,
        reopen => fun es_store_ets:start/0
    },
    Stopped = {"a stopped store reports failures", fun stopped_snapshot_store/0},
    {foreach, fun start/0, fun teardown/1, [Stopped | es_snapshot_store_cases:test_cases(Backend)]}.

setup() ->
    ok = es_store_ets:stop(),
    application:set_env(es_store_ets, event_table_name, ?EVENT_TABLE),
    application:set_env(es_store_ets, snapshot_table_name, ?SNAPSHOT_TABLE).

start() ->
    setup(),
    ok = es_store_ets:start().

teardown(_) ->
    ok = es_store_ets:stop(),
    application:unset_env(es_store_ets, event_table_name),
    application:unset_env(es_store_ets, snapshot_table_name).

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

stop_is_idempotent() ->
    ok = es_store_ets:start(),
    ok = es_store_ets:stop(),
    ?assertEqual(undefined, ets:info(?EVENT_TABLE)),
    ?assertEqual(undefined, ets:info(?SNAPSHOT_TABLE)),
    ?assertEqual(ok, es_store_ets:stop()).

starter_is_not_owner() ->
    {Pid, Ref} = spawn_monitor(fun() -> ok = es_store_ets:start() end),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    end,
    ?assertEqual({ok, empty}, es_store_ets:global_head()),
    ?assertEqual(whereis(es_store_ets_sup), ets:info(?EVENT_TABLE, owner)).

reject_legacy_table() ->
    Stream = {user, <<"legacy">>},
    Key = {Stream, 1},
    Legacy = #{stream_id => Stream, sequence => 1, event_id => <<1:128>>, payload => #{}},
    Row = {event_record, Key, Stream, 1, 0, Legacy},
    _ = ets:new(?EVENT_TABLE, [set, named_table, public, {keypos, 2}]),
    true = ets:insert(?EVENT_TABLE, Row),
    ?assertError({incompatible_journal, ?EVENT_TABLE}, es_store_ets:start()),
    ?assertEqual([Row], ets:lookup(?EVENT_TABLE, Key)).

corrupt(Stream, Seq) ->
    Key = {#{Stream => true}, Seq},
    [{Key, #{data := Data} = Event}] = ets:lookup(?EVENT_TABLE, Key),
    Corrupt = {Key, Event#{data := maps:remove(schema_version, Data)}},
    true = ets:insert(?EVENT_TABLE, Corrupt),
    Corrupt.

reject_corrupted_event() ->
    ok = es_store_ets:start(),
    Stream = {user, <<"corrupt">>},
    {ok, 1} = es_store_ets:append(Stream, 0, [event(Stream)]),
    {Key, _} = Corrupt = corrupt(Stream, 1),
    Range = es_contract_range:new(0, infinity),
    Collect = fun(E, _, Acc) -> [E | Acc] end,
    ?assertMatch({error, {corrupted_event, _}}, es_store_ets:fold(Stream, Collect, [], Range)),
    ?assertMatch({error, {corrupted_event, _}}, es_store_ets:fold_all(Collect, [], Range)),
    ?assertEqual([Corrupt], ets:lookup(?EVENT_TABLE, Key)).

event(Stream) ->
    Command = es_contract_command_envelope:new(Stream, es_contract_command:new(test, 1, #{})),
    es_contract_event_envelope:new(Command, 1, 0, es_contract_event:new(created, 2, #{})).

table_loss() ->
    lost(fun() -> true = ets:delete(?EVENT_TABLE) end).

owner_loss() ->
    lost(fun() ->
        Owner = ets:info(?EVENT_TABLE, owner),
        Ref = monitor(process, Owner),
        exit(Owner, kill),
        receive
            {'DOWN', Ref, process, Owner, killed} -> ok
        end
    end).

lost(Lose) ->
    ok = es_store_ets:start(),
    Stream = {user, <<"lost">>},
    #{headers := #{command_id := Id}} = Event = event(Stream),
    {ok, 1} = es_store_ets:append(Stream, 0, [Event]),
    ok = es_store_ets:store(es_contract_snapshot:new(Stream, 1, 1, 0, old)),
    Lose(),
    ?assertError(journal_lost, es_store_ets:start()),
    [
        ?assertMatch({error, {storage_failure, _}}, Result)
     || Result <- [
            es_store_ets:head(Stream),
            es_store_ets:global_head(),
            es_store_ets:read_all({0, infinity}, 1),
            es_store_ets:read_stream(Stream, {0, infinity}, 1),
            es_store_ets:command_committed(Stream, Id),
            es_store_ets:append(Stream, 0, [Event]),
            es_store_ets:load_latest(Stream, 1)
        ]
    ],
    ?assertEqual(undefined, ets:whereis(?EVENT_TABLE)),
    ok = es_store_ets:stop(),
    ok = es_store_ets:start(),
    ?assertEqual(not_found, es_store_ets:load_latest(Stream, 1)),
    ?assertEqual({ok, empty}, es_store_ets:global_head()).

%% Create a legal non-dense prefix before exposing it to the reader.
gap() ->
    [{{global, 1}, Key}] = ets:take(?EVENT_TABLE, {global, 1}),
    true = ets:insert_new(?EVENT_TABLE, {{global, 3}, Key}).

collision(Append) ->
    true = ets:insert_new(?EVENT_TABLE, {occupied}),
    put({es_store_ets, insert}, fun(T, Rows) -> ets:insert_new(T, Rows ++ [{occupied}]) end),
    try
        Append()
    after
        erase({es_store_ets, insert})
    end.

interrupt(Point, Append) ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        put({es_store_ets, insert}, fun(Table, Rows) ->
            Parent ! {allocated, self()},
            receive
                insert -> ok
            end,
            true = ets:insert_new(Table, Rows),
            Parent ! {inserted, self()},
            receive
                reply -> true
            end
        end),
        Append()
    end),
    try
        receive
            {allocated, Pid} -> ok
        end,
        case Point of
            before_publish ->
                ok;
            publishing ->
                interrupt_insert(Pid);
            before_reply ->
                Pid ! insert,
                receive
                    {inserted, Pid} -> ok
                end
        end
    after
        exit(Pid, kill),
        receive
            {'DOWN', Ref, process, Pid, killed} -> ok
        end
    end,
    %% There is no queued publisher. Even late continuations cannot run.
    fun() ->
        Pid ! insert,
        Pid ! reply,
        ok
    end.

%% Large ETS list inserts yield to the scheduler. Observe a real yield inside
%% the BIF rather than guessing when the writer is about to call it.
interrupt_insert(Pid) ->
    Session = trace:session_create(ets_schedule, self(), []),
    try
        1 = trace:process(Session, Pid, true, [running, call, arity]),
        1 = trace:function(Session, {ets, insert_new, 2}, true, [local]),
        Pid ! insert,
        receive
            {trace, Pid, out, {ets, insert_new, 2}} -> exit(Pid, kill);
            {inserted, Pid} -> error(insert_did_not_yield)
        end
    after
        trace:session_destroy(Session)
    end.
