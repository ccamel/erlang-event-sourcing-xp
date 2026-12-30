-module(es_store_file_tests).

-include_lib("eunit/include/eunit.hrl").

-define(STREAM, {account, <<0, 128, 255>>}).

event_store_test_() ->
    Driver = #{
        module => es_store_file,
        reopen => fun reopen/0,
        corrupt => fun(_, _) -> file:write_file(path(), <<"{">>, [append]) end,
        gap => fun gap/0,
        fail => fun missing_log/1,
        interrupt => fun interrupt/2
    },
    Cases =
        [
            {"a grant belongs to one live caller", fun stale_grant/0},
            {"recovery waits for the actual file server", fun pending_rename/0},
            {"recovery refuses an unresolved rename", fun unresolved_rename/0},
            {"temporary files are not recovery candidates", fun orphan/0},
            {"a repeated nonconsecutive command is corrupt", fun duplicate_history/0},
            {"unencodable lookup is not absence", fun invalid_key/0}
        ] ++
            [
                {"owner killed " ++ atom_to_list(Point), fun() -> owner_death(Point) end}
             || Point <- [before_sync, after_sync, before_rename, after_rename]
            ],
    {foreach, fun setup/0, fun teardown/1,
        Cases ++
            [
                {Name, {timeout, 30, Test}}
             || {Name, Test} <- es_event_store_cases:test_cases(Driver)
            ]}.

path() ->
    {ok, Root} = application:get_env(es_store_file, root_dir),
    filename:absname(filename:join(Root, "event_log.dat")).

reopen() ->
    ok = es_store_file:stop(),
    es_store_file:start().

gap() ->
    Path = path(),
    ok = es_store_file:stop(),
    {ok, [First, {1, Second}]} = file:consult(Path),
    ok = file:write_file(Path, [line(First), line({3, Second})]),
    ok = es_store_file:start().

missing_log(Append) ->
    Path = path(),
    ok = file:rename(Path, Path ++ ".backup"),
    try
        Append()
    after
        ok = file:rename(Path ++ ".backup", Path)
    end.

%% Keep the grant but never submit it. Also exercise rejection while the
%% monitor still names a live holder and after DOWN has invalidated it.
stale_grant() ->
    {Pid, Ref, Grant} = holder(),
    Submit = {submit, Grant, ?STREAM, 0, [event(1, created)]},
    Error = {error, {storage_failure, invalid_grant}},
    ?assertEqual(Error, gen_statem:call(es_store_file, Submit)),
    kill(Pid, Ref),
    ?assertEqual({ok, 0}, es_store_file:head(?STREAM)),
    ?assertEqual(Error, gen_statem:call(es_store_file, Submit)),
    ?assertEqual({ok, empty}, es_store_file:global_head()).

holder() ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        {ok, _, Grant} = gen_statem:call(es_store_file, acquire),
        Parent ! {granted, self(), Grant},
        receive
            stop -> ok
        end
    end),
    receive
        {granted, Pid, Grant} -> {Pid, Ref, Grant}
    end.

interrupt(before_publish, Append) ->
    {Holder, Monitor, _} = holder(),
    {Pid, Ref} = spawn_monitor(fun() ->
        receive
            go -> Append()
        end
    end),
    1 = erlang:trace(Pid, true, [send]),
    Pid ! go,
    receive
        {trace, Pid, send, {'$gen_call', _, acquire}, _} -> ok
    end,
    kill(Pid, Ref),
    kill(Holder, Monitor),
    fun reopen/0;
interrupt(Point, Append) ->
    Boundary =
        case Point of
            publishing -> after_sync;
            before_reply -> after_rename
        end,
    {Owner, Pid, Ref} = pause(Boundary, Append),
    kill(Pid, Ref),
    Request = gen_statem:send_request(Owner, {read, global_head}),
    ?assertEqual(timeout, gen_statem:wait_response(Request, 0)),
    ok = application:unset_env(es_store_file, barrier),
    Owner ! resume,
    ?assertMatch({reply, {ok, Pos}} when is_integer(Pos), gen_statem:wait_response(Request, 15000)),
    fun reopen/0.

kill(Pid, Ref) ->
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, killed} -> ok
    end.

pause(Boundary, Call) ->
    Parent = self(),
    Hook = fun
        (Point) when Point =:= Boundary ->
            Parent ! {paused, self()},
            wait_resume(Parent);
        (Point) when Point =:= recovering; Point =:= opened ->
            Parent ! {Point, self()},
            ok;
        (_) ->
            ok
    end,
    ok = application:set_env(es_store_file, barrier, Hook),
    {Pid, Ref} = spawn_monitor(fun() -> Parent ! {result, self(), Call()} end),
    receive
        {paused, Owner} -> {Owner, Pid, Ref};
        {result, Pid, Result} -> error({missed_barrier, Boundary, Result})
    end.

wait_resume(Parent) ->
    Ref = monitor(process, Parent),
    receive
        resume ->
            demonitor(Ref, [flush]),
            ok;
        {'DOWN', Ref, process, Parent, _} ->
            ok
    end.

batch() ->
    same_command(event(1, first), event(2, second)).

same_command(#{headers := #{command_id := Id}} = A, #{headers := H} = B) ->
    [A, B#{headers := H#{command_id := Id}}].

owner_death(Point) ->
    Batch = batch(),
    {Owner, Writer, Ref} = pause(Point, fun() -> es_store_file:append(?STREAM, 0, Batch) end),
    lose_owner(Owner, Writer, Ref),
    receive
        {opened, _} -> ok
    end,
    Published =
        case Point of
            after_rename -> Batch;
            _ -> []
        end,
    assert_recovered(Batch, Published).

lose_owner(Owner, Writer, Ref) ->
    kill(Owner, monitor(process, Owner)),
    receive
        {result, Writer, Result} -> ?assertMatch({error, {outcome_unknown, _}}, Result)
    end,
    receive
        {'DOWN', Ref, process, Writer, normal} -> ok
    end.

assert_recovered([#{headers := #{command_id := Id}} | _] = Batch, Published) ->
    ok = application:unset_env(es_store_file, barrier),
    ?assertEqual({ok, length(Published)}, es_store_file:head(?STREAM)),
    ?assertEqual({ok, Published =/= []}, es_store_file:command_committed(?STREAM, Id)),
    ?assertEqual({ok, lists:enumerate(0, Published)}, file:consult(path())),
    ok = reopen(),
    ?assertEqual({ok, Published}, es_store_file:read_stream(?STREAM, {0, infinity}, 5)),
    case Published of
        [] ->
            ?assertEqual({ok, 2}, es_store_file:append(?STREAM, 0, Batch));
        Batch ->
            ?assertEqual(
                {error, command_already_committed}, es_store_file:append(?STREAM, 0, Batch)
            )
    end,
    ?assertEqual({ok, lists:enumerate(0, Batch)}, es_store_file:read_all({0, infinity}, 5)).

%% Stop the real local file service *after* it accepts rename. It must
%% resume even if the EUnit process exits, including on an assertion error.
pending_rename() ->
    Parent = self(),
    Path = path(),
    Server = whereis(file_server_2),
    Batch = batch(),
    {Owner, Writer, Ref} = pause(before_rename, fun() -> es_store_file:append(?STREAM, 0, Batch) end),
    Gate = fun
        (_, {in, {'$gen_call', _, {rename, _, Target}}}, _) when Target =:= Path ->
            Parent ! renaming,
            wait_resume(Parent),
            done;
        (State, _, _) ->
            State
    end,
    ok = sys:install(Server, {Gate, waiting}),
    Owner ! resume,
    receive
        renaming -> ok
    end,
    Pending =
        try
            lose_owner(Owner, Writer, Ref),
            receive
                {recovering, Next} ->
                    Request = gen_statem:send_request(Next, {read, {head, ?STREAM}}),
                    ?assertEqual(timeout, gen_statem:wait_response(Request, 0)),
                    ?assertEqual({ok, <<>>}, file:read_file(Path, [raw])),
                    Request
            end
        after
            Server ! resume
        end,
    ?assertEqual({reply, {ok, 2}}, gen_statem:wait_response(Pending, 3000)),
    assert_recovered(Batch, Batch).

unresolved_rename() ->
    Batch = batch(),
    Path = path(),
    {Owner, Writer, Ref} = pause(before_rename, fun() -> es_store_file:append(?STREAM, 0, Batch) end),
    [Tmp] = filelib:wildcard(Path ++ ".tmp.*"),
    %% Prevent the successor from revoking the source. No owner may serve
    %% the intact old log until the filesystem can establish exclusion.
    ok = file:delete(Tmp),
    ok = file:make_dir(Tmp),
    ok = application:unset_env(es_store_file, barrier),
    Sup = whereis(es_store_file_sup),
    Mon = monitor(process, Sup),
    lose_owner(Owner, Writer, Ref),
    receive
        {'DOWN', Mon, process, Sup, _} -> ok
    end,
    ok = es_store_file:stop(),
    ?assertEqual({error, {storage_failure, unresolved_rename}}, es_store_file:start()),
    ?assertMatch({error, {storage_failure, _}}, es_store_file:head(?STREAM)),
    ?assertEqual({ok, []}, file:consult(Path)),
    ok = file:del_dir(Tmp),
    ok = es_store_file:start(),
    assert_recovered(Batch, []).

orphan() ->
    Tmp = path() ++ ".tmp.orphan",
    ok = file:write_file(Tmp, line({0, event(1, abandoned)})),
    ok = reopen(),
    ?assertEqual({ok, empty}, es_store_file:global_head()),
    ?assertEqual({ok, 1}, es_store_file:append(?STREAM, 0, [event(1, committed)])),
    ok = reopen(),
    ?assertEqual({ok, 1}, es_store_file:head(?STREAM)).

duplicate_history() ->
    [A, C] = same_command(event(1, a), event(3, c)),
    Entries = lists:enumerate(0, [A, event(2, b), C]),
    Path = path(),
    ok = es_store_file:stop(),
    ok = file:write_file(Path, [line(E) || E <- Entries]),
    ?assertEqual({error, {corrupted_event, duplicate_command}}, es_store_file:start()),
    ?assertEqual({ok, Entries}, file:consult(Path)).

invalid_key() ->
    Stream = {user, #{nested => [make_ref()]}},
    Error = {error, {storage_failure, {encoding_failed, non_roundtrippable_term}}},
    ?assertEqual(Error, es_store_file:head(Stream)),
    ?assertEqual(Error, es_store_file:command_committed(Stream, <<1:128>>)),
    ?assertEqual(Error, es_store_file:read_stream(Stream, {0, infinity}, 1)),
    ?assertEqual(Error, es_store_file:append(Stream, 0, [])).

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
            es_store_file:append(?STREAM, 1, same_command(event(2, updated), event(3, make_ref())))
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
        reopen => fun reopen/0
    },
    Cases = [
        {"unencodable state preserves the snapshot", fun unencodable_snapshot/0},
        {"a snapshot of another stream is corruption", fun misplaced_snapshot/0}
        | es_snapshot_store_cases:test_cases(Backend)
    ],
    {foreach, fun setup/0, fun teardown/1, Cases}.

setup() ->
    Root = filename:join([
        "_build", "test", "es_store_file", integer_to_list(erlang:unique_integer([positive]))
    ]),
    ok = application:set_env(es_store_file, root_dir, Root),
    ok = es_store_file:start(),
    Root.

teardown(Root) ->
    ok = application:unset_env(es_store_file, barrier),
    ok = es_store_file:stop(),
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
    ?assertEqual(Failure, es_store_file:head(?STREAM)),
    ?assertEqual(Failure, es_store_file:command_committed(?STREAM, <<1:128>>)),
    ?assertEqual(
        {error, {storage_failure, {corrupted_event, Reason}}},
        es_store_file:append(?STREAM, 1, [Second])
    ),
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
