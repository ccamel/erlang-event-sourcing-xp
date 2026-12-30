-module(es_kernel_mgr_aggregate_tests).

-include_lib("eunit/include/eunit.hrl").

-behaviour(es_contract_aggregate).
-export([init/0, handle_command/2, apply_event/2]).
-export([head/1, read_stream/3, command_committed/2, append/3]).

suite_test_() ->
    TestCases =
        [
            {"aggregate_behaviour", fun aggregate_behaviour/0},
            {"aggregate_dispatch_isolation", fun aggregate_dispatch_isolation/0},
            {"native_command_boundary", fun native_command_boundary/0},
            {"aggregate_passivation", fun aggregate_passivation/0},
            {"aggregate_invalid_command", fun aggregate_invalid_command/0},
            {"aggregate_survives_dead_worker", fun aggregate_survives_dead_worker/0},
            {"failure before transmission", fun resolution_failure/0},
            {"confirmed rollback keeps the worker", fun rollback/0},
            {"duplicate at append retires the worker", fun duplicate_at_append/0},
            {"invalid batch retires the worker", fun invalid_batch/0},
            {"corrupt lookup retires the worker", fun corrupt_lookup/0},
            {"confirmation precedes evolution which precedes the next decision",
                fun blocked_evolution/0},
            {"death after publication before reply", fun lost_reply/0},
            {"death after reply before evolution", fun lost_materialization/0}
        ],
    {foreach, fun setup/0, fun teardown/1, TestCases}.

setup() ->
    %% Set test configuration before starting the application
    application:load(es_kernel),
    application:set_env(es_kernel, event_store, es_store_ets),
    application:set_env(es_kernel, snapshot_store, es_store_ets),
    %% Register aggregate type mapping for tests
    es_kernel_registry:register(
        bank_account, #{domain => #{runtime => erlang, module => bank_account_aggregate}}
    ),

    ok = es_store_ets:start(),

    ok = es_kernel_registry:register(?MODULE, #{domain => #{runtime => erlang, module => ?MODULE}}),
    {ok, Sup} = es_kernel_aggregate_sup:start_link(),
    Sup.

teardown(Sup) ->
    case whereis(es_kernel_mgr_aggregate) of
        undefined -> ok;
        Mgr -> es_kernel_mgr_aggregate:stop(Mgr)
    end,
    unlink(Sup),
    gen_server:stop(Sup, shutdown, 1000),
    ok = es_store_ets:stop().

%%%  Test cases

agg_id(AggregateType, Id) ->
    ChildId = {es_kernel_aggregate, AggregateType, Id},
    {ChildId, AggPid, worker, _} =
        lists:keyfind(ChildId, 1, supervisor:which_children(es_kernel_aggregate_sup)),
    AggPid.

cmd(Type, Id, Payload) ->
    es_contract_command_envelope:new({bank_account, Id}, es_contract_command:new(Type, 1, Payload)).

-define(assertState(Pid, Id, ExpectedState, ExpectedSeq),
    ?assertMatch(
        {state, {bank_account, Id}, _, _, _, {materialization, ExpectedState, ExpectedSeq}, _, _,
            _},
        sys:get_state(Pid)
    )
).

aggregate_behaviour() ->
    Pid = start_mgr(5000),
    Id = <<"123">>,

    ?assertEqual(
        {committed, 1},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 100}, 1),

    ?assertEqual(
        {committed, 2},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 200}, 2),

    ?assertEqual(
        {committed, 3},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(withdraw, Id, #{amount => 50}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 150}, 3),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

%% Record exactly what a native decision received, without filtering any fields.
init() -> 0.

handle_command(#{type := capture} = Message, 0) ->
    {accepted, [es_contract_event:new(captured, 1, Message)]};
handle_command(#{type := pair, payload := Counters}, _) ->
    atomics:add(Counters, 1, 1),
    {accepted, [es_contract_event:new(added, 1, N) || N <- [2, 3]]};
handle_command(#{type := check, payload := Total}, Total) ->
    {accepted, []};
handle_command(#{type := check}, Total) ->
    {rejected, {wrong_total, Total}}.

apply_event(#{type := captured} = Message, _) ->
    Message;
apply_event(#{type := added, payload := N}, Total) ->
    {Observer, Counters, Fault} = get(fixture),
    atomics:add(Counters, 2, 1),
    case {Fault, Total, atomics:get(Counters, 2)} of
        {block_evolution, 0, 1} -> barrier(Observer, evolving);
        _ -> ok
    end,
    Total + N.

native_command_boundary() ->
    Pid = start_mgr(5000),
    Type = native_command_capture,
    ok = es_kernel_registry:register(Type, #{domain => #{runtime => erlang, module => ?MODULE}}),
    Target = {Type, make_ref()},
    Data = #{type => capture, schema_version => 7, payload => #{aggregate => business_data}},
    Headers = #{aggregate => Target, id => <<42:128>>, expected_revision => 0},
    Metadata = #{tags => [audit], <<"tenant">> => 123},
    Envelope = #{headers => Headers, data => Data, metadata => Metadata},
    try
        ?assertEqual({committed, 1}, es_kernel:dispatch(Envelope)),
        ?assertEqual(already_committed, es_kernel:dispatch(Envelope)),
        ?assertEqual(
            {failed, {precondition_failed, 0, 1}},
            es_kernel:dispatch(Envelope#{headers := Headers#{id := <<43:128>>}})
        ),
        {ok, [Event]} = es_kernel_store:read_stream(
            es_kernel_app:get_store_context(), Target, {1, infinity}, 2
        ),
        ?assertMatch(#{data := #{type := captured, schema_version := 1, payload := Data}}, Event),
        ?assertEqual(Metadata, maps:get(metadata, Event)),
        ?assertMatch(#{headers := #{command_id := <<42:128>>}}, Event)
    after
        es_kernel_mgr_aggregate:stop(Pid)
    end.

aggregate_dispatch_isolation() ->
    Pid = start_mgr(5000),
    A = <<"a">>,
    B = <<"b">>,
    {committed, 1} = es_kernel:dispatch(cmd(deposit, A, #{amount => 10})),
    {committed, 1} = es_kernel:dispatch(cmd(deposit, B, #{amount => 10})),
    AggPid = agg_id(bank_account, A),
    ok = sys:suspend(AggPid),
    {Deposit, Withdraw} =
        try
            %% Send all three calls from one process so the router sees them in order.
            DepositReq = gen_server:send_request(Pid, cmd(deposit, A, #{amount => 50})),
            WithdrawReq = gen_server:send_request(Pid, cmd(withdraw, A, #{amount => 60})),
            ?assertEqual(
                {committed, 2}, gen_server:call(Pid, cmd(deposit, B, #{amount => 20}), 1000)
            ),
            {DepositReq, WithdrawReq}
        after
            ok = sys:resume(AggPid)
        end,
    ?assertEqual({reply, {committed, 2}}, gen_server:receive_response(Deposit, 1000)),
    ?assertEqual({reply, {committed, 3}}, gen_server:receive_response(Withdraw, 1000)),
    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

aggregate_passivation() ->
    Pid = start_mgr(100),
    Id = <<"123">>,
    {committed, 1} = es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100})),
    AggPid = agg_id(bank_account, Id),
    Ref = monitor(process, AggPid),
    {committed, 2} = es_kernel_mgr_aggregate:dispatch(Pid, cmd(withdraw, Id, #{amount => 25})),
    ?assertState(AggPid, Id, #{balance := 75}, 2),
    await_down(Ref, normal),

    ?assertEqual(
        {committed, 3},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 30}))
    ),

    ?assertState(agg_id(bank_account, Id), Id, #{balance := 105}, 3),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

aggregate_invalid_command() ->
    Pid = start_mgr(5000),
    Id = <<"123">>,

    #{headers := Headers, data := Data} = Envelope = cmd(deposit, Id, #{amount => 1}),
    Invalid = [
        invalid,
        Envelope#{tags => []},
        Envelope#{headers := Headers#{expected_revision => undefined}},
        Envelope#{data := Data#{schema_version := 0}},
        Envelope#{data := Data#{aggregate => {bank_account, Id}}},
        Envelope#{metadata := #{1 => invalid}}
    ],
    lists:foreach(
        fun(Bad) ->
            ?assertMatch({failed, {invalid_command_envelope, _}}, es_kernel:dispatch(Bad))
        end,
        Invalid
    ),
    ?assertEqual([], supervisor:which_children(es_kernel_aggregate_sup)),
    ?assertEqual(
        {rejected, insufficient_funds},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(withdraw, Id, #{amount => 100}))
    ),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

aggregate_survives_dead_worker() ->
    Pid = start_mgr(5000),
    Id = <<"123">>,

    ?assertEqual(
        {committed, 1},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    AggPid = agg_id(bank_account, Id),
    ok = sys:suspend(AggPid),
    Command = cmd(deposit, Id, #{amount => 10}),
    Req = gen_server:send_request(Pid, Command),
    %% The manager has forwarded the request before handling this system call.
    _ = sys:get_state(Pid, 1000),
    exit(AggPid, kill),
    ?assertEqual(
        {reply, {unknown, {transmission, killed}}},
        gen_server:receive_response(Req, 1000)
    ),

    %% Next dispatch should start a fresh aggregate and succeed (rehydrated to previous balance)
    ?assertEqual(
        {committed, 2},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 20}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 120}, 2),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

%% Exercise the real router and ETS journal. Faults are scoped to a unique
%% stream. Count decisions separately from evolutions, including replay.
fixture(Fault) ->
    Counters = atomics:new(2, []),
    Stream = {?MODULE, {self(), Counters, Fault}},
    Command = es_contract_command_envelope:new(Stream, es_contract_command:new(pair, 1, Counters)),
    {ok, Mgr} = es_kernel_mgr_aggregate:start_link(es_kernel_store:new(?MODULE), #{
        timeout => infinity
    }),
    unlink(Mgr),
    {Mgr, Stream, Command, Counters}.

check(Stream, Total) ->
    es_contract_command_envelope:new(Stream, es_contract_command:new(check, 1, Total)).

head({_, {_, _, head_failure}}) ->
    {error, {storage_failure, unavailable}};
head({_, Fixture} = Stream) ->
    put(fixture, Fixture),
    es_store_ets:head(Stream).

read_stream(Stream, Range, Limit) ->
    es_store_ets:read_stream(Stream, Range, Limit).

command_committed({_, {_, _, corrupt}} = Stream, Id) ->
    case get(lookup) of
        undefined ->
            put(lookup, done),
            es_store_ets:command_committed(Stream, Id);
        done ->
            {error, {corrupted_event, unreadable}}
    end;
command_committed(Stream, Id) ->
    es_store_ets:command_committed(Stream, Id).

append({_, {Observer, _, Fault}} = Stream, Revision, Batch) ->
    case Fault of
        rollback ->
            {error, {storage_failure, rolled_back}};
        invalid_batch ->
            {error, {invalid_batch, invalid_sequence}};
        duplicate ->
            {ok, 2} = es_store_ets:append(Stream, Revision, Batch),
            es_store_ets:append(Stream, Revision, Batch);
        block_reply ->
            Result = es_store_ets:append(Stream, Revision, Batch),
            barrier(Observer, published),
            Result;
        block_evolution ->
            es_store_ets:append(Stream, Revision, Batch)
    end.

barrier(Observer, Stage) ->
    Observer ! {Stage, self()},
    receive
        proceed -> ok
    after 2000 -> error({barrier_timeout, Stage})
    end.

await(Stage) ->
    receive
        {Stage, Worker} -> Worker
    after 1000 -> error({missing_barrier, Stage})
    end.

await_down(Ref, Expected) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> ?assertEqual(Expected, Reason)
    after 1000 -> error(worker_still_alive)
    end.

resolution_failure() ->
    ?assertEqual(
        {failed, kernel_unavailable}, es_kernel:dispatch(cmd(deposit, make_ref(), #{amount => 1}))
    ),
    {_, _, Command, Counters} = fixture(head_failure),
    Failure = {rehydration_failed, {head_failed, {storage_failure, unavailable}}},
    ?assertMatch({failed, {resolution_failed, {Failure, _}}}, es_kernel:dispatch(Command)),
    ?assertEqual(0, atomics:get(Counters, 1)).

rollback() ->
    {_, {Type, Id} = Stream, Command, Counters} = fixture(rollback),
    accepted_noop = es_kernel:dispatch(check(Stream, 0)),
    Worker = agg_id(Type, Id),
    ?assertEqual({failed, {storage_failure, rolled_back}}, es_kernel:dispatch(Command)),
    ?assertEqual({ok, 0}, es_store_ets:head(Stream)),
    ?assertEqual(accepted_noop, es_kernel:dispatch(check(Stream, 0))),
    ?assertEqual(Worker, agg_id(Type, Id)),
    ?assertEqual(1, atomics:get(Counters, 1)),
    ?assertEqual(0, atomics:get(Counters, 2)).

duplicate_at_append() ->
    {_, Stream, Command, Counters} = fixture(duplicate),
    Ref = monitor_ready(Stream),
    ?assertEqual(already_committed, es_kernel:dispatch(Command)),
    await_down(Ref, normal),
    ?assertEqual(0, atomics:get(Counters, 2)),
    assert_recovery(Stream, Command, Counters).

invalid_batch() ->
    {_, Stream, Command, _} = fixture(invalid_batch),
    Ref = monitor_ready(Stream),
    ?assertEqual({failed, {invalid_batch, invalid_sequence}}, es_kernel:dispatch(Command)),
    await_down(Ref, normal),
    ?assertEqual({ok, 0}, es_store_ets:head(Stream)).

corrupt_lookup() ->
    {_, Stream, Command, Counters} = fixture(corrupt),
    Ref = monitor_ready(Stream),
    ?assertEqual(
        {failed, {command_lookup_failed, {corrupted_event, unreadable}}},
        es_kernel:dispatch(Command)
    ),
    await_down(Ref, normal),
    ?assertEqual(0, atomics:get(Counters, 1)),
    ?assertEqual({ok, 0}, es_store_ets:head(Stream)).

monitor_ready({Type, Id} = Stream) ->
    accepted_noop = es_kernel:dispatch(check(Stream, 0)),
    monitor(process, agg_id(Type, Id)).

blocked_evolution() ->
    {Mgr, Stream, Command, Counters} = fixture(block_evolution),
    ?assertEqual({committed, 2}, es_kernel:dispatch(Command)),
    Worker = await(evolving),
    ?assertEqual({ok, 2}, es_store_ets:head(Stream)),
    Req = gen_server:send_request(Mgr, check(Stream, 5)),
    %% The manager has forwarded the next command to the blocked worker.
    _ = sys:get_state(Mgr),
    ?assertEqual(timeout, gen_server:wait_response(Req, 0)),
    Worker ! proceed,
    ?assertEqual({reply, accepted_noop}, gen_server:receive_response(Req, 1000)),
    ?assertEqual(2, atomics:get(Counters, 2)).

lost_reply() ->
    {Mgr, Stream, Command, Counters} = fixture(block_reply),
    Req = gen_server:send_request(Mgr, Command),
    Worker = await(published),
    exit(Worker, kill),
    ?assertEqual(
        {reply, {unknown, {transmission, killed}}}, gen_server:receive_response(Req, 1000)
    ),
    assert_recovery(Stream, Command, Counters).

lost_materialization() ->
    {_, Stream, Command, Counters} = fixture(block_evolution),
    ?assertEqual({committed, 2}, es_kernel:dispatch(Command)),
    Worker = await(evolving),
    Ref = monitor(process, Worker),
    exit(Worker, kill),
    await_down(Ref, killed),
    assert_recovery(Stream, Command, Counters).

assert_recovery(Stream, Command, Counters) ->
    ?assertEqual(already_committed, es_kernel:dispatch(Command)),
    ?assertEqual(accepted_noop, es_kernel:dispatch(check(Stream, 5))),
    ?assertEqual(1, atomics:get(Counters, 1)),
    ?assertEqual({ok, 2}, es_store_ets:head(Stream)).

start_mgr(Timeout) ->
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid} =
        es_kernel_mgr_aggregate:start_link(
            StoreContext,
            #{timeout => Timeout}
        ),
    Pid.
