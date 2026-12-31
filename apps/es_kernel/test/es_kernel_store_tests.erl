-module(es_kernel_store_tests).

-include_lib("eunit/include/eunit.hrl").

-export([append/3, read_stream/3, read_all/2]).

-define(STREAM_A, {user, <<"account-A">>}).
-define(STREAM_B, {user, <<"account-B">>}).

%% Use one isolated journal for the façade. The shared adapter cases cover
%% competing writers, batch atomicity, recovery and snapshot selection.
suite_test_() ->
    {foreach, fun setup/0, fun teardown/1, [
        fun raw_history_and_bounded_folds/0,
        fun append_errors/0,
        fun publication_boundary/0,
        fun snapshot_facade/0,
        fun composite_store_supports_mixed_backends/0,
        fun file_journal_validation/0,
        fun file_rejects_legacy_log/0,
        fun file_store_application_lifecycle/0,
        fun file_store_application_rejects_invalid_root/0
    ]}.

setup() ->
    undefined = whereis(es_store_file),
    Previous = application:get_env(es_store_file, root_dir),
    Root = filename:join([
        "_build", "test", "es_kernel_store", integer_to_list(erlang:unique_integer([positive]))
    ]),
    ok = filelib:ensure_dir(Root),
    ok = file:make_dir(Root),
    ok = application:set_env(es_store_file, root_dir, Root),
    {Root, Previous}.

teardown({Root, Previous}) ->
    ok = es_store_file:stop(),
    case Previous of
        undefined -> ok = application:unset_env(es_store_file, root_dir);
        {ok, Value} -> ok = application:set_env(es_store_file, root_dir, Value)
    end,
    ok = file:del_dir_r(Root).

event(Stream, Sequence) ->
    Command = es_contract_command_envelope:new(
        Stream, es_contract_command:new(record, 1, #{}), #{id => <<Sequence:128>>}
    ),
    es_contract_event_envelope:new(
        Command, Sequence, 11, es_contract_event:new(created, Sequence, {fact, Sequence})
    ).

collect(Item, Acc) ->
    {cont, [Item | Acc]}.

raw_history_and_bounded_folds() ->
    ok = es_store_file:start(),
    Store = es_kernel_store:new(es_store_file),
    A1 = event(?STREAM_A, 1),
    A2 = event(?STREAM_A, 2),
    B1 = event(?STREAM_B, 1),
    ?assertEqual({ok, 1}, es_kernel_store:append(Store, ?STREAM_A, 0, [A1])),
    ?assertEqual({ok, 1}, es_kernel_store:append(Store, ?STREAM_B, 0, [B1])),
    ?assertEqual({ok, 2}, es_kernel_store:append(Store, ?STREAM_A, 1, [A2])),
    ?assertEqual({ok, true}, es_kernel_store:command_committed(Store, ?STREAM_A, <<2:128>>)),
    ?assertEqual({ok, false}, es_kernel_store:command_committed(Store, ?STREAM_B, <<2:128>>)),
    ?assertEqual({ok, 2}, es_kernel_store:head(Store, ?STREAM_A)),
    ?assertEqual({ok, 2}, es_kernel_store:global_head(Store)),
    ?assertEqual(
        {ok, [A2]}, es_kernel_store:read_stream(Store, ?STREAM_A, {2, infinity}, 1)
    ),
    ?assertEqual({ok, [{1, B1}]}, es_kernel_store:read_all(Store, {1, infinity}, 1)),
    ?assertEqual(
        {ok, [A2, A1]}, es_kernel_store:fold(Store, ?STREAM_A, {1, 3}, fun collect/2, [])
    ),
    ?assertEqual(
        {ok, [A1]}, es_kernel_store:fold(Store, ?STREAM_A, {1, 2}, fun collect/2, [])
    ),
    ?assertEqual(
        {ok, [{2, A2}, {1, B1}]}, es_kernel_store:fold_all(Store, {1, 3}, fun collect/2, [])
    ).

append_errors() ->
    ok = es_store_file:start(),
    Store = es_kernel_store:new(es_store_file),
    Event = event(?STREAM_A, 1),
    ?assertEqual(
        {error, {invalid_batch, wrong_stream}},
        es_kernel_store:append(Store, ?STREAM_B, 0, [Event])
    ),
    ?assertEqual(
        {error, {invalid_batch, invalid_event_envelope}},
        es_kernel_store:append(Store, ?STREAM_A, 0, [#{stream_id => ?STREAM_A, sequence => 1}])
    ),
    ?assertEqual(
        {error, {invalid_batch, invalid_stream_or_revision}},
        es_kernel_store:append(Store, ?STREAM_A, -1, [])
    ),
    ?assertEqual(
        {error, {invalid_batch, invalid_sequence}},
        es_kernel_store:append(Store, ?STREAM_A, 0, [Event, Event])
    ),
    ?assertEqual({ok, 1}, es_kernel_store:append(Store, ?STREAM_A, 0, [Event])),
    ?assertEqual(
        {error, command_already_committed}, es_kernel_store:append(Store, ?STREAM_A, 0, [Event])
    ),
    ?assertEqual(
        {error, {wrong_expected_revision, 0, 1}}, es_kernel_store:append(Store, ?STREAM_A, 0, [])
    ),
    ?assertEqual({ok, [{0, Event}]}, es_kernel_store:read_all(Store, {0, infinity}, 10)).

publication_boundary() ->
    ok = es_store_file:start(),
    Plain = es_kernel_store:new(es_store_file),
    WithSnapshots = es_kernel_store:new(es_store_file, es_kernel_store_snapshot_stub),
    First = event(?STREAM_A, 1),
    Second = event(?STREAM_A, 2),
    {ok, Service} = es_kernel_notification:start_link(),
    try
        {ok, FileRef} = es_kernel_notification:subscribe(es_store_file),
        {ok, UncertainRef} = es_kernel_notification:subscribe(?MODULE),
        ok = sys:suspend(Service),
        ?assertEqual({ok, 1}, es_kernel_store:append(Plain, ?STREAM_A, 0, [First])),
        ok = sys:resume(Service),
        await_signal(),
        ?assertEqual({ok, 2}, es_kernel_store:append(WithSnapshots, ?STREAM_A, 1, [Second])),
        await_signal(),
        ?assertEqual({ok, 2}, es_kernel_store:append(Plain, ?STREAM_A, 2, [])),
        ?assertEqual(
            {error, command_already_committed}, es_kernel_store:append(Plain, ?STREAM_A, 0, [First])
        ),
        ?assertEqual(
            {error, {invalid_batch, wrong_stream}},
            es_kernel_store:append(Plain, ?STREAM_B, 0, [First])
        ),
        ?assertEqual(
            {error, {outcome_unknown, lost_ack}},
            es_kernel_store:append(es_kernel_store:new(?MODULE), ?STREAM_B, 0, [event(?STREAM_B, 1)])
        ),
        ?assertEqual({ok, 1}, es_kernel_store:head(Plain, ?STREAM_B)),
        ok = es_kernel_notification:notify(unrelated_journal),
        ok = es_kernel_notification:unsubscribe(es_store_file),
        ?assertEqual({ok, 3}, es_kernel_store:append(Plain, ?STREAM_A, 2, [event(?STREAM_A, 3)])),
        %% All prior requests from this process have run before the system reply.
        _ = sys:get_state(Service),
        receive
            events_available -> error(unexpected_notification)
        after 0 ->
            ok
        end,
        demonitor(FileRef, [flush]),
        demonitor(UncertainRef, [flush])
    after
        gen_server:stop(Service)
    end.

await_signal() ->
    receive
        events_available -> ok
    after 1000 ->
        error(missing_notification)
    end.

%% The journal published, but the caller cannot confirm it.
append(Stream, Revision, Events) ->
    {ok, _} = es_store_file:append(Stream, Revision, Events),
    {error, {outcome_unknown, lost_ack}}.

snapshot_facade() ->
    ok = es_store_file:start(),
    Store = es_kernel_store:new(es_store_file, es_store_file),
    ?assert(es_kernel_store:has_snapshot_store(Store)),
    ?assertEqual(not_found, es_kernel_store:load_snapshot(Store, ?STREAM_A, 5)),
    Snapshot = es_contract_snapshot:new(?STREAM_A, 5, 1, 0, #{balance => 100}),
    ?assertEqual(ok, es_kernel_store:store_snapshot(Store, Snapshot)),
    ?assertEqual({ok, Snapshot}, es_kernel_store:load_snapshot(Store, ?STREAM_A, 5)),
    ?assertEqual(not_found, es_kernel_store:load_snapshot(Store, ?STREAM_A, 4)).

composite_store_supports_mixed_backends() ->
    ok = es_store_file:start(),
    ok = es_kernel_store_snapshot_stub:start(),
    try
        Store = es_kernel_store:new(es_store_file, es_kernel_store_snapshot_stub),
        Event = event(?STREAM_A, 1),
        ?assertEqual({ok, 1}, es_kernel_store:append(Store, ?STREAM_A, 0, [Event])),
        ?assertEqual({ok, [Event]}, es_kernel_store:read_stream(Store, ?STREAM_A, {1, 2}, 1)),
        Snapshot = es_contract_snapshot:new(?STREAM_A, 1, 1, 0, #{balance => 100}),
        ?assertEqual(ok, es_kernel_store:store_snapshot(Store, Snapshot)),
        ?assertEqual({ok, Snapshot}, es_kernel_store:load_snapshot(Store, ?STREAM_A, 1)),
        ?assertEqual(not_found, es_store_file:load_latest(?STREAM_A, 1))
    after
        ok = es_kernel_store_snapshot_stub:stop()
    end.

store_without_snapshot_backend_test() ->
    Store = es_kernel_store:new(?MODULE),
    ?assertNot(es_kernel_store:has_snapshot_store(Store)),
    Snapshot = es_contract_snapshot:new(?STREAM_A, 1, 1, 0, state),
    ?assertEqual(
        {error, snapshot_store_not_configured}, es_kernel_store:store_snapshot(Store, Snapshot)
    ),
    ?assertEqual(
        {error, snapshot_store_not_configured}, es_kernel_store:load_snapshot(Store, ?STREAM_A, 1)
    ).

%% A caller-local sequence of reads and visits makes prefetch, retries and
%% extra callbacks observable, even when the reducer exits exceptionally.
read_stream(?STREAM_A, Range, Limit) ->
    page(stream, Range, Limit).

read_all(Range, Limit) ->
    page(global, Range, Limit).

page(Scope, Range, Limit) when is_integer(Limit), Limit > 0 ->
    [{Scope, Range, Reply} | Rest] = get(?MODULE),
    put(?MODULE, Rest),
    Reply.

run_fold(Scope, Range, Steps, Fun, Initial) ->
    Store = es_kernel_store:new(?MODULE),
    Caller = self(),
    Visit = fun(Item, Acc) ->
        ?assertEqual(Caller, self()),
        [{visit, Item} | Rest] = get(?MODULE),
        put(?MODULE, Rest),
        Fun(Item, Acc)
    end,
    put(?MODULE, Steps),
    try
        case Scope of
            stream -> es_kernel_store:fold(Store, ?STREAM_A, Range, Visit, Initial);
            global -> es_kernel_store:fold_all(Store, Range, Visit, Initial)
        end
    after
        ?assertEqual([], erase(?MODULE))
    end.

fold_test_() ->
    [
        {atom_to_list(Scope), [
            {"range validation before I/O", fun() -> range_validation(Scope) end},
            {"halt and consumer failure", fun() -> stop_reduction(Scope) end},
            {"reducer exceptions", fun() -> reducer_exceptions(Scope) end},
            {"failure after a successful page", fun() -> read_failure(Scope) end}
        ]}
     || Scope <- [stream, global]
    ].

range_validation(Scope) ->
    ?assertEqual({ok, seed}, run_fold(Scope, {4, 4}, [], fun collect/2, seed)),
    lists:foreach(
        fun(Range) ->
            ?assertEqual(
                {error, {read_failed, {invalid_range, Range}}},
                run_fold(Scope, Range, [], fun collect/2, seed)
            )
        end,
        [{0, infinity}, bad, {1}, {-1, 2}, {-1, -1}, {3, 2}, {1.0, 2}, {0, 2.0}, {0, bad}]
    ).

stream_pages_test() ->
    A = event(?STREAM_A, 2),
    B = event(?STREAM_A, 3),
    C = event(?STREAM_A, 4),
    Steps = [
        {stream, {2, 5}, {ok, [A, B]}},
        {visit, A},
        {visit, B},
        {stream, {4, 5}, {ok, [C]}},
        {visit, C}
    ],
    ?assertEqual({ok, [C, B, A, seed]}, run_fold(stream, {2, 5}, Steps, fun collect/2, [seed])).

global_pages_with_gaps_test() ->
    A = {4, event(?STREAM_A, 1)},
    B = {11, event(?STREAM_B, 1)},
    C = {16, event(?STREAM_A, 2)},
    Steps = [
        {global, {2, 20}, {ok, [A, B]}},
        {visit, A},
        {visit, B},
        {global, {12, 20}, {ok, [C]}},
        {visit, C},
        {global, {17, 20}, {ok, []}}
    ],
    ?assertEqual({ok, [C, B, A]}, run_fold(global, {2, 20}, Steps, fun collect/2, [])).

first_page(stream) ->
    [event(?STREAM_A, 1), event(?STREAM_A, 2)];
first_page(global) ->
    [{3, event(?STREAM_A, 1)}, {7, event(?STREAM_B, 1)}].

stop_reduction(Scope) ->
    [First, _] = Page = first_page(Scope),
    Steps = [{Scope, {1, 10}, {ok, Page}}, {visit, First}],
    Halt = fun(Item, Acc) -> {halt, [Item | Acc]} end,
    ?assertEqual({ok, [First, seed]}, run_fold(Scope, {1, 10}, Steps, Halt, [seed])),
    Fail = fun(Item, _) -> {error, {rejected, Item}} end,
    ?assertEqual(
        {error, {consumer_failed, {rejected, First}}}, run_fold(Scope, {1, 10}, Steps, Fail, seed)
    ).

reducer_exceptions(Scope) ->
    [First, _] = Page = first_page(Scope),
    Steps = [{Scope, {1, 10}, {ok, Page}}, {visit, First}],
    lists:foreach(
        fun(Class) ->
            Raise = fun(_, _) -> erlang:raise(Class, reducer_crash, []) end,
            ?assertException(Class, reducer_crash, run_fold(Scope, {1, 10}, Steps, Raise, seed))
        end,
        [error, throw, exit]
    ).

read_failure(Scope) ->
    [First, Second] = Page = first_page(Scope),
    Next =
        case Scope of
            stream -> 3;
            global -> 8
        end,
    Failure = {corrupted_event, unreadable},
    Steps = [
        {Scope, {1, 10}, {ok, Page}},
        {visit, First},
        {visit, Second},
        {Scope, {Next, 10}, {error, Failure}}
    ],
    ?assertEqual(
        {error, {read_failed, Failure}}, run_fold(Scope, {1, 10}, Steps, fun collect/2, [])
    ).

file_journal_validation() ->
    {ok, Root} = application:get_env(es_store_file, root_dir),
    JournalPath = filename:join(Root, "event_log.dat"),
    ok = filelib:ensure_dir(JournalPath),
    ok = file:write_file(JournalPath, io_lib:format("~0p.~n", [invalid_journal_entry])),
    ?assertEqual({error, {corrupted_event, invalid_journal}}, es_store_file:start()),
    Event = event(?STREAM_A, 1),
    ok = file:write_file(JournalPath, io_lib:format("~0p.~n~0p.~n", [{0, Event}, {0, Event}])),
    ?assertEqual({error, {corrupted_event, invalid_journal}}, es_store_file:start()),
    ok = file:write_file(JournalPath, <<>>),
    ?assertEqual(ok, es_store_file:start()),
    ?assertEqual({ok, 0}, es_store_file:append(?STREAM_A, 0, [])).

file_rejects_legacy_log() ->
    {ok, Root} = application:get_env(es_store_file, root_dir),
    Path = filename:join([Root, "events", "user_legacy.log"]),
    ok = filelib:ensure_dir(Path),
    Stream = {user, <<"legacy">>},
    First = #{stream_id => Stream, sequence => 1, type => created, payload => #{}},
    Log = iolist_to_binary(io_lib:format("~0p.~n", [First])),
    ok = file:write_file(Path, Log),
    IndexPath = filename:join(Root, "global_index.dat"),
    Error = {error, {corrupted_event, legacy_split_journal}},
    ?assertEqual(Error, es_store_file:start()),
    Store = es_kernel_store:new(es_store_file),
    ?assertMatch(
        {error, {read_failed, {storage_failure, _}}},
        es_kernel_store:fold(Store, Stream, {1, 2}, fun collect/2, [])
    ),
    %% Even a complete split index must not trigger an implicit import.
    Index = iolist_to_binary(io_lib:format("~0p.~n", [{0, Path, {Stream, 1}}])),
    ok = file:write_file(IndexPath, Index),
    ?assertEqual(Error, es_store_file:start()),
    ?assertMatch(
        {error, {storage_failure, _}},
        es_kernel_store:append(Store, Stream, 1, [event(Stream, 2)])
    ),
    ?assertEqual({error, enoent}, file:read_file(filename:join(Root, "event_log.dat"))),
    ?assertEqual({ok, Log}, file:read_file(Path)),
    ?assertEqual({ok, Index}, file:read_file(IndexPath)).

file_store_application_lifecycle() ->
    {ok, Started} = application:ensure_all_started(es_contract),
    try
        ?assertEqual(ok, application:start(es_store_file)),
        ?assert(is_pid(whereis(es_store_file_sup))),
        ?assertEqual(ok, application:stop(es_store_file))
    after
        stop_started_apps(Started)
    end.

file_store_application_rejects_invalid_root() ->
    {ok, Root} = application:get_env(es_store_file, root_dir),
    InvalidRoot = filename:join(Root, "not_a_directory"),
    ok = filelib:ensure_dir(InvalidRoot),
    ok = file:write_file(InvalidRoot, <<>>),
    {ok, Started} = application:ensure_all_started(es_contract),
    ok = application:set_env(es_store_file, root_dir, InvalidRoot),
    try
        ?assertMatch({error, _}, application:start(es_store_file))
    after
        ok = application:set_env(es_store_file, root_dir, Root),
        stop_started_apps(Started)
    end.

stop_started_apps(Apps) ->
    lists:foreach(fun(App) -> ok = application:stop(App) end, lists:reverse(Apps)).
