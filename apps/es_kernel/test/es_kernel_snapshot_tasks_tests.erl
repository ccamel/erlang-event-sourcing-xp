-module(es_kernel_snapshot_tasks_tests).

-include_lib("eunit/include/eunit.hrl").

-behaviour(es_contract_domain).
-behaviour(es_contract_snapshot_store).
-export([init/1, handle_command/3, apply_event/3, snapshot_version/1, load_latest/2, store/1]).

-define(TIMEOUT, 150).

snapshot_test_() ->
    Faults = [
        {atom_to_list(Phase) ++ " " ++ atom_to_list(Fault), fun() -> exercise(Phase, Fault) end}
     || Phase <- [load, load_version, save_version, save], Fault <- [error, crash, hang]
    ],
    [
        {foreach, fun() -> setup(4) end, fun cleanup/1,
            Faults ++
                [
                    fun late_origin/0,
                    fun abandoned_save/0,
                    fun expired_admission/0,
                    fun worker_loss/0,
                    fun shutdown/0,
                    fun no_version/0
                ]},
        {setup, fun() -> setup(1) end, fun cleanup/1, fun saturated/0}
    ].

setup(Limit) ->
    ok = es_kernel_registry:register(?MODULE, #{domain => #{runtime => ?MODULE}}),
    ok = es_store_ets:start(),
    es_kernel_fixture:start(es_kernel_store:new(es_store_ets, ?MODULE), #{
        max_snapshot_tasks => Limit, drain_timeout => 100, inactivity_timeout => infinity
    }).

cleanup(Kernel) ->
    ok = es_kernel_fixture:stop(Kernel),
    ok = es_store_ets:stop().

init(_) -> {ok, 0}.
handle_command(_, #{type := add, payload := N}, _) ->
    {ok, {accepted, [es_contract_event:new(added, 1, N)]}};
handle_command(_, #{type := check, payload := Total}, Total) ->
    {ok, {accepted, []}};
handle_command(_, #{type := check}, _) ->
    {ok, {rejected, wrong_state}}.
apply_event(_, #{payload := N}, Total) -> {ok, Total + N}.

%% A barrier for each optional callback. Only the test process can release it.
snapshot_version(_) -> request(version).
load_latest(Stream, Bound) -> request({load, Stream, Bound}).
store(Snapshot) -> request({save, Snapshot}).

request(Call) ->
    case gen_server:call(?MODULE, Call, infinity) of
        crash -> error({optional_crash, Call});
        Reply -> Reply
    end.

next() ->
    receive
        {'$gen_call', From, Call} -> {Call, From}
    after 1500 -> error(missing_callback)
    end.

stream() ->
    true = register(?MODULE, self()),
    {?MODULE, make_ref()}.

command(Stream, Type, Value) ->
    es_contract_command_envelope:new(Stream, es_contract_command:new(Type, 1, Value)).

seed(Stream) ->
    Command = command(Stream, add, 3),
    Event = es_contract_event_envelope:new(Command, 1, 0, es_contract_event:new(added, 1, 3)),
    {ok, 1} = es_store_ets:append(Stream, 0, [Event]).

start(Stream, Timeout) ->
    Owner = self(),
    spawn_monitor(fun() ->
        Options = #{snapshot_interval => 1, snapshot_timeout => Timeout},
        Owner ! {activated, es_kernel_fixture:worker(Stream, Options)}
    end).

ready({_, Ref}) ->
    normal = down(Ref),
    receive
        {activated, {ok, Worker}} -> Worker;
        {activated, Error} -> error(Error)
    after 0 -> error(no_activation)
    end.

down(Ref) ->
    receive
        {'DOWN', Ref, process, _, Reason} -> Reason
    after 1500 -> error(missing_down)
    end.

check(Stream, Value) ->
    ?assertEqual(accepted_noop, es_kernel:dispatch(command(Stream, check, Value))),
    ?assertEqual({ok, Value div 3}, es_store_ets:head(Stream)).

exercise(Phase, Fault) ->
    Stream = stream(),
    seed(Stream),
    Start = start(Stream, ?TIMEOUT),
    {{load, Stream, 1}, Load} = next(),
    case Phase of
        load ->
            fault(Load, Fault, storage_failure),
            ready(Start);
        load_version ->
            gen_server:reply(Load, {ok, es_contract_snapshot:new(Stream, 1, 1, 0, 999)}),
            {version, Version} = next(),
            fault(Version, Fault, execution_failed),
            ready(Start);
        _ ->
            gen_server:reply(Load, not_found),
            Worker = ready(Start),
            Command = command(Stream, add, 3),
            ?assertEqual({committed, 2}, es_kernel:dispatch(Command)),
            {version, Version} = next(),
            case Phase of
                save_version ->
                    fault(Version, Fault, execution_failed);
                save ->
                    gen_server:reply(Version, {ok, 1}),
                    {{save, #{data := 6, headers := #{revision := 2}}}, Save} = next(),
                    fault(Save, Fault, storage_failure)
            end,
            ?assertEqual(already_committed, es_kernel:dispatch(Command)),
            ?assert(is_process_alive(Worker))
    end,
    case Phase of
        load -> check(Stream, 3);
        load_version -> check(Stream, 3);
        _ -> check(Stream, 6)
    end.

fault({Task, _} = From, Fault, Kind) ->
    Ref = monitor(process, Task),
    case Fault of
        error ->
            gen_server:reply(From, {error, {Kind, unavailable}}),
            ?assertEqual(normal, down(Ref));
        crash ->
            gen_server:reply(From, crash),
            ?assertMatch({{optional_crash, _}, _}, down(Ref));
        hang ->
            ?assertEqual(killed, down(Ref)),
            gen_server:reply(From, late)
    end.

%% Queue a successful load while the worker cannot run. When it resumes,
%% accepting the stale reply would install the sentinel instead of replaying.
late_origin() ->
    Stream = stream(),
    seed(Stream),
    Start = start(Stream, ?TIMEOUT),
    {{load, Stream, 1}, Load} = next(),
    gen_server:reply(Load, {ok, es_contract_snapshot:new(Stream, 1, 1, 0, 999)}),
    {version, {Task, _} = Version} = next(),
    {ok, {_, Worker, _, _}} = supervisor:which_child(es_kernel_aggregate_sup, Stream),
    true = erlang:suspend_process(Worker),
    try
        Ref = monitor(process, Task),
        gen_server:reply(Version, {ok, 1}),
        normal = down(Ref),
        Timer = erlang:start_timer(?TIMEOUT, self(), expired),
        receive
            {timeout, Timer, expired} -> ok
        end
    after
        erlang:resume_process(Worker)
    end,
    Worker = ready(Start),
    check(Stream, 3).

writer(Stream, Timeout) ->
    Start = start(Stream, Timeout),
    {{load, Stream, 0}, Load} = next(),
    gen_server:reply(Load, not_found),
    Worker = ready(Start),
    {committed, 1} = es_kernel:dispatch(command(Stream, add, 3)),
    {version, Version} = next(),
    gen_server:reply(Version, {ok, 1}),
    {{save, Snapshot}, From} = next(),
    {Worker, Snapshot, From}.

abandoned_save() ->
    Stream = stream(),
    {Worker, Old, {Task, _} = Save} = writer(Stream, ?TIMEOUT),
    ?assertEqual(killed, down(monitor(process, Task))),
    check(Stream, 3),
    {committed, 2} = es_kernel:dispatch(command(Stream, add, 3)),
    {version, Version} = next(),
    gen_server:reply(Version, {ok, 1}),
    {{save, New}, Next} = next(),
    gen_server:reply(Next, es_store_ets:store(New)),
    %% The backend can still finish a submitted write after losing its caller.
    gen_server:reply(Save, es_store_ets:store(Old)),
    ?assertEqual({ok, New}, es_store_ets:load_latest(Stream, 2)),
    ?assert(is_process_alive(Worker)),
    check(Stream, 6).

expired_admission() ->
    Stream = stream(),
    Gate = whereis(es_kernel_snapshot_tasks),
    ok = sys:suspend(Gate),
    try
        ready(start(Stream, ?TIMEOUT)),
        check(Stream, 0)
    after
        ok = sys:resume(Gate)
    end,
    _ = sys:get_state(Gate),
    receive
        {'$gen_call', _, _} -> error(late_admission)
    after 0 -> ok
    end.

worker_loss() ->
    Stream = stream(),
    {Worker, _, {Task, _}} = writer(Stream, 60000),
    Ref = monitor(process, Task),
    exit(Worker, kill),
    ?assertEqual(killed, down(Ref)),
    ?assertEqual({ok, 1}, es_store_ets:head(Stream)).

shutdown() ->
    Stream = stream(),
    {_, _, {Task, _}} = writer(Stream, 60000),
    Ref = monitor(process, Task),
    ok = application:stop(es_kernel),
    ?assertEqual(killed, down(Ref)),
    ?assertEqual({ok, 1}, es_store_ets:head(Stream)).

no_version() ->
    true = register(?MODULE, self()),
    Type = snapshot_no_version,
    ok = es_kernel_registry:register(Type, #{
        domain => #{runtime => es_kernel_test_runtime, initial => 0, step => 1}
    }),
    Stream = {Type, make_ref()},
    Worker = ready(start(Stream, 60000)),
    {committed, 1} = es_kernel:dispatch(command(Stream, credit, 3)),
    ok = gen_server:stop(Worker, normal, 1500),
    receive
        {'$gen_call', _, _} -> error(unexpected_snapshot)
    after 0 -> ok
    end.

saturated() ->
    Stream = stream(),
    Start = start(Stream, 60000),
    {{load, Stream, 0}, Load} = next(),
    Other = {?MODULE, make_ref()},
    %% Neither a second load nor a save may wait for the occupied slot.
    ready(start(Other, 60000)),
    ?assertEqual({committed, 1}, es_kernel:dispatch(command(Other, add, 3))),
    check(Other, 3),
    gen_server:reply(Load, not_found),
    ready(Start),
    check(Stream, 0),
    receive
        {'$gen_call', _, _} -> error(unexpected_snapshot)
    after 0 -> ok
    end.
