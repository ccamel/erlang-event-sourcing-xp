-module(es_kernel_mgr_aggregate_tests).

-include_lib("eunit/include/eunit.hrl").

-behaviour(es_contract_aggregate).
-export([init/0, handle_command/2, apply_event/2]).

suite_test_() ->
    TestCases =
        [
            {"aggregate_behaviour", fun aggregate_behaviour/0},
            {"aggregate_dispatch_isolation", fun aggregate_dispatch_isolation/0},
            {"native_command_boundary", fun native_command_boundary/0},
            {"aggregate_passivation", fun aggregate_passivation/0},
            {"aggregate_invalid_command", fun aggregate_invalid_command/0},
            {"aggregate_survives_dead_worker", fun aggregate_survives_dead_worker/0}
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

    StoreContext = es_kernel_app:get_store_context(),
    {EventStore, SnapshotStore} = StoreContext,
    EventStore:start(),
    case SnapshotStore =:= EventStore of
        true -> ok;
        false -> SnapshotStore:start()
    end,

    %% Start the aggregate supervisor needed by the manager
    case whereis(es_kernel_aggregate_sup) of
        undefined ->
            {ok, _Pid} = es_kernel_aggregate_sup:start_link();
        _Pid ->
            ok
    end,

    %% Stop the manager if it's already running (from previous test)
    case whereis(es_kernel_mgr_aggregate) of
        undefined ->
            ok;
        MgrPid ->
            unlink(MgrPid),
            exit(MgrPid, kill),
            timer:sleep(10)
    end,

    StoreContext.

teardown({EventStore, SnapshotStore}) ->
    %% Stop the manager if running
    case whereis(es_kernel_mgr_aggregate) of
        undefined ->
            ok;
        MgrPid ->
            unlink(MgrPid),
            exit(MgrPid, kill),
            timer:sleep(10)
    end,

    %% Stop the aggregate supervisor
    case whereis(es_kernel_aggregate_sup) of
        undefined ->
            ok;
        Pid ->
            unlink(Pid),
            exit(Pid, shutdown),
            %% Wait for it to terminate
            timer:sleep(10)
    end,
    case SnapshotStore =:= EventStore of
        true ->
            EventStore:stop();
        false ->
            SnapshotStore:stop(),
            EventStore:stop()
    end.

%%%  Test cases

agg_id(AggregateType, Id) ->
    ChildId = {es_kernel_aggregate, AggregateType, Id},
    {ChildId, AggPid, worker, _} =
        lists:keyfind(ChildId, 1, supervisor:which_children(es_kernel_aggregate_sup)),
    AggPid.

cmd(Type, Id, Payload) ->
    es_contract_command_envelope:new({bank_account, Id}, es_contract_command:new(Type, 1, Payload)).

-define(assertState(Pid, Id, ExpectedState, ExpectedSeq), begin
    StoreCtx = es_kernel_app:get_store_context(),
    ?assertMatch(
        {state, bank_account, #{runtime := erlang, module := bank_account_aggregate}, _, StoreCtx,
            Id, ExpectedState, ExpectedSeq, _, _, _, _, _},
        sys:get_state(Pid)
    )
end).

aggregate_behaviour() ->
    Pid = start_mgr(5000),
    Id = <<"123">>,

    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 100}, 1),

    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 200}, 2),

    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(withdraw, Id, #{amount => 50}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 150}, 3),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

%% Record exactly what a native decision received, without filtering any fields.
init() -> empty.

handle_command(#{type := capture} = Message, empty) ->
    {accepted, [es_contract_event:new(captured, 1, Message)]}.

apply_event(Message, _) -> Message.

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
        ?assertEqual(ok, es_kernel:dispatch(Envelope)),
        ?assertEqual(ok, es_kernel:dispatch(Envelope)),
        ?assertEqual(
            {error, {precondition_failed, 0, 1}},
            es_kernel:dispatch(Envelope#{headers := Headers#{id := <<43:128>>}})
        ),
        [Event] = es_kernel_store:retrieve_events(
            es_kernel_app:get_store_context(), Target, es_contract_range:new(1, infinity)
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
    ok = es_kernel:dispatch(cmd(deposit, A, #{amount => 10})),
    ok = es_kernel:dispatch(cmd(deposit, B, #{amount => 10})),
    AggPid = agg_id(bank_account, A),
    ok = sys:suspend(AggPid),
    {Deposit, Withdraw} =
        try
            %% Send all three calls from one process so the router sees them in order.
            DepositReq = gen_server:send_request(Pid, cmd(deposit, A, #{amount => 50})),
            WithdrawReq = gen_server:send_request(Pid, cmd(withdraw, A, #{amount => 60})),
            ?assertEqual(ok, gen_server:call(Pid, cmd(deposit, B, #{amount => 20}), 1000)),
            {DepositReq, WithdrawReq}
        after
            ok = sys:resume(AggPid)
        end,
    ?assertEqual({reply, ok}, gen_server:receive_response(Deposit, 1000)),
    ?assertEqual({reply, ok}, gen_server:receive_response(Withdraw, 1000)),
    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

aggregate_passivation() ->
    Pid = start_mgr(1000),
    Id = <<"123">>,

    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(withdraw, Id, #{amount => 25}))
    ),

    AggPid = agg_id(bank_account, Id),
    ?assertState(AggPid, Id, #{balance := 75}, 2),

    % wait for the aggregate to be passivated
    timer:sleep(2000),

    ?assertNot(is_process_alive(AggPid)),

    ?assertEqual(
        ok,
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
            ?assertMatch({error, {invalid_command_envelope, _}}, es_kernel:dispatch(Bad))
        end,
        Invalid
    ),
    ?assertEqual([], supervisor:which_children(es_kernel_aggregate_sup)),
    ?assertEqual(
        {error, insufficient_funds},
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(withdraw, Id, #{amount => 100}))
    ),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

aggregate_survives_dead_worker() ->
    Pid = start_mgr(5000),
    Id = <<"123">>,

    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 100}))
    ),
    AggPid = agg_id(bank_account, Id),
    ok = sys:suspend(AggPid),
    Command = cmd(deposit, Id, #{amount => 10}),
    Req = gen_server:send_request(Pid, Command),
    %% The manager has forwarded the request before handling this system call.
    _ = sys:get_state(Pid, 1000),
    exit(AggPid, kill),
    CallExit = {killed, {gen_server, call, [AggPid, Command, infinity]}},
    ?assertEqual(
        {reply, {error, {aggregate_down, CallExit}}},
        gen_server:receive_response(Req, 1000)
    ),

    %% Next dispatch should start a fresh aggregate and succeed (rehydrated to previous balance)
    ?assertEqual(
        ok,
        es_kernel_mgr_aggregate:dispatch(Pid, cmd(deposit, Id, #{amount => 20}))
    ),
    ?assertState(agg_id(bank_account, Id), Id, #{balance := 120}, 2),

    ?assertEqual(ok, es_kernel_mgr_aggregate:stop(Pid)).

start_mgr(Timeout) ->
    StoreContext = es_kernel_app:get_store_context(),
    {ok, Pid} =
        es_kernel_mgr_aggregate:start_link(
            StoreContext,
            #{timeout => Timeout}
        ),
    Pid.
