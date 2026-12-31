-module(es_kernel_resolution_tests).

-behaviour(es_contract_event_store).
-include_lib("eunit/include/eunit.hrl").

-export([head/1, global_head/0, read_stream/3, read_all/2, command_committed/2, append/3]).

resolution_test_() ->
    [
        group(2500, 2, 2, [
            fun independent_progress/0,
            fun task_crash/0,
            fun resolver_crash/0,
            fun retired_before_indexing/0
        ]),
        group(2500, 1, 2, [fun saturated/0]),
        group(2500, 1, 1, [fun abandoned/0, fun reclaim_dead_caller/0]),
        group(400, 1, 2, [
            fun suspended_task/0,
            fun blocked_supervisor/0,
            fun stale_completion/0,
            fun delayed_publication/0
        ])
    ].

group(Timeout, Tasks, Waiters, Cases) ->
    {foreach, fun() -> setup(Timeout, Tasks, Waiters) end, fun cleanup/1, Cases}.

setup(Timeout, Tasks, Waiters) ->
    Domain = #{runtime => erlang, module => bank_account_aggregate},
    ok = es_kernel_registry:register(?MODULE, #{domain => Domain}),
    ok = es_store_ets:start(),
    es_kernel_fixture:start(es_kernel_store:new(?MODULE), #{
        inactivity_timeout => infinity,
        resolution_timeout => Timeout,
        max_pending_resolutions => Tasks,
        max_waiters_per_resolution => Waiters
    }).

cleanup(Cleanup) ->
    ok = es_kernel_fixture:stop(Cleanup),
    ok = es_store_ets:stop().

%% Hold real workers inside replay, or after an established transmission. The
%% journal remains available to every other identity throughout the schedule.
head({_, {Observer, _, _}} = Stream) ->
    Observer ! {replay, Stream, self()},
    receive
        proceed -> es_store_ets:head(Stream);
        fail -> {error, {storage_failure, unavailable}}
    after 3500 -> error(stalled_replay)
    end.

global_head() -> es_store_ets:global_head().
read_stream(Stream, Range, Limit) -> es_store_ets:read_stream(Stream, Range, Limit).
read_all(Range, Limit) -> es_store_ets:read_all(Range, Limit).
append(Stream, Revision, Batch) -> es_store_ets:append(Stream, Revision, Batch).

command_committed({_, {Observer, _, hold}} = Stream, Id) ->
    Observer ! {executing, self()},
    receive
        proceed -> es_store_ets:command_committed(Stream, Id)
    after 3500 -> error(stalled_lookup)
    end;
command_committed(Stream, Id) ->
    es_store_ets:command_committed(Stream, Id).

identity() -> {?MODULE, {self(), make_ref(), ready}}.

command(Target) ->
    es_contract_command_envelope:new(Target, es_contract_command:new(deposit, 1, #{amount => 7})).

instance_id() ->
    {ok, Instance} = es_kernel_instance:current(),
    es_kernel_instance:id(Instance).

request(Target) ->
    gen_server:send_request(es_kernel_mgr_aggregate, {resolve, instance_id(), Target, infinity}).

reply(Request) ->
    {reply, Result} = gen_server:receive_response(Request, 1500),
    Result.

resolve(Target, Timeout) ->
    es_kernel_mgr_aggregate:resolve(instance_id(), Target, es_kernel_deadline:new(Timeout)).

replay(Target) ->
    receive
        {replay, Target, Worker} -> Worker
    after 1000 -> error(missing_replay)
    end.

warm(Target) ->
    Request = request(Target),
    Worker = replay(Target),
    Worker ! proceed,
    {ok, Inc} = reply(Request),
    {Worker, Inc}.

down(Ref) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> Reason
    after 1500 -> error(missing_down)
    end.

task() ->
    [Pid] = [
        Pid
     || {_, Pid, worker, [es_kernel_resolution]} <-
            supervisor:which_children(es_kernel_resolution_sup),
        is_process_alive(Pid)
    ],
    Pid.

independent_progress() ->
    A = identity(),
    B = identity(),
    First = request(A),
    Worker = replay(A),
    Task = task(),
    ?assertEqual({failed, interaction_timeout}, es_kernel:dispatch(command(A), #{timeout => 50})),
    Last = request(A),
    _ = sys:get_state(es_kernel_mgr_aggregate),
    ?assertEqual(Task, task()),
    warm(B),
    ?assertEqual({committed, 1}, es_kernel:dispatch(command(B))),
    Worker ! proceed,
    {ok, Inc} = reply(First),
    ?assertEqual({ok, Inc}, reply(Last)),
    ?assertEqual({ok, 0}, es_store_ets:head(A)),
    ?assertEqual({committed, 1}, es_kernel:dispatch(command(A))).

saturated() ->
    A = identity(),
    B = identity(),
    C = identity(),
    warm(B),
    First = request(A),
    Worker = replay(A),
    Second = request(A),
    ?assertEqual(
        {failed, {resolution_failed, waiter_capacity_exceeded}},
        es_kernel:dispatch(command(A))
    ),
    ?assertEqual(
        {failed, {resolution_failed, resolution_capacity_exceeded}},
        es_kernel:dispatch(command(C))
    ),
    ?assertEqual({error, not_found}, supervisor:which_child(es_kernel_aggregate_sup, C)),
    ?assertEqual({committed, 1}, es_kernel:dispatch(command(B))),
    Worker ! proceed,
    {ok, Inc} = reply(First),
    ?assertEqual({ok, Inc}, reply(Second)),
    warm(C).

abandoned() ->
    A = identity(),
    Observer = self(),
    Caller = spawn_link(fun() -> Observer ! {self(), resolve(A, 150)} end),
    Worker = replay(A),
    Task = task(),
    Ref = monitor(process, Task),
    receive
        {Caller, Result} -> ?assertEqual({error, interaction_timeout}, Result)
    after 1000 -> error(missing_expiry)
    end,
    ?assertEqual({error, resolution_capacity_exceeded}, resolve(identity(), infinity)),
    ?assertEqual(Task, task()),
    Worker ! proceed,
    normal = down(Ref),
    %% A suspended worker cannot answer a new discovery. The successful result
    %% with no waiters must already have populated the resolver's index.
    ok = sys:suspend(Worker),
    try
        {ok, Inc} = resolve(A, 200),
        ?assertNot(es_kernel_incarnation:retired(Inc))
    after
        ok = sys:resume(Worker)
    end.

reclaim_dead_caller() ->
    A = identity(),
    {Caller, Ref} = spawn_monitor(fun() -> resolve(A, infinity) end),
    Worker = replay(A),
    Mgr = whereis(es_kernel_mgr_aggregate),
    ok = sys:suspend(Mgr),
    %% Put the join ahead of DOWN in the resolver mailbox.
    Next = request(A),
    exit(Caller, kill),
    killed = down(Ref),
    ok = sys:resume(Mgr),
    ?assertEqual({error, waiter_capacity_exceeded}, resolve(A, infinity)),
    Worker ! proceed,
    ?assertMatch({ok, _}, reply(Next)).

task_crash() ->
    A = identity(),
    First = request(A),
    Worker = replay(A),
    Second = request(A),
    Manager = whereis(es_kernel_mgr_aggregate),
    _ = sys:get_state(Manager),
    exit(task(), kill),
    ?assertEqual({error, {discovery_failed, killed}}, reply(First)),
    ?assertEqual({error, {discovery_failed, killed}}, reply(Second)),
    ?assertEqual(Manager, whereis(es_kernel_mgr_aggregate)),
    Worker ! proceed,
    ?assertEqual({ok, gen_server:call(Worker, discover)}, resolve(A, infinity)).

resolver_crash() ->
    Observer = self(),
    A = identity(),
    B = {?MODULE, {Observer, make_ref(), hold}},
    {Active, Before} = warm(B),
    Sender = spawn_link(fun() -> Observer ! {self(), es_kernel:dispatch(command(B))} end),
    receive
        {executing, Active} -> ok
    after 1000 -> error(no_execution)
    end,
    Caller = spawn_link(fun() -> Observer ! {self(), resolve(A, infinity)} end),
    Replaying = replay(A),
    TaskRef = monitor(process, task()),
    Manager = whereis(es_kernel_mgr_aggregate),
    exit(Manager, kill),
    receive
        {Caller, Result} -> ?assertEqual({error, {resolver_unavailable, killed}}, Result)
    after 1000 -> error(missing_failure)
    end,
    killed = down(TaskRef),
    {ok, {_, Replacement, _, _}} = supervisor:which_child(
        es_kernel_resolution_sup, es_kernel_mgr_aggregate
    ),
    ?assertNotEqual(Manager, Replacement),
    Active ! proceed,
    receive
        {Sender, Outcome} -> ?assertEqual({committed, 1}, Outcome)
    after 1000 -> error(missing_outcome)
    end,
    Replaying ! proceed,
    ?assertEqual({ok, gen_server:call(Replaying, discover)}, resolve(A, infinity)),
    {ok, After} = resolve(B, infinity),
    ?assertEqual(es_kernel_incarnation:id(Before), es_kernel_incarnation:id(After)),
    retired = gen_server:call(Active, {retire, instance_id()}),
    ?assert(es_kernel_incarnation:retired(Before)),
    ?assert(es_kernel_incarnation:retired(After)).

suspended_task() ->
    A = identity(),
    First = request(A),
    Worker = replay(A),
    Task = task(),
    Ref = monitor(process, Task),
    true = erlang:suspend_process(Task),
    Second = request(A),
    ?assertEqual({error, resolution_timeout}, reply(First)),
    ?assertEqual({error, resolution_timeout}, reply(Second)),
    killed = down(Ref),
    Worker ! proceed,
    ?assertEqual({ok, gen_server:call(Worker, discover)}, resolve(A, infinity)).

blocked_supervisor() ->
    B = identity(),
    {_, Inc} = warm(B),
    Sup = whereis(es_kernel_aggregate_sup),
    ok = sys:suspend(Sup),
    try
        A = request(identity()),
        ?assertEqual({ok, Inc}, resolve(B, 200)),
        ?assertEqual({error, resolution_timeout}, reply(A))
    after
        ok = sys:resume(Sup)
    end.

%% Freeze publication while a real result is queued. The task's termination
%% is the send barrier; the full task budget then elapses before resumption.
freeze(Target) ->
    First = request(Target),
    Worker = replay(Target),
    TaskRef = monitor(process, task()),
    ok = sys:suspend(es_kernel_mgr_aggregate),
    {First, Worker, TaskRef}.

past_expiry() ->
    {ok, Timeout} = application:get_env(es_kernel, resolution_timeout),
    Ref = erlang:start_timer(Timeout, self(), elapsed),
    receive
        {timeout, Ref, elapsed} -> ok
    after 1000 -> error(timer_missing)
    end.

retired_before_indexing() ->
    A = identity(),
    {First, Worker, Ref} = freeze(A),
    Second = request(A),
    Worker ! proceed,
    normal = down(Ref),
    Old = gen_server:call(Worker, discover),
    retired = gen_server:call(Worker, {retire, instance_id()}),
    ok = sys:resume(es_kernel_mgr_aggregate),
    Successor = replay(A),
    ?assertNotEqual(Worker, Successor),
    ?assertEqual({error, waiter_capacity_exceeded}, resolve(A, infinity)),
    Successor ! proceed,
    {ok, New} = reply(First),
    ?assertNotEqual(es_kernel_incarnation:id(Old), es_kernel_incarnation:id(New)),
    ?assertEqual({ok, New}, reply(Second)).

stale_completion() ->
    A = identity(),
    {First, Worker, Ref} = freeze(A),
    %% A new request is queued before the old result, DOWN and timeout. On
    %% receipt the old attempt has expired. None may close its replacement.
    Next = request(A),
    Gone = monitor(process, Worker),
    Worker ! fail,
    normal = down(Ref),
    ?assertMatch({rehydration_failed, _}, down(Gone)),
    past_expiry(),
    ok = sys:resume(es_kernel_mgr_aggregate),
    ?assertEqual({error, resolution_timeout}, reply(First)),
    Successor = replay(A),
    Successor ! proceed,
    ?assertMatch({ok, _}, reply(Next)).

delayed_publication() ->
    A = identity(),
    {First, Worker, Ref} = freeze(A),
    Worker ! proceed,
    normal = down(Ref),
    past_expiry(),
    ok = sys:resume(es_kernel_mgr_aggregate),
    ?assertEqual({error, resolution_timeout}, reply(First)),
    ok = sys:suspend(Worker),
    try
        ?assertEqual({error, interaction_timeout}, resolve(A, 50))
    after
        ok = sys:resume(Worker)
    end,
    ?assertEqual({ok, gen_server:call(Worker, discover)}, resolve(A, infinity)).
