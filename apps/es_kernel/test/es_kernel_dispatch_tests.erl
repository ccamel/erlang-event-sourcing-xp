-module(es_kernel_dispatch_tests).

-include_lib("eunit/include/eunit.hrl").

-behaviour(es_contract_aggregate).
-export([init/0, handle_command/2, apply_event/2]).

interaction_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun validation_priority/0,
        fun resolution_expiry/0,
        fun address_fidelity/0,
        fun passivation_before_send/0,
        fun retirement_before_execution/0,
        fun renewal_after_shutdown/0,
        fun renewal_without_budget/0,
        fun reply_before_down/0,
        fun normal_exit_without_witness/0,
        fun late_reply/0
    ]}.

setup() ->
    ok = es_kernel_registry:register(?MODULE, #{domain => #{runtime => erlang, module => ?MODULE}}),
    ok = es_store_ets:start(),
    es_kernel_fixture:start(es_kernel_store:new(es_store_ets), #{
        inactivity_timeout => infinity, dispatch_timeout => 150
    }).

cleanup(Cleanup) ->
    ok = es_kernel_fixture:stop(Cleanup),
    ok = es_store_ets:stop().

%% No durable command marker can hide an unintended second decision.
init() -> 0.
apply_event(_, _) -> error(unexpected_event).
handle_command(#{type := Type, payload := {Observer, Counter}}, 0) ->
    atomics:add(Counter, 1, 1),
    case Type of
        hold ->
            Observer ! {deciding, self()},
            receive
                proceed -> {accepted, []}
            after 3000 -> error(stalled_decision)
            end;
        reject ->
            {rejected, declined};
        check ->
            {accepted, []}
    end.

command(Type) ->
    Target = {?MODULE, make_ref()},
    Counter = atomics:new(1, []),
    Message = es_contract_command:new(Type, 1, {self(), Counter}),
    Options = #{expected_revision => 0, metadata => #{trace => make_ref()}},
    {Target, es_contract_command_envelope:new(Target, Message, Options), Counter}.

instance_id() ->
    {ok, Instance} = es_kernel_instance:current(),
    es_kernel_instance:id(Instance).

resolve(Target) ->
    {ok, Inc} = es_kernel_mgr_aggregate:resolve(instance_id(), Target, infinity),
    Inc.

worker(Target) ->
    {ok, {Target, Pid, worker, _}} = supervisor:which_child(es_kernel_aggregate_sup, Target),
    Pid.

validation_priority() ->
    {Target, Envelope, Count} = command(check),
    Invalid = [
        {[], not_a_map},
        {#{timout => 5}, {unknown_option, timout}},
        {#{timeout => 0, extra => true}, {unknown_option, extra}}
        | [{#{timeout => T}, {invalid_timeout, T}} || T <- [undefined, -1, 1.0, 4294967296]]
    ],
    lists:foreach(
        fun({Options, Reason}) ->
            ?assertEqual(
                {failed, {invalid_dispatch_options, Reason}}, es_kernel:dispatch(bad, Options)
            )
        end,
        Invalid
    ),
    ?assertMatch({failed, {invalid_command_envelope, _}}, es_kernel:dispatch(bad, #{timeout => 0})),
    ?assertEqual({failed, interaction_timeout}, es_kernel:dispatch(Envelope, #{timeout => 0})),
    ?assertEqual({error, not_found}, supervisor:which_child(es_kernel_aggregate_sup, Target)),
    ?assertEqual(accepted_noop, es_kernel:dispatch(Envelope, #{timeout => 4294967295})),
    ?assertEqual(accepted_noop, es_kernel:dispatch(Envelope, #{timeout => infinity})),
    ?assertEqual(2, atomics:get(Count, 1)),
    ok = application:stop(es_kernel),
    ?assertMatch({failed, {invalid_command_envelope, _}}, es_kernel:dispatch(bad, #{})),
    ?assertEqual({failed, kernel_unavailable}, es_kernel:dispatch(Envelope, #{timeout => 0})).

resolution_expiry() ->
    {Target, Envelope, Count} = command(check),
    Mgr = whereis(es_kernel_mgr_aggregate),
    ok = sys:suspend(Mgr),
    try
        ?assertEqual({failed, interaction_timeout}, es_kernel:dispatch(Envelope)),
        ?assertEqual({failed, interaction_timeout}, es_kernel:dispatch(Envelope, #{timeout => 20}))
    after
        ok = sys:resume(Mgr)
    end,
    _ = sys:get_state(Mgr),
    ?assertEqual({error, not_found}, supervisor:which_child(es_kernel_aggregate_sup, Target)),
    ?assertEqual(0, atomics:get(Count, 1)),
    ?assertEqual(accepted_noop, es_kernel:dispatch(Envelope)).

address_fidelity() ->
    {Target, Envelope, Count} = command(check),
    Old = resolve(Target),
    Pid = worker(Target),
    ?assertError(function_clause, es_kernel_incarnation:retire(Old)),
    ?assertEqual({error, kernel_instance_changed}, gen_server:call(Pid, {retire, make_ref()})),
    ?assertNot(es_kernel_incarnation:retired(Old)),
    ?assertEqual(
        {ok, {failed, interaction_timeout}},
        es_kernel_incarnation:execute(Old, Envelope, es_kernel_deadline:new(0))
    ),
    ok = supervisor:terminate_child(es_kernel_resolution_sup, es_kernel_mgr_aggregate),
    {ok, _} = supervisor:restart_child(es_kernel_resolution_sup, es_kernel_mgr_aggregate),
    Again = resolve(Target),
    OldId = es_kernel_incarnation:id(Old),
    ?assertEqual(OldId, es_kernel_incarnation:id(Again)),
    retire(Pid),
    ?assert(es_kernel_incarnation:retired(Old)),
    ?assert(es_kernel_incarnation:retired(Again)),
    ?assertEqual(retired, es_kernel_incarnation:execute(Old, Envelope, infinity)),
    Next = resolve(Target),
    ?assertNotEqual(OldId, es_kernel_incarnation:id(Next)),
    ?assertNot(es_kernel_incarnation:retired(Next)),
    ?assertEqual(
        {failed, incarnation_mismatch},
        gen_server:call(worker(Target), {execute, OldId, Envelope})
    ),
    ?assertEqual(0, atomics:get(Count, 1)),
    ?assertEqual({ok, accepted_noop}, es_kernel_incarnation:execute(Next, Envelope, infinity)).

retire(Pid) ->
    Ref = monitor(process, Pid),
    ?assertEqual(retired, gen_server:call(Pid, {retire, instance_id()})),
    down(Ref).

down(Ref) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> ?assertEqual(normal, Reason)
    after 2000 -> error(missing_down)
    end.

%% Trace only the actual caller. An observed send, not elapsed time, establishes
%% the order relative to a suspended receiver. Each attempt gets a fresh alias.
with_caller(Envelope, Timeout, Scenario) ->
    Observer = self(),
    Session = trace:session_create(?MODULE, Observer, []),
    {Caller, Ref} = spawn_monitor(fun() ->
        receive
            go -> Observer ! {self(), es_kernel:dispatch(Envelope, #{timeout => Timeout})}
        end
    end),
    try
        1 = trace:process(Session, Caller, true, [send]),
        Caller ! go,
        Scenario(Caller),
        down(Ref)
    after
        trace:session_destroy(Session),
        exit(Caller, kill)
    end.

resolution(Caller, Target) ->
    receive
        {trace, Caller, send, {'$gen_call', _, {resolve, Id, Target, Deadline}}, _} ->
            {Id, Deadline}
    after 1500 -> error(missing_resolution)
    end.

transmission(Caller, Pid, Envelope) ->
    receive
        {trace, Caller, send, {'$gen_call', {Caller, Tag}, {execute, Id, Envelope}}, Pid} ->
            {Id, Tag}
    after 1500 -> error(missing_transmission)
    end.

outcome(Caller) ->
    receive
        {Caller, Result} -> Result
    after 2000 -> error(missing_reply)
    end.

passivation_before_send() ->
    {Target, Envelope, Count} = command(check),
    {ok, Pid} = es_kernel_fixture:worker(Target, #{inactivity_timeout => 300}),
    Inc = resolve(Target),
    Ref = monitor(process, Pid),
    Mgr = whereis(es_kernel_mgr_aggregate),
    ok = sys:suspend(Mgr),
    try
        with_caller(Envelope, 2000, fun(Caller) ->
            Bound = resolution(Caller, Target),
            true = erlang:suspend_process(Caller),
            ok = sys:resume(Mgr),
            _ = sys:get_state(Mgr),
            ?assertMatch({messages, [{_, {ok, Inc}}]}, process_info(Caller, messages)),
            down(Ref),
            ?assert(es_kernel_incarnation:retired(Inc)),
            true = erlang:resume_process(Caller),
            ?assertEqual(Bound, resolution(Caller, Target)),
            ?assertEqual(accepted_noop, outcome(Caller))
        end)
    after
        sys:resume(Mgr)
    end,
    ?assertEqual(1, atomics:get(Count, 1)).

%% The old worker has a retirement request ahead of the execution in its
%% mailbox. Hold the caller until both retirement and termination are visible.
retirement_race(Timeout, Continue) ->
    {Target, Envelope, Count} = command(check),
    Inc = resolve(Target),
    Pid = worker(Target),
    Ref = monitor(process, Pid),
    ok = sys:suspend(Pid),
    Retirement = gen_server:send_request(Pid, {retire, instance_id()}),
    with_caller(Envelope, Timeout, fun(Caller) ->
        Bound = resolution(Caller, Target),
        {Id, Tag} = transmission(Caller, Pid, Envelope),
        ?assertEqual(es_kernel_incarnation:id(Inc), Id),
        true = erlang:suspend_process(Caller),
        ok = sys:resume(Pid),
        ?assertEqual({reply, retired}, gen_server:receive_response(Retirement, 1000)),
        down(Ref),
        ?assert(es_kernel_incarnation:retired(Inc)),
        ?assertEqual(0, atomics:get(Count, 1)),
        Continue(Caller, Bound, Tag, Target, Envelope)
    end),
    atomics:get(Count, 1).

retirement_before_execution() ->
    Decisions = retirement_race(2000, fun(Caller, Bound, Tag, Target, Envelope) ->
        true = erlang:resume_process(Caller),
        ?assertEqual(Bound, resolution(Caller, Target)),
        ?assertEqual(accepted_noop, outcome(Caller)),
        {_, NextTag} = transmission(Caller, worker(Target), Envelope),
        ?assertNotEqual(Tag, NextTag)
    end),
    ?assertEqual(1, Decisions).

renewal_after_shutdown() ->
    Decisions = retirement_race(infinity, fun(Caller, Bound, _, Target, _) ->
        ok = application:stop(es_kernel),
        ok = application:start(es_kernel),
        true = erlang:resume_process(Caller),
        ?assertEqual(Bound, resolution(Caller, Target)),
        ?assertEqual({failed, {resolution_failed, kernel_instance_changed}}, outcome(Caller)),
        ?assertEqual({error, not_found}, supervisor:which_child(es_kernel_aggregate_sup, Target))
    end),
    ?assertEqual(0, Decisions).

renewal_without_budget() ->
    Decisions = retirement_race(200, fun(Caller, {_, Deadline}, _, Target, _) ->
        expire(Deadline),
        true = erlang:resume_process(Caller),
        ?assertEqual({failed, interaction_timeout}, outcome(Caller)),
        ?assertEqual({error, not_found}, supervisor:which_child(es_kernel_aggregate_sup, Target))
    end),
    ?assertEqual(0, Decisions).

expire(Deadline) ->
    Ref = erlang:start_timer(Deadline, self(), expired, [{abs, true}]),
    receive
        {timeout, Ref, expired} -> ok
    after 1000 -> error(deadline_not_reached)
    end.

reply_before_down() ->
    {Target, Envelope, Count} = command(hold),
    Inc = resolve(Target),
    Pid = worker(Target),
    with_caller(Envelope, 200, fun(Caller) ->
        {_, Deadline} = resolution(Caller, Target),
        receive
            {deciding, Pid} -> ok
        after 1000 -> error(no_decision)
        end,
        true = erlang:suspend_process(Caller),
        ?assertNot(es_kernel_incarnation:retired(Inc)),
        Pid ! proceed,
        retire(Pid),
        ?assert(es_kernel_incarnation:retired(Inc)),
        expire(Deadline),
        true = erlang:resume_process(Caller),
        ?assertEqual(accepted_noop, outcome(Caller))
    end),
    ?assertEqual(1, atomics:get(Count, 1)).

normal_exit_without_witness() ->
    {Target, Envelope, Count} = command(check),
    Inc = resolve(Target),
    ok = gen_server:stop(worker(Target)),
    ?assertNot(es_kernel_incarnation:retired(Inc)),
    ?assertEqual(
        {error, {worker_down, noproc}},
        es_kernel_incarnation:execute(Inc, Envelope, infinity)
    ),
    ?assertEqual(0, atomics:get(Count, 1)).

late_reply() ->
    {Target, Envelope, Count} = command(check),
    Inc = resolve(Target),
    Pid = worker(Target),
    ok = sys:suspend(Pid),
    try
        ?assertEqual({unknown, {transmission, timeout}}, es_kernel:dispatch(Envelope))
    after
        ok = sys:resume(Pid)
    end,
    retire(Pid),
    ?assert(es_kernel_incarnation:retired(Inc)),
    ?assertEqual(1, atomics:get(Count, 1)),
    #{data := Data} = Envelope,
    Reject = es_contract_command_envelope:new(Target, Data#{type := reject}),
    ?assertEqual({rejected, declined}, es_kernel:dispatch(Reject)),
    ?assertEqual(2, atomics:get(Count, 1)),
    receive
        {[alias | _], _} -> error(leaked_reply)
    after 0 -> ok
    end.
