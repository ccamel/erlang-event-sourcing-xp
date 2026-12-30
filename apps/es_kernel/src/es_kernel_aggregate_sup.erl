-module(es_kernel_aggregate_sup).
-moduledoc """
Collective execution authority. The supervisor serializes starts by identity
and retains the child ID until it has observed the temporary worker's exit.
Resolver replacement never transfers ownership.
""".

-behaviour(supervisor).

-export([start_link/0, init/1, ensure/4, start_aggregate/3]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec init([]) -> {ok, {supervisor:sup_flags(), [supervisor:child_spec()]}}.
init([]) ->
    {ok, {#{strategy => one_for_one}, []}}.

-doc "Find or start the one supervised worker and wait for successful admission and replay.".
-spec ensure(
    es_kernel_instance:t(),
    es_contract_aggregate:identity(),
    es_kernel_aggregate:options(),
    integer()
) ->
    {ok, es_kernel_incarnation:t()} | {error, es_kernel_mgr_aggregate:resolution_error()}.
ensure(Instance, Identity, Options, Deadline) ->
    maybe
        ok ?= available(Instance, Deadline),
        {ok, Pid} ?= locate(Instance, Identity, Options, Deadline),
        {ok, Incarnation} ?= discover(Pid, Deadline),
        ok ?= available(Instance, Deadline),
        case es_kernel_incarnation:retired(Incarnation) of
            false ->
                {ok, Incarnation};
            true ->
                case await_exit(Incarnation, Deadline) of
                    ok -> ensure(Instance, Identity, Options, Deadline);
                    timeout -> {error, resolution_timeout}
                end
        end
    else
        gone -> ensure(Instance, Identity, Options, Deadline);
        {error, _} = Error -> Error
    end.

available(Instance, Deadline) ->
    maybe
        ok ?= es_kernel_instance:check(Instance),
        false ?= es_kernel_deadline:expired(Deadline),
        ok
    else
        true -> {error, resolution_timeout};
        {error, _} -> {error, kernel_closing}
    end.

await_exit(Incarnation, Deadline) ->
    Ref = es_kernel_incarnation:monitor(Incarnation),
    receive
        {'DOWN', Ref, process, _, _} -> ok
    after es_kernel_deadline:remaining(Deadline) ->
        demonitor(Ref, [flush]),
        timeout
    end.

locate(Instance, Identity, Options, Deadline) ->
    Sup = es_kernel_instance:aggregate_sup(Instance),
    try supervisor:which_child(Sup, Identity) of
        {ok, {Identity, Pid, worker, _}} ->
            {ok, Pid};
        {error, not_found} ->
            start_child(Sup, es_kernel_instance:id(Instance), Identity, Options, Deadline)
    catch
        exit:{Reason, {gen_server, call, _}} -> {error, {discovery_failed, Reason}}
    end.

start_child(Sup, InstanceId, Identity, Options, Deadline) ->
    %% A fast replay failure can predate the caller's first monitor. Give the
    %% new child a one-shot return address before it starts its continuations.
    Notify = alias([reply]),
    Spec = #{
        id => Identity,
        start => {?MODULE, start_aggregate, [InstanceId, Identity, {Options, Notify}]},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [es_kernel_aggregate]
    },
    try supervisor:start_child(Sup, Spec) of
        {ok, Pid} -> await_activation(Pid, Notify, Deadline);
        {error, {already_started, Pid}} -> {ok, Pid};
        {error, {Reason, _Child}} -> activation_error(Reason);
        {error, Reason} -> activation_error(Reason)
    catch
        exit:{Reason, {gen_server, call, _}} -> {error, {activation_failed, Reason}}
    after
        unalias(Notify),
        receive
            {Notify, _, _} -> ok
        after 0 -> ok
        end
    end.

activation_error(kernel_closing) -> {error, kernel_closing};
activation_error(kernel_instance_changed) -> {error, kernel_instance_changed};
activation_error({activation_failed, _} = Reason) -> {error, Reason};
activation_error({rehydration_failed, _} = Reason) -> {error, Reason};
activation_error(Reason) -> {error, {activation_failed, Reason}}.

await_activation(Pid, Notify, Deadline) ->
    Monitor = monitor(process, Pid),
    receive
        {Notify, Pid, Result} ->
            demonitor(Monitor, [flush]),
            case Result of
                ok -> {ok, Pid};
                {error, _} = Error -> Error
            end;
        {'DOWN', Monitor, process, Pid, Reason} ->
            activation_error(Reason)
    after es_kernel_deadline:remaining(Deadline) ->
        demonitor(Monitor, [flush]),
        {error, resolution_timeout}
    end.

discover(Pid, Deadline) ->
    Request = gen_server:send_request(Pid, discover),
    case gen_server:receive_response(Request, {abs, Deadline}) of
        {reply, Incarnation} -> {ok, Incarnation};
        %% An idle exit may win the race with discovery. No command was sent.
        {error, {Reason, Pid}} when Reason =:= noproc; Reason =:= normal -> gone;
        {error, {{activation_failed, _} = Reason, Pid}} -> {error, Reason};
        {error, {{rehydration_failed, _} = Reason, Pid}} -> {error, Reason};
        {error, {Reason, Pid}} -> {error, {discovery_failed, Reason}};
        timeout -> {error, resolution_timeout}
    end.

-doc "Guarded child start. Runs inside the pinned supervisor, never in a relay process.".
-spec start_aggregate(
    es_kernel_instance:id(),
    es_contract_aggregate:identity(),
    es_kernel_aggregate:options() | {es_kernel_aggregate:options(), reference()}
) ->
    gen_server:start_ret().
start_aggregate(InstanceId, Identity, Options) ->
    maybe
        {ok, Instance} ?= es_kernel_instance:current(),
        InstanceId ?= es_kernel_instance:id(Instance),
        true ?= self() =:= es_kernel_instance:aggregate_sup(Instance),
        es_kernel_aggregate:start_link(Instance, Identity, Options)
    else
        {error, kernel_unavailable} -> {error, kernel_closing};
        false -> {error, invalid_parent};
        _ -> {error, kernel_instance_changed}
    end.
