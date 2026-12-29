-module(es_store_file_tests).

-include_lib("eunit/include/eunit.hrl").

-define(STREAM, {account, <<0, 128, 255>>}).

corrupt_tail_blocks_reads_and_writes_test() ->
    with_journal(fun(Path) ->
        First = event(1, created),
        Second = #{data := Data} = event(2, updated),
        Prefix = line({0, First}),
        Tails = [
            {line({1, Second#{data := maps:remove(schema_version, Data)}}), invalid_event_envelope},
            {line({1, #{stream_id => ?STREAM, sequence => 2}}), invalid_event_envelope},
            {line({0, Second}), invalid_journal},
            {line({1, event(3, skipped)}), invalid_sequence},
            {<<"{1, ">>, invalid_journal}
        ],
        lists:foreach(
            fun({Tail, Reason}) ->
                ok = file:write_file(Path, [Prefix, Tail]),
                assert_blocked(Path, Reason, Second)
            end,
            Tails
        )
    end).

split_index_blocks_existing_journal_test() ->
    with_journal(fun(Path) ->
        {ok, 1} = es_store_file:append(?STREAM, 0, [event(1, created)]),
        Index = filename:join(filename:dirname(Path), "global_index.dat"),
        ok = file:write_file(Index, <<"legacy.\n">>),
        assert_blocked(Path, legacy_split_journal, event(2, updated)),
        ?assertEqual({ok, <<"legacy.\n">>}, file:read_file(Index))
    end).

unreadable_append_preserves_history_test() ->
    with_journal(fun(Path) ->
        First = event(1, #{1 => integer, 1.0 => float, content => <<0, 255, 128>>}),
        {ok, 1} = es_store_file:append(?STREAM, 0, [First]),
        {ok, Original} = file:read_file(Path),
        ?assertMatch(
            {error, {storage_failure, {encoding_failed, _}}},
            es_store_file:append(?STREAM, 1, [event(2, updated), event(3, make_ref())])
        ),
        ?assertEqual({ok, Original}, file:read_file(Path)),
        ok = es_store_file:stop(),
        ok = es_store_file:start(),
        ?assertEqual(
            {ok, [{0, First}]},
            es_store_file:fold_all(
                fun(Event, Position, Acc) -> [{Position, Event} | Acc] end,
                [],
                es_contract_range:new(0, infinity)
            )
        )
    end).

snapshot_store_test_() ->
    Backend = #{
        module => es_store_file,
        corrupt => fun(_) -> ok = file:write_file(snapshot_file(), <<"{">>) end,
        reopen => fun() ->
            ok = es_store_file:stop(),
            ok = es_store_file:start()
        end
    },
    Cases = [
        {"unencodable state preserves the snapshot", fun unencodable_snapshot/0},
        {"a snapshot of another stream is corruption", fun misplaced_snapshot/0}
        | es_snapshot_store_cases:test_cases(Backend)
    ],
    {foreach, fun setup_snapshots/0, fun teardown_snapshots/1, Cases}.

setup_snapshots() ->
    Root = filename:join([
        "_build", "test", "es_store_file", integer_to_list(erlang:unique_integer([positive]))
    ]),
    ok = application:set_env(es_store_file, root_dir, Root),
    ok = es_store_file:start(),
    Root.

teardown_snapshots(Root) ->
    ok = application:unset_env(es_store_file, root_dir),
    ok = file:del_dir_r(Root).

%% The only snapshot file of the current root.
snapshot_file() ->
    {ok, Root} = application:get_env(es_store_file, root_dir),
    [Path] = filelib:wildcard(filename:join([Root, "snapshots", "*.snap"])),
    Path.

unencodable_snapshot() ->
    Snapshot = es_contract_snapshot:new(?STREAM, 1, 1, 0, state),
    ok = es_store_file:store(Snapshot),
    ?assertMatch(
        {error, {storage_failure, {encoding_failed, _}}},
        es_store_file:store(es_contract_snapshot:new(?STREAM, 2, 1, 0, make_ref()))
    ),
    ?assertEqual({ok, Snapshot}, es_store_file:load_latest(?STREAM, 2)),
    ?assertEqual([], filelib:wildcard(snapshot_file() ++ ".tmp.*")).

misplaced_snapshot() ->
    ok = es_store_file:store(es_contract_snapshot:new(?STREAM, 1, 1, 0, state)),
    Other = es_contract_snapshot:new({account, other}, 1, 1, 0, state),
    ok = file:write_file(snapshot_file(), line(Other)),
    ?assertEqual(
        {error, {corrupted_snapshot, stream_mismatch}}, es_store_file:load_latest(?STREAM, 1)
    ).

assert_blocked(Path, Reason, Second) ->
    {ok, Original} = file:read_file(Path),
    Failure = {error, {corrupted_event, Reason}},
    Range = es_contract_range:new(0, infinity),
    Reject = fun(_, _, _) -> error(partial_replay) end,
    ?assertEqual(Failure, es_store_file:start()),
    ?assertEqual(Failure, es_store_file:fold(?STREAM, Reject, [], Range)),
    ?assertEqual(Failure, es_store_file:fold_all(Reject, [], Range)),
    ?assertEqual(Failure, es_store_file:append(?STREAM, 1, [Second])),
    ?assertEqual({ok, Original}, file:read_file(Path)).

event(Sequence, Payload) ->
    Command = es_contract_command_envelope:new(?STREAM, es_contract_command:new(test, 1, #{})),
    Event = es_contract_event:new(changed, 2, Payload),
    es_contract_event_envelope:new(Command, Sequence, 100, Event).

line(Term) ->
    unicode:characters_to_binary(io_lib:format("~0p.~n", [Term])).

with_journal(Test) ->
    Previous = application:get_env(es_store_file, root_dir),
    Root = filename:join([
        "_build", "test", "es_store_file_tests", integer_to_list(erlang:unique_integer([positive]))
    ]),
    ok = application:set_env(es_store_file, root_dir, Root),
    try
        ok = es_store_file:start(),
        Test(filename:join(Root, "event_log.dat"))
    after
        ok = es_store_file:stop(),
        case Previous of
            undefined -> ok = application:unset_env(es_store_file, root_dir);
            {ok, Value} -> ok = application:set_env(es_store_file, root_dir, Value)
        end,
        ok = file:del_dir_r(Root)
    end.
