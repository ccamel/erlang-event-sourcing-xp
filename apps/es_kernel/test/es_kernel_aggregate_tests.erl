-module(es_kernel_aggregate_tests).

-include_lib("eunit/include/eunit.hrl").

-export([head/1, command_committed/2, append/3]).

suite_test_() ->
    TestCases =
        [
            {"aggregate_behaviour", fun aggregate_behaviour/0},
            {"aggregate_passivation", fun aggregate_passivation/0},
            {"aggregate_invalid_command", fun aggregate_invalid_command/0},
            {"aggregate_revision_preconditions", fun aggregate_revision_preconditions/0},
            {"aggregate_snapshot_creation", fun aggregate_snapshot_creation/0},
            {"aggregate_snapshot_rehydration", fun aggregate_snapshot_rehydration/0},
            {"aggregate_retry_after_rehydration", fun aggregate_retry_after_rehydration/0},
            {"aggregate_custom_now_fun", fun aggregate_custom_now_fun/0},
            {"lost append acknowledgement retires the worker", fun lost_ack/0},
            {"volatile journal loss retires the worker", fun journal_loss/0},
            {"aggregate_concurrent_writers", fun aggregate_concurrent_writers/0},
            {"aggregate_retry_on_stale_writer", fun aggregate_retry_on_stale_writer/0},
            {"aggregate_async_conflict_refreshes", fun aggregate_async_conflict_refreshes/0},
            {"aggregate_event_context", fun aggregate_event_context/0}
        ],
    {foreach, fun setup/0, fun teardown/1, TestCases}.

setup() ->
    application:load(es_kernel),
    application:set_env(es_kernel, event_store, es_store_ets),
    application:set_env(es_kernel, snapshot_store, es_store_ets),
    %% Register aggregate type mapping for tests
    es_kernel_registry:register(
        bank_account, #{domain => #{runtime => erlang, module => bank_account_aggregate}}
    ),
    ok = es_store_ets:start().

teardown(_) ->
    ok = es_store_ets:stop().

-define(assertState(Pid, Id, ExpectedState, ExpectedSeq),
    ?assertMatch(
        {state, {bank_account, Id}, _, _, _, {materialization, ExpectedState, ExpectedSeq}, _, _, _,
            _},
        sys:get_state(Pid)
    )
).

cmd(Type, Id, Payload) ->
    es_contract_command_envelope:new({bank_account, Id}, es_contract_command:new(Type, 1, Payload)).

aggregate_behaviour() ->
    {Id, Pid} = start_test_account(5000),

    ?assertState(Pid, Id, #{balance := 0}, 0),

    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))),
    ?assertState(Pid, Id, #{balance := 100}, 1),

    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))),
    ?assertState(Pid, Id, #{balance := 200}, 2),

    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 50}))),
    ?assertState(Pid, Id, #{balance := 150}, 3).

aggregate_passivation() ->
    {Id, Pid} = start_test_account(1000),

    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 25}))),

    ?assertState(Pid, Id, #{balance := 75}, 2),

    % wait for the aggregate to be passivated
    timer:sleep(2000),

    % check pid is not alive
    ?assertEqual(false, is_process_alive(Pid)),

    % start a new aggregate with the same id and check hydration
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid2} =
        es_kernel_aggregate:start_link(
            bank_account,
            Id,
            StoreContext,
            #{timeout => 5000}
        ),
    ?assertState(Pid2, Id, #{balance := 75}, 2).

aggregate_invalid_command() ->
    {Id, Pid} = start_test_account(5000),

    #{headers := Headers} = Deposit = cmd(deposit, Id, #{amount => 1}),
    ?assertMatch(
        {error, {invalid_command_envelope, _}},
        es_kernel_aggregate:execute(Pid, Deposit#{headers := maps:remove(id, Headers)})
    ),
    ?assertEqual(
        {error, {aggregate_identity_mismatch, {bank_account, Id}, {bank_account, another}}},
        es_kernel_aggregate:execute(Pid, cmd(deposit, another, #{amount => 100}))
    ),
    ?assertEqual(
        {error, insufficient_funds},
        es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 100}))
    ).

aggregate_revision_preconditions() ->
    {Id, Pid} = start_test_account(5000),
    Deposit = es_contract_command:new(deposit, 1, #{amount => 10}),
    At = fun(Revision) ->
        es_contract_command_envelope:new(
            {bank_account, Id}, Deposit, #{expected_revision => Revision}
        )
    end,
    First = At(0),
    Next = At(1),
    try
        ?assertEqual({error, {precondition_failed, 1, 0}}, es_kernel_aggregate:execute(Pid, Next)),
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, First)),
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, First)),
        ?assertEqual({error, {precondition_failed, 0, 1}}, es_kernel_aggregate:execute(Pid, At(0))),
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, Next)),
        ?assertEqual({error, {precondition_failed, 1, 2}}, es_kernel_aggregate:execute(Pid, At(1))),
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 20}))),
        ?assertState(Pid, Id, #{balance := 0}, 3)
    after
        gen_server:stop(Pid)
    end.

start_test_account(Timeout) ->
    AggId = integer_to_binary(erlang:unique_integer([monotonic, positive])),
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid} =
        es_kernel_aggregate:start_link(
            bank_account,
            AggId,
            StoreContext,
            #{timeout => Timeout}
        ),
    {AggId, Pid}.

start_test_account_with_snapshots(Timeout, SnapshotInterval) ->
    AggId = integer_to_binary(erlang:unique_integer([monotonic, positive])),
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid} =
        es_kernel_aggregate:start_link(
            bank_account,
            AggId,
            StoreContext,
            #{timeout => Timeout, snapshot_interval => SnapshotInterval}
        ),
    {AggId, Pid}.

aggregate_snapshot_creation() ->
    {Id, Pid} = start_test_account_with_snapshots(5000, 3),

    %% Process 5 commands
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 50}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 25}))),
    ?assertState(Pid, Id, #{balance := 125}, 3),

    %% Snapshot should be saved at sequence 3 (3 % 3 == 0)
    StoreContext = es_kernel_app:get_store_context(),
    StreamId = {bank_account, Id},
    ?assertMatch(
        {ok, #{headers := #{revision := 3, snapshot_version := 1}, data := #{balance := 125}}},
        es_kernel_store:load_snapshot(StoreContext, StreamId, 100)
    ),

    %% Continue with more commands
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 75}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 50}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))),
    ?assertState(Pid, Id, #{balance := 250}, 6),

    %% Snapshot should now be at sequence 6 (6 % 3 == 0)
    ?assertMatch(
        {ok, #{headers := #{revision := 6}, data := #{balance := 250}}},
        es_kernel_store:load_snapshot(StoreContext, StreamId, 100)
    ).

aggregate_snapshot_rehydration() ->
    AggId = integer_to_binary(erlang:unique_integer([monotonic, positive])),
    StreamId = {bank_account, AggId},

    %% First, create an aggregate with snapshots
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid1} =
        es_kernel_aggregate:start_link(
            bank_account,
            AggId,
            StoreContext,
            #{timeout => 5000, snapshot_interval => 2}
        ),

    %% Process commands to create events and snapshots
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid1, cmd(deposit, AggId, #{amount => 100}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid1, cmd(deposit, AggId, #{amount => 200}))),
    ?assertState(Pid1, AggId, #{balance := 300}, 2),

    %% Snapshot should exist at sequence 2
    ?assertMatch(
        {ok, #{headers := #{revision := 2}}},
        es_kernel_store:load_snapshot(StoreContext, StreamId, 2)
    ),

    %% Add more events after snapshot
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid1, cmd(withdraw, AggId, #{amount => 50}))),
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid1, cmd(deposit, AggId, #{amount => 150}))),
    ?assertState(Pid1, AggId, #{balance := 400}, 4),

    %% A snapshot from an incompatible version must not replace the committed balance.
    gen_server:stop(Pid1),
    ok = es_kernel_store:store_snapshot(
        StoreContext, es_contract_snapshot:new(StreamId, 4, 2, 0, #{balance => 0})
    ),
    {ok, Pid2} =
        es_kernel_aggregate:start_link(
            bank_account,
            AggId,
            StoreContext,
            #{timeout => 5000}
        ),

    ?assertState(Pid2, AggId, #{balance := 400}, 4).

aggregate_retry_after_rehydration() ->
    {Id, Pid} = start_test_account_with_snapshots(5000, 1),
    Store = es_kernel_app:get_store_context(),
    Stream = {bank_account, Id},
    Debit = es_contract_command_envelope:new(
        Stream, es_contract_command:new(withdraw, 1, #{amount => 100}), #{expected_revision => 1}
    ),
    try
        ok = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100})),
        ok = es_kernel_aggregate:execute(Pid, Debit),
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, Debit)),
        ok = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 1})),
        ?assertMatch(
            {ok, #{headers := #{revision := 3}}},
            es_kernel_store:load_snapshot(Store, Stream, 3)
        )
    after
        gen_server:stop(Pid)
    end,
    {ok, Rehydrated} = es_kernel_aggregate:start_link(bank_account, Id, Store),
    try
        ?assertEqual(ok, es_kernel_aggregate:execute(Rehydrated, Debit)),
        ?assertEqual(
            {error, insufficient_funds},
            es_kernel_aggregate:execute(Rehydrated, cmd(withdraw, Id, #{amount => 2}))
        ),
        ?assertMatch(
            {ok, [
                #{headers := #{sequence := 1}},
                #{headers := #{sequence := 2}},
                #{headers := #{sequence := 3}}
            ]},
            es_kernel_store:read_stream(Store, Stream, {1, infinity}, 4)
        )
    after
        gen_server:stop(Rehydrated)
    end.

%% Test that a custom now_fun injected via options is used for event timestamps
aggregate_custom_now_fun() ->
    AggId = integer_to_binary(erlang:unique_integer([monotonic, positive])),
    StreamId = {bank_account, AggId},

    %% Deterministic timestamp
    Now = 1_234_567_890,

    %% Start aggregate with custom now_fun
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid} =
        es_kernel_aggregate:start_link(
            bank_account,
            AggId,
            StoreContext,
            #{timeout => 5000, now_fun => fun() -> Now end}
        ),

    %% Execute a command that will persist an event
    Command = (cmd(deposit, AggId, #{amount => 42}))#{metadata := #{timestamp => 0}},
    ?assertEqual(ok, es_kernel_aggregate:execute(Pid, Command)),

    %% Retrieve persisted events and assert the timestamp matches the injected Now
    {ok, Events} = es_kernel_store:read_stream(StoreContext, StreamId, {1, infinity}, 2),
    [#{headers := #{recorded_at := EventTimestamp}, metadata := #{timestamp := 0}}] = Events,
    ?assertEqual(Now, EventTimestamp).

%% Lose the reply after a real commit, not the commit itself.
head(Stream) -> es_store_ets:head(Stream).

command_committed(Stream, Id) -> es_store_ets:command_committed(Stream, Id).

append(Stream, Revision, Batch) ->
    {ok, _} = es_store_ets:append(Stream, Revision, Batch),
    {error, {outcome_unknown, lost_ack}}.

lost_ack() ->
    Id = make_ref(),
    Command = cmd(deposit, Id, #{amount => 17}),
    {ok, Writer} = es_kernel_aggregate:start_link(bank_account, Id, es_kernel_store:new(?MODULE)),
    Monitor = monitor(process, Writer),
    ?assertEqual(
        {error, {outcome_unknown, lost_ack}}, es_kernel_aggregate:execute(Writer, Command)
    ),
    receive
        {'DOWN', Monitor, process, Writer, normal} -> ok
    end,
    {ok, Reader} = es_kernel_aggregate:start_link(
        bank_account, Id, es_kernel_app:get_store_context()
    ),
    try
        ?assertEqual(ok, es_kernel_aggregate:execute(Reader, Command)),
        ?assertState(Reader, Id, #{balance := 17}, 1)
    after
        gen_server:stop(Reader)
    end.

journal_loss() ->
    {Id, Pid} = start_test_account(5000),
    ok = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 1})),
    Monitor = monitor(process, Pid),
    exit(whereis(es_store_ets_sup), kill),
    receive
        {'DOWN', Monitor, process, Pid, normal} -> ok
    end,
    ?assertMatch({error, {storage_failure, _}}, es_store_ets:head({bank_account, Id})).

aggregate_concurrent_writers() ->
    {Id, A} = start_test_account(5000),
    Store = es_kernel_app:get_store_context(),
    {ok, B} = es_kernel_aggregate:start_link(bank_account, Id, Store),
    Parent = self(),
    Ref = make_ref(),
    Writers = [
        spawn_monitor(fun() ->
            Parent ! {Ref, ready, self()},
            receive
                {Ref, go} ->
                    Result = es_kernel_aggregate:execute(
                        Pid, cmd(deposit, Id, #{amount => Amount})
                    ),
                    Parent ! {Ref, Pid, Result}
            end
        end)
     || {Pid, Amount} <- [{A, 100}, {B, 200}]
    ],
    try
        lists:foreach(
            fun({Worker, _}) ->
                receive
                    {Ref, ready, Worker} -> ok
                after 1000 -> error(writer_not_ready)
                end
            end,
            Writers
        ),
        lists:foreach(fun({Worker, _}) -> Worker ! {Ref, go} end, Writers),
        Results = [
            receive
                {Ref, Pid, Result} -> {Pid, Result}
            after 1000 -> error(writer_timeout)
            end
         || _ <- Writers
        ],
        ?assertEqual(
            [ok, {error, {wrong_expected_sequence, 0, 1}}],
            lists:sort([Result || {_, Result} <- Results])
        ),
        [{Loser, _}] = [{Pid, Result} || {Pid, {error, _} = Result} <- Results],
        {ok, [#{headers := #{sequence := 1}, data := #{payload := #{amount := Balance}}}]} =
            es_kernel_store:read_stream(Store, {bank_account, Id}, {1, infinity}, 2),
        %% A successful withdrawal proves the losing process survived and refreshed
        %% from the winner's committed history; the rejected deposit was not applied.
        ?assertEqual(
            ok, es_kernel_aggregate:execute(Loser, cmd(withdraw, Id, #{amount => Balance}))
        ),
        ?assertEqual(
            {error, insufficient_funds},
            es_kernel_aggregate:execute(Loser, cmd(withdraw, Id, #{amount => 1}))
        ),
        {ok, [
            #{headers := #{sequence := 1}},
            #{headers := #{sequence := 2}, data := #{payload := #{amount := Balance}}}
        ]} = es_kernel_store:read_stream(Store, {bank_account, Id}, {1, infinity}, 3)
    after
        lists:foreach(
            fun({Worker, Monitor}) ->
                receive
                    {'DOWN', Monitor, process, Worker, normal} -> ok
                after 1000 -> error(writer_did_not_finish)
                end
            end,
            Writers
        ),
        gen_server:stop(A),
        gen_server:stop(B)
    end.

aggregate_retry_on_stale_writer() ->
    {Id, A} = start_test_account(5000),
    Store = es_kernel_app:get_store_context(),
    {ok, B} = es_kernel_aggregate:start_link(bank_account, Id, Store),
    Credit = cmd(deposit, Id, #{amount => 100}),
    Debit = cmd(withdraw, Id, #{amount => 200}),
    try
        ok = es_kernel_aggregate:execute(A, Credit),
        %% B remains at revision zero. Every retry is answered by membership alone.
        ?assertEqual(ok, es_kernel_aggregate:execute(B, Credit)),
        ok = es_kernel_aggregate:execute(A, cmd(deposit, Id, #{amount => 100})),
        ok = es_kernel_aggregate:execute(A, Debit),
        %% A decision on B's stale state would reject the withdrawal.
        ?assertEqual(ok, es_kernel_aggregate:execute(B, Debit)),
        ok = es_kernel_aggregate:execute(A, cmd(deposit, Id, #{amount => 5})),
        %% Membership also wins over B's stale precondition.
        Next = es_contract_command_envelope:new(
            {bank_account, Id}, es_contract_command:new(deposit, 1, #{amount => 1}), #{
                expected_revision => 4
            }
        ),
        ok = es_kernel_aggregate:execute(A, Next),
        ?assertEqual(ok, es_kernel_aggregate:execute(B, Next)),
        ?assertState(B, Id, #{balance := 0}, 0),
        ?assertEqual({ok, 5}, es_kernel_store:head(Store, {bank_account, Id}))
    after
        gen_server:stop(A),
        gen_server:stop(B)
    end.

aggregate_async_conflict_refreshes() ->
    {Id, A} = start_test_account(5000),
    Store = es_kernel_app:get_store_context(),
    {ok, B} = es_kernel_aggregate:start_link(bank_account, Id, Store),
    try
        ?assertEqual(ok, es_kernel_aggregate:execute(A, cmd(deposit, Id, #{amount => 100}))),
        gen_server:cast(B, cmd(deposit, Id, #{amount => 200})),
        ?assertState(B, Id, #{balance := 100}, 1),
        ?assertEqual(ok, es_kernel_aggregate:execute(B, cmd(withdraw, Id, #{amount => 100}))),
        gen_server:cast(B, invalid),
        ?assertEqual(
            {error, insufficient_funds},
            es_kernel_aggregate:execute(B, cmd(withdraw, Id, #{amount => 1}))
        )
    after
        gen_server:stop(A),
        gen_server:stop(B)
    end.

aggregate_event_context() ->
    {Id, Pid} = start_test_account(5000),
    Store = es_kernel_app:get_store_context(),
    Metadata = #{
        command_id => <<0:128>>,
        tags => [<<"tenant:one">>, <<"audit">>],
        correlation_id => <<"request-1">>,
        causation_id => <<"command-1">>,
        user_id => <<"user-1">>
    },
    Data = es_contract_command:new(deposit, 1, #{amount => 42}),
    Target = {bank_account, Id},
    Command = es_contract_command_envelope:new(Target, Data, #{metadata => Metadata}),
    #{headers := #{id := CommandId}} = Command,
    NewCommand = es_contract_command_envelope:new(Target, Data, #{metadata => Metadata}),
    #{headers := #{id := NewCommandId}} = NewCommand,
    ?assertMatch(<<_:128>>, CommandId),
    ?assertMatch(<<_:128>>, NewCommandId),
    ?assertNotEqual(CommandId, NewCommandId),
    try
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, Command)),
        ?assertEqual(ok, es_kernel_aggregate:execute(Pid, NewCommand)),
        {ok, [First, Second]} = es_kernel_store:read_stream(Store, Target, {1, infinity}, 3),
        #{headers := #{id := FirstId, command_id := CommandId}} = First,
        #{headers := #{id := SecondId, command_id := NewCommandId}} = Second,
        ?assertNot(maps:is_key(tags, First)),
        ?assertMatch(<<_:128>>, FirstId),
        ?assertMatch(<<_:128>>, SecondId),
        ?assertNotEqual(FirstId, SecondId),
        ?assertEqual(Metadata, maps:get(metadata, First)),
        ?assertEqual(Metadata, maps:get(metadata, Second)),
        gen_server:stop(Pid),
        {ok, Rehydrated} = es_kernel_aggregate:start_link(bank_account, Id, Store),
        try
            ?assertEqual(ok, es_kernel_aggregate:execute(Rehydrated, Command)),
            ?assertEqual(
                ok, es_kernel_aggregate:execute(Rehydrated, cmd(withdraw, Id, #{amount => 84}))
            ),
            {ok, [ReplayedFirst, ReplayedSecond, _]} =
                es_kernel_store:read_stream(Store, Target, {1, infinity}, 4),
            ?assertEqual([First, Second], [ReplayedFirst, ReplayedSecond])
        after
            gen_server:stop(Rehydrated)
        end
    after
        case is_process_alive(Pid) of
            true -> gen_server:stop(Pid);
            false -> ok
        end
    end.
