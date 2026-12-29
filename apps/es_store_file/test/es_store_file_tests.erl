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
