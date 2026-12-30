-module(es_kernel_aggregate_tests).
-behaviour(es_contract_event_store).

-include_lib("eunit/include/eunit.hrl").

-export([head/1, global_head/0, read_stream/3, read_all/2, command_committed/2, append/3]).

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
            {"volatile journal loss retires the worker", fun journal_loss/0},
            {"aggregate_concurrent_writers", fun aggregate_concurrent_writers/0},
            {"aggregate_retry_on_stale_writer", fun aggregate_retry_on_stale_writer/0},
            {"casts cannot publish commands", fun ignore_cast/0},
            {"aggregate_event_context", fun aggregate_event_context/0}
        ],
    [
        {foreach, fun() -> setup(es_kernel_store:new(es_store_ets, es_store_ets)) end,
            fun teardown/1, TestCases},
        {setup, fun() -> setup(es_kernel_store:new(?MODULE)) end, fun teardown/1,
            {"lost append acknowledgement retires the worker", fun lost_ack/0}}
    ].

setup(Store) ->
    ok = es_kernel_registry:register(
        bank_account, #{domain => #{runtime => erlang, module => bank_account_aggregate}}
    ),
    ok = es_store_ets:start(),
    es_kernel_fixture:start(Store, #{}).

teardown(Cleanup) ->
    ok = es_kernel_fixture:stop(Cleanup),
    ok = es_store_ets:stop().

-define(assertState(Pid, ExpectedState, ExpectedSeq),
    ?assertMatch({state, _, {materialization, ExpectedState, ExpectedSeq}}, sys:get_state(Pid))
).

cmd(Type, Id, Payload) ->
    es_contract_command_envelope:new({bank_account, Id}, es_contract_command:new(Type, 1, Payload)).

aggregate_behaviour() ->
    {Id, Pid} = start_test_account(#{}),

    ?assertState(Pid, #{balance := 0}, 0),

    ?assertEqual(
        {committed, 1}, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertState(Pid, #{balance := 100}, 1),

    ?assertEqual(
        {committed, 2}, es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertState(Pid, #{balance := 200}, 2),

    ?assertEqual(
        {committed, 3}, es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 50}))
    ),
    ?assertState(Pid, #{balance := 150}, 3).

aggregate_passivation() ->
    {Id, Pid} = start_test_account(#{inactivity_timeout => 100}),
    Ref = monitor(process, Pid),
    {committed, 1} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100})),
    {committed, 2} = es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 25})),
    ?assertState(Pid, #{balance := 75}, 2),
    await_stop(Ref),

    {ok, Pid2} = es_kernel_fixture:worker({bank_account, Id}, #{}),
    ?assertState(Pid2, #{balance := 75}, 2).

aggregate_invalid_command() ->
    {Id, Pid} = start_test_account(#{}),

    #{headers := Headers} = Deposit = cmd(deposit, Id, #{amount => 1}),
    ?assertMatch(
        {failed, {invalid_command_envelope, _}},
        es_kernel_aggregate:execute(Pid, Deposit#{headers := maps:remove(id, Headers)})
    ),
    ?assertEqual(
        {failed, {aggregate_identity_mismatch, {bank_account, Id}, {bank_account, another}}},
        es_kernel_aggregate:execute(Pid, cmd(deposit, another, #{amount => 100}))
    ),
    ?assertEqual(
        {rejected, insufficient_funds},
        es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 100}))
    ).

aggregate_revision_preconditions() ->
    {Id, Pid} = start_test_account(#{}),
    Deposit = es_contract_command:new(deposit, 1, #{amount => 10}),
    At = fun(Revision) ->
        es_contract_command_envelope:new(
            {bank_account, Id}, Deposit, #{expected_revision => Revision}
        )
    end,
    First = At(0),
    Next = At(1),
    try
        ?assertEqual({failed, {precondition_failed, 1, 0}}, es_kernel_aggregate:execute(Pid, Next)),
        ?assertEqual({committed, 1}, es_kernel_aggregate:execute(Pid, First)),
        ?assertEqual(already_committed, es_kernel_aggregate:execute(Pid, First)),
        ?assertEqual(
            {failed, {precondition_failed, 0, 1}}, es_kernel_aggregate:execute(Pid, At(0))
        ),
        ?assertEqual({committed, 2}, es_kernel_aggregate:execute(Pid, Next)),
        ?assertEqual(
            {failed, {precondition_failed, 1, 2}}, es_kernel_aggregate:execute(Pid, At(1))
        ),
        {committed, 3} = es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 20})),
        ?assertState(Pid, #{balance := 0}, 3)
    after
        gen_server:stop(Pid)
    end.

start_test_account(Options) ->
    Id = integer_to_binary(erlang:unique_integer([monotonic, positive])),
    {ok, Pid} = es_kernel_fixture:worker({bank_account, Id}, Options),
    {Id, Pid}.

aggregate_snapshot_creation() ->
    {Id, Pid} = start_test_account(#{snapshot_interval => 3}),

    {committed, 1} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100})),
    {committed, 2} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 50})),
    {committed, 3} = es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 25})),
    ?assertState(Pid, #{balance := 125}, 3),

    %% Snapshot should be saved at sequence 3 (3 % 3 == 0)
    StoreContext = es_kernel_fixture:store(),
    StreamId = {bank_account, Id},
    ?assertMatch(
        {ok, #{headers := #{revision := 3, snapshot_version := 1}, data := #{balance := 125}}},
        es_kernel_store:load_snapshot(StoreContext, StreamId, 100)
    ),

    %% Continue with more commands
    {committed, 4} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 75})),
    {committed, 5} = es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 50})),
    {committed, 6} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100})),
    ?assertState(Pid, #{balance := 250}, 6),

    %% Snapshot should now be at sequence 6 (6 % 3 == 0)
    ?assertMatch(
        {ok, #{headers := #{revision := 6}, data := #{balance := 250}}},
        es_kernel_store:load_snapshot(StoreContext, StreamId, 100)
    ).

aggregate_snapshot_rehydration() ->
    {AggId, Pid1} = start_test_account(#{snapshot_interval => 2}),
    StreamId = {bank_account, AggId},
    StoreContext = es_kernel_fixture:store(),

    %% Process commands to create events and snapshots
    {committed, 1} = es_kernel_aggregate:execute(Pid1, cmd(deposit, AggId, #{amount => 100})),
    {committed, 2} = es_kernel_aggregate:execute(Pid1, cmd(deposit, AggId, #{amount => 200})),
    ?assertState(Pid1, #{balance := 300}, 2),

    %% Snapshot should exist at sequence 2
    ?assertMatch(
        {ok, #{headers := #{revision := 2}}},
        es_kernel_store:load_snapshot(StoreContext, StreamId, 2)
    ),

    %% Add more events after snapshot
    {committed, 3} = es_kernel_aggregate:execute(Pid1, cmd(withdraw, AggId, #{amount => 50})),
    {committed, 4} = es_kernel_aggregate:execute(Pid1, cmd(deposit, AggId, #{amount => 150})),
    ?assertState(Pid1, #{balance := 400}, 4),

    %% A snapshot from an incompatible version must not replace the committed balance.
    gen_server:stop(Pid1),
    ok = es_kernel_store:store_snapshot(
        StoreContext, es_contract_snapshot:new(StreamId, 4, 2, 0, #{balance => 0})
    ),
    {ok, Pid2} = es_kernel_fixture:worker(StreamId, #{}),
    ?assertState(Pid2, #{balance := 400}, 4).

aggregate_retry_after_rehydration() ->
    {Id, Pid} = start_test_account(#{snapshot_interval => 1}),
    Store = es_kernel_fixture:store(),
    Stream = {bank_account, Id},
    Debit = es_contract_command_envelope:new(
        Stream, es_contract_command:new(withdraw, 1, #{amount => 100}), #{expected_revision => 1}
    ),
    try
        {committed, 1} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 100})),
        {committed, 2} = es_kernel_aggregate:execute(Pid, Debit),
        ?assertEqual(already_committed, es_kernel_aggregate:execute(Pid, Debit)),
        {committed, 3} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 1})),
        ?assertState(Pid, #{balance := 1}, 3),
        ?assertMatch(
            {ok, #{headers := #{revision := 3}}},
            es_kernel_store:load_snapshot(Store, Stream, 3)
        )
    after
        gen_server:stop(Pid)
    end,
    {ok, Rehydrated} = es_kernel_fixture:worker(Stream, #{}),
    try
        ?assertEqual(already_committed, es_kernel_aggregate:execute(Rehydrated, Debit)),
        ?assertEqual(
            {rejected, insufficient_funds},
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
    Now = 1_234_567_890,
    {AggId, Pid} = start_test_account(#{now_fun => fun() -> Now end}),
    StreamId = {bank_account, AggId},
    StoreContext = es_kernel_fixture:store(),

    %% Execute a command that will persist an event
    Command = (cmd(deposit, AggId, #{amount => 42}))#{metadata := #{timestamp => 0}},
    ?assertEqual({committed, 1}, es_kernel_aggregate:execute(Pid, Command)),

    %% Retrieve persisted events and assert the timestamp matches the injected Now
    {ok, Events} = es_kernel_store:read_stream(StoreContext, StreamId, {1, infinity}, 2),
    [#{headers := #{recorded_at := EventTimestamp}, metadata := #{timestamp := 0}}] = Events,
    ?assertEqual(Now, EventTimestamp).

%% Lose the reply after a real commit, not the commit itself.
head(Stream) -> es_store_ets:head(Stream).

global_head() -> es_store_ets:global_head().

read_stream(Stream, Range, Limit) -> es_store_ets:read_stream(Stream, Range, Limit).

read_all(Range, Limit) -> es_store_ets:read_all(Range, Limit).

command_committed(Stream, Id) -> es_store_ets:command_committed(Stream, Id).

append(Stream, Revision, Batch) ->
    {ok, _} = es_store_ets:append(Stream, Revision, Batch),
    {error, {outcome_unknown, lost_ack}}.

lost_ack() ->
    Id = make_ref(),
    Command = cmd(deposit, Id, #{amount => 17}),
    {ok, Writer} = es_kernel_fixture:worker({bank_account, Id}, #{}),
    Monitor = monitor(process, Writer),
    ?assertEqual(
        {unknown, {append, lost_ack}}, es_kernel_aggregate:execute(Writer, Command)
    ),
    await_stop(Monitor),
    {ok, Reader} = es_kernel_fixture:worker({bank_account, Id}, #{}),
    try
        ?assertEqual(already_committed, es_kernel_aggregate:execute(Reader, Command)),
        ?assertState(Reader, #{balance := 17}, 1)
    after
        gen_server:stop(Reader)
    end.

journal_loss() ->
    {Id, Pid} = start_test_account(#{}),
    {committed, 1} = es_kernel_aggregate:execute(Pid, cmd(deposit, Id, #{amount => 1})),
    Monitor = monitor(process, Pid),
    exit(whereis(es_store_ets_sup), kill),
    await_stop(Monitor),
    ?assertMatch({error, {storage_failure, _}}, es_store_ets:head({bank_account, Id})).

await_stop(Monitor) ->
    receive
        {'DOWN', Monitor, process, _, Reason} -> ?assertEqual(normal, Reason)
    after 1000 -> error(worker_still_alive)
    end.

%% Publish outside the worker to simulate another writer without creating a second owner.
external_append(Revision, Type, #{headers := #{aggregate := Stream}, data := Data} = Command) ->
    Event = es_contract_event:new(Type, 1, maps:get(payload, Data)),
    Envelope = es_contract_event_envelope:new(Command, Revision + 1, 0, Event),
    es_store_ets:append(Stream, Revision, [Envelope]).

aggregate_concurrent_writers() ->
    %% Pause after the negative lookup and decision, just before publication.
    Parent = self(),
    Ref = make_ref(),
    Now = fun() ->
        Parent ! {Ref, self()},
        receive
            {Ref, published} -> 0
        after 1000 -> error(missing_external_append)
        end
    end,
    {Id, Pid} = start_test_account(#{now_fun => Now}),
    Stream = {bank_account, Id},
    ?assertEqual({ok, Pid}, es_kernel_fixture:worker(Stream, #{})),
    Monitor = monitor(process, Pid),
    Request = gen_server:send_request(Pid, cmd(deposit, Id, #{amount => 200})),
    receive
        {Ref, Pid} -> ok
    after 1000 -> error(worker_did_not_decide)
    end,
    {ok, 1} = external_append(0, deposited, cmd(deposit, Id, #{amount => 100})),
    Pid ! {Ref, published},
    ?assertEqual(
        {reply, {failed, {wrong_expected_revision, 0, 1}}},
        gen_server:receive_response(Request, 1000)
    ),
    await_stop(Monitor),
    ?assertMatch(
        {ok, [#{headers := #{sequence := 1}, data := #{payload := #{amount := 100}}}]},
        es_store_ets:read_stream(Stream, {1, infinity}, 2)
    ),
    {ok, Reader} = es_kernel_fixture:worker(Stream, #{}),
    ?assertState(Reader, #{balance := 100}, 1).

aggregate_retry_on_stale_writer() ->
    {Id, Pid} = start_test_account(#{}),
    Stream = {bank_account, Id},
    Credit = cmd(deposit, Id, #{amount => 100}),
    Debit = cmd(withdraw, Id, #{amount => 200}),
    {ok, 1} = external_append(0, deposited, Credit),
    %% The worker remains at revision zero. Membership alone answers every retry.
    ?assertEqual(already_committed, es_kernel_aggregate:execute(Pid, Credit)),
    {ok, 2} = external_append(1, deposited, cmd(deposit, Id, #{amount => 100})),
    {ok, 3} = external_append(2, withdrawn, Debit),
    %% A decision on the stale state would reject the withdrawal.
    ?assertEqual(already_committed, es_kernel_aggregate:execute(Pid, Debit)),
    {ok, 4} = external_append(3, deposited, cmd(deposit, Id, #{amount => 5})),
    %% Membership also wins over a stale precondition.
    Next = es_contract_command_envelope:new(
        Stream, es_contract_command:new(deposit, 1, #{amount => 1}), #{expected_revision => 4}
    ),
    {ok, 5} = external_append(4, deposited, Next),
    ?assertEqual(already_committed, es_kernel_aggregate:execute(Pid, Next)),
    ?assertEqual({ok, Pid}, es_kernel_fixture:worker(Stream, #{})),
    ?assertState(Pid, #{balance := 0}, 0),
    ?assertEqual({ok, 5}, es_store_ets:head(Stream)).

ignore_cast() ->
    {Id, Pid} = start_test_account(#{inactivity_timeout => infinity}),
    try
        gen_server:cast(Pid, cmd(deposit, Id, #{amount => 200})),
        ?assertEqual(
            {rejected, insufficient_funds},
            es_kernel_aggregate:execute(Pid, cmd(withdraw, Id, #{amount => 1}))
        ),
        ?assertEqual({ok, 0}, es_store_ets:head({bank_account, Id}))
    after
        gen_server:stop(Pid)
    end.

aggregate_event_context() ->
    {Id, Pid} = start_test_account(#{}),
    Store = es_kernel_fixture:store(),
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
        ?assertEqual({committed, 1}, es_kernel_aggregate:execute(Pid, Command)),
        ?assertEqual({committed, 2}, es_kernel_aggregate:execute(Pid, NewCommand)),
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
        {ok, Rehydrated} = es_kernel_fixture:worker(Target, #{}),
        try
            ?assertEqual(already_committed, es_kernel_aggregate:execute(Rehydrated, Command)),
            {committed, 3} = es_kernel_aggregate:execute(
                Rehydrated, cmd(withdraw, Id, #{amount => 84})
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
