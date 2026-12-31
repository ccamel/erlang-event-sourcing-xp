-module(es_kernel_instance_tests).

-include_lib("eunit/include/eunit.hrl").

-behaviour(es_contract_aggregate).
-behaviour(es_contract_event_store).
-export([init/0, handle_command/2, apply_event/2]).
-export([head/1, command_committed/2, append/3, global_head/0, read_all/2, read_stream/3]).
-export([start_probe/3]).

instance_test_() ->
    {foreach, fun setup/0, fun es_kernel_fixture:stop/1, [
        {"invalid configuration does not replace a retained instance", fun invalid_config/0},
        {"only the guarded native parent may start an owner", fun invalid_parent/0},
        {"closure wins before admission and before binding", fun close_first/0},
        {"admitted replay cannot forward after observed closure", fun admit_first/0},
        {"a late activation remains discoverable, not duplicated", fun late_activation/0},
        {"stale cleanup and stale dispatch cannot target a successor", fun succession/0},
        {"resolver replacement preserves the worker and pinned options", fun replace_resolver/0},
        {"loss of the reserved authority name closes the captured instance", fun name_loss/0},
        {"loss of root during a decision", fun() -> lose(root, decision) end},
        {"loss of root during replay", fun() -> lose(root, replay) end},
        {"loss of aggregate supervisor during a decision", fun() -> lose(authority, decision) end},
        {"loss of aggregate supervisor during replay", fun() -> lose(authority, replay) end},
        {"unadmitted sensitive child blocks a new application", fun ambiguous_child/0}
    ]}.

setup() ->
    ok = es_kernel_registry:register(?MODULE, #{domain => #{runtime => erlang, module => ?MODULE}}),
    es_kernel_fixture:start(es_kernel_store:new(?MODULE), #{
        inactivity_timeout => infinity, dispatch_timeout => 123, recovery_timeout => 500
    }).

current() ->
    {ok, Instance} = es_kernel_instance:current(),
    Instance.

identity(Stage) -> {?MODULE, {self(), Stage, atomics:new(2, [])}}.

command(Identity) ->
    es_contract_command_envelope:new(Identity, es_contract_command:new(check, 1, undefined)).

%% Nonproductive decisions must be exclusive even though append never arbitrates.
head({_, {Owner, Stage, Counters} = Fixture}) ->
    put(fixture, Fixture),
    case atomics:add_get(Counters, 1, 1) of
        1 when Stage =:= replay -> block(Owner, replay);
        _ -> ok
    end,
    {ok, 0}.

global_head() -> {ok, empty}.
read_all(_, _) -> {ok, []}.
read_stream(_, _, _) -> error(unexpected_page).
command_committed(_, _) -> {ok, false}.
append(_, _, _) -> error(unexpected_append).

init() -> 0.
apply_event(_, _) -> error(unexpected_event).
handle_command(#{type := check}, 0) ->
    {Owner, Stage, Counters} = get(fixture),
    case atomics:add_get(Counters, 2, 1) of
        1 when Stage =:= decision -> block(Owner, decision);
        _ -> ok
    end,
    {accepted, []}.

block(Owner, Stage) ->
    Owner ! {Stage, self()},
    receive
        proceed -> ok
    after 3000 -> error(barrier_timeout)
    end.

await(Stage) ->
    receive
        {Stage, Pid} -> Pid
    after 1500 -> error({missing, Stage})
    end.

down(Ref) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> Reason
    after 2000 -> error(missing_down)
    end.

invalid_config() ->
    I = current(),
    ok = application:stop(es_kernel),
    ok = application:set_env(es_kernel, dispatch_timeout, infinity),
    ?assertMatch(
        {error, {{invalid_configuration, {invalid_option, dispatch_timeout, infinity}}, _}},
        application:start(es_kernel)
    ),
    ?assertEqual({ok, I}, es_kernel_instance:lookup()),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)),
    ?assertEqual(undefined, whereis(es_kernel_sup)),
    ?assertEqual({failed, kernel_unavailable}, es_kernel:dispatch(command(identity(none)))).

invalid_parent() ->
    I = current(),
    {_, {_, _, Counters}} = Identity = identity(none),
    ?assertEqual(
        {error, invalid_parent},
        es_kernel_aggregate_sup:start_aggregate(
            es_kernel_instance:id(I), Identity, #{}
        )
    ),
    ?assertEqual(
        {error, kernel_instance_changed},
        es_kernel_aggregate_sup:start_aggregate(
            make_ref(), Identity, #{}
        )
    ),
    %% The worker must refuse independently even when handed the real descriptor.
    Parent = self(),
    {_, Ref} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        {ok, Worker} = es_kernel_aggregate:start_link(I, Identity, #{}),
        receive
            {'EXIT', Worker, Reason} -> Parent ! {activation, Reason}
        end
    end),
    ?assertEqual(normal, down(Ref)),
    ?assertEqual({activation_failed, invalid_parent}, await(activation)),
    ?assertMatch(
        {error, {activation_failed, {invalid_option, snapshot_timeout, 0}}},
        es_kernel_fixture:worker(Identity, #{snapshot_timeout => 0})
    ),
    ?assertEqual(0, atomics:get(Counters, 1)).

%% A candidate may exist before it tests the cell. This probe only observes
%% admission; it never reads a store or executes a command.
start_probe(Owner, Instance, Identity) ->
    {ok,
        spawn_link(fun() ->
            process_flag(trap_exit, true),
            process_flag(sensitive, true),
            true = group_leader(Owner, self()),
            Owner ! {candidate, self()},
            receive
                admit -> Owner ! {admission, es_kernel_instance:admit(Instance, Identity)};
                finish -> ok
            end
        end)}.

probe(I, Identity) ->
    {ok, Pid} = supervisor:start_child(es_kernel_instance:aggregate_sup(I), #{
        id => Identity, restart => temporary, start => {?MODULE, start_probe, [self(), I, Identity]}
    }),
    Pid = await(candidate).

close_first() ->
    I = current(),
    Id = identity(none),
    Candidate = probe(I, Id),
    ?assertEqual({error, instance_open}, es_kernel_instance:retire(I)),
    ok = es_kernel_instance:close(I),
    ok = es_kernel_instance:close(I),
    Candidate ! admit,
    ?assertEqual({error, kernel_closing}, await(admission)),
    ?assertEqual({error, kernel_unavailable}, es_kernel_instance:current()),
    ?assertEqual({ok, I}, es_kernel_instance:lookup()),
    ?assertEqual(
        {error, kernel_closing},
        es_kernel_aggregate_sup:start_aggregate(
            es_kernel_instance:id(I), Id, #{}
        )
    ),
    ?assertEqual(
        {error, kernel_closing},
        es_kernel_mgr_aggregate:resolve(es_kernel_instance:id(I), Id, infinity)
    ),
    ?assertEqual({failed, kernel_unavailable}, es_kernel:dispatch(command(Id))).

admit_first() ->
    I = current(),
    {_, {_, _, Counters}} = Id = identity(replay),
    Req = gen_server:send_request(
        es_kernel_mgr_aggregate, {resolve, es_kernel_instance:id(I), Id, infinity}
    ),
    Worker = await(replay),
    Sup = es_kernel_instance:aggregate_sup(I),
    ?assertEqual({parent, Sup}, process_info(Worker, parent)),
    ?assertMatch({ok, {Id, Worker, worker, _}}, supervisor:which_child(Sup, Id)),
    ok = es_kernel_instance:close(I),
    Worker ! proceed,
    ?assertEqual(
        {reply, {error, kernel_closing}},
        gen_server:receive_response(Req, 1000)
    ),
    ?assertEqual(1, atomics:get(Counters, 1)),
    ?assertEqual(0, atomics:get(Counters, 2)).

late_activation() ->
    I = current(),
    {_, {_, _, Counters}} = Id = identity(replay),
    ?assertEqual(
        {error, resolution_timeout},
        es_kernel_resolution:discover(I, Id, #{}, es_kernel_deadline:new(100))
    ),
    Worker = await(replay),
    Worker ! proceed,
    ?assertEqual(accepted_noop, es_kernel:dispatch(command(Id))),
    ?assertEqual({ok, Worker}, es_kernel_fixture:worker(Id, #{})),
    ?assertEqual(1, atomics:get(Counters, 1)),
    ?assertEqual(1, atomics:get(Counters, 2)).

succession() ->
    Old = current(),
    Root = es_kernel_instance:root(Old),
    ?assertEqual({error, {already_started, Root}}, es_kernel_app:start(normal, [])),
    ?assertEqual(Old, current()),
    ok = application:stop(es_kernel),
    ?assertEqual(retired, es_kernel_instance:lifecycle(Old)),
    ok = application:start(es_kernel),
    New = current(),
    ?assertNotEqual(es_kernel_instance:id(Old), es_kernel_instance:id(New)),
    ?assertEqual(retired, es_kernel_instance:lifecycle(Old)),
    ok = es_kernel_app:stop(#{instance => Old, drain_timeout => 5000}),
    ok = es_kernel_instance:retire(Old),
    ?assertEqual(retired, es_kernel_instance:lifecycle(Old)),
    ?assertEqual(New, current()),
    {_, {_, _, Counters}} = Id = identity(none),
    ?assertEqual(
        {error, kernel_instance_changed},
        es_kernel_mgr_aggregate:resolve(es_kernel_instance:id(Old), Id, infinity)
    ),
    ?assertEqual(0, atomics:get(Counters, 1)),
    ?assertEqual(accepted_noop, es_kernel:dispatch(command(Id))).

replace_resolver() ->
    I = current(),
    {_, {_, _, Counters}} = Id = identity(none),
    accepted_noop = es_kernel:dispatch(command(Id)),
    {ok, Worker} = es_kernel_fixture:worker(Id, #{}),
    ok = application:set_env(es_kernel, event_store, es_store_ets),
    ok = application:set_env(es_kernel, dispatch_timeout, 999),
    ok = application:set_env(es_kernel, inactivity_timeout, 0),
    lists:foreach(
        fun({Sup, Child}) ->
            ok = supervisor:terminate_child(Sup, Child),
            ?assertEqual(
                {failed, {resolution_failed, {resolver_unavailable, noproc}}},
                es_kernel:dispatch(command(Id))
            ),
            {ok, _} = supervisor:restart_child(Sup, Child),
            ?assertEqual(I, current()),
            ?assertEqual(123, es_kernel_instance:dispatch_timeout(I)),
            ?assertEqual(accepted_noop, es_kernel:dispatch(command(Id))),
            ?assertEqual({ok, Worker}, es_kernel_fixture:worker(Id, #{})),
            ?assertEqual(1, atomics:get(Counters, 1)),
            ?assertEqual(accepted_noop, es_kernel:dispatch(command(identity(none))))
        end,
        [
            {es_kernel_resolution_sup, es_kernel_mgr_aggregate},
            {es_kernel_sup, es_kernel_resolution_sup}
        ]
    ),
    ?assertEqual(3, atomics:get(Counters, 2)).

name_loss() ->
    I = current(),
    true = unregister(es_kernel_aggregate_sup),
    true = register(es_kernel_aggregate_sup, self()),
    try
        ?assertEqual({error, kernel_unavailable}, es_kernel_instance:current()),
        ?assertEqual(closed, es_kernel_instance:lifecycle(I))
    after
        unregister(es_kernel_aggregate_sup),
        register(es_kernel_aggregate_sup, es_kernel_instance:aggregate_sup(I))
    end,
    ?assertEqual({error, kernel_unavailable}, es_kernel_instance:current()).

lose(Which, Stage) ->
    I = current(),
    {_, {_, _, Counters}} = Id = identity(Stage),
    Caller = self(),
    {_, Sender} = spawn_monitor(fun() -> Caller ! {outcome, es_kernel:dispatch(command(Id))} end),
    Worker = await(Stage),
    ?assertEqual({trap_exit, false}, process_info(Worker, trap_exit)),
    true = group_leader(self(), Worker),
    Ref = monitor(process, Worker),
    crash(I, Which),
    _ = down(Ref),
    normal = down(Sender),
    case {Stage, await(outcome)} of
        {decision, {unknown, {transmission, {worker_down, _}}}} -> ok;
        {replay, {failed, {resolution_failed, _}}} -> ok
    end,
    ok = application:start(es_kernel),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)),
    ?assertEqual(accepted_noop, es_kernel:dispatch(command(Id))),
    ?assertEqual(2, atomics:get(Counters, 1)).

crash(I, Which) ->
    Root = es_kernel_instance:root(I),
    Sup = es_kernel_instance:aggregate_sup(I),
    RootRef = monitor(process, Root),
    SupRef = monitor(process, Sup),
    MasterRef = monitor(process, application_controller:get_master(es_kernel)),
    exit(
        case Which of
            root -> Root;
            authority -> Sup
        end,
        kill
    ),
    _ = down(RootRef),
    ?assertEqual({error, kernel_unavailable}, es_kernel_instance:current()),
    _ = down(SupRef),
    _ = down(MasterRef),
    ?assertEqual(closed, es_kernel_instance:lifecycle(I)),
    ?assertEqual({ok, I}, es_kernel_instance:lookup()).

ambiguous_child() ->
    I = current(),
    Sup = es_kernel_instance:aggregate_sup(I),
    %% A non-owner with matching parentage must not be killed or adopted. The
    %% probe traps the test supervisor's exit to model an ambiguous survivor.
    Me = self(),
    Candidate = probe(I, identity(none)),
    Ref = monitor(process, Candidate),
    try
        crash(I, authority),
        ?assertEqual({parent, Sup}, process_info(Candidate, parent)),
        ?assertEqual({group_leader, Me}, process_info(Candidate, group_leader)),
        ?assertMatch(
            {error, {{execution_authority_unavailable, workers_still_pending}, _}},
            application:start(es_kernel)
        ),
        ?assertEqual(closed, es_kernel_instance:lifecycle(I)),
        ?assertEqual({ok, I}, es_kernel_instance:lookup()),
        ?assert(is_process_alive(Candidate))
    after
        Candidate ! finish,
        ?assertEqual(normal, down(Ref))
    end,
    ok = application:start(es_kernel),
    ?assertNotEqual(I, current()),
    ?assertEqual(retired, es_kernel_instance:lifecycle(I)).

recovery_evidence_test() ->
    ?assertEqual({error, authority_still_alive}, es_kernel_recovery:await(self(), 10)),
    Scan = fun() ->
        {_, _} = erlang:processes_next(erlang:processes_iterator()),
        exit(interrupted)
    end,
    ?assertEqual(
        {error, inventory_incomplete},
        es_kernel_recovery:inventory(Scan, es_kernel_deadline:new(500))
    ),
    Owner = self(),
    Stalled = fun() -> block(Owner, inspecting) end,
    ?assertEqual(
        {error, inventory_incomplete},
        es_kernel_recovery:inventory(Stalled, es_kernel_deadline:new(100))
    ),
    Helper = await(inspecting),
    ?assert(lists:member(down(monitor(process, Helper)), [killed, noproc])),
    {Gone, Ref} = spawn_monitor(fun() -> ok end),
    normal = down(Ref),
    %% Death between matching the PID and installing its monitor gives noproc.
    GoneScan = fun() -> #{monitor(process, Gone) => Gone} end,
    ?assertEqual(ok, es_kernel_recovery:inventory(GoneScan, es_kernel_deadline:new(500))).
