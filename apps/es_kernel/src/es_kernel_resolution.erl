-module(es_kernel_resolution).
-moduledoc """
One temporary lookup attempt. Only this process waits for the aggregate
supervisor, admission or replay. It addresses the original authority and
resolver throughout; it never receives a command or a caller subscription.
""".

-export([start_link/5, discover/4]).

-spec start_link(
    pid(),
    es_kernel_instance:t(),
    es_contract_aggregate:identity(),
    es_kernel_aggregate:options(),
    integer()
) -> {ok, pid()}.
start_link(Resolver, Instance, Identity, Options, Expiry) ->
    %% Return to the supervisor immediately. The resolver's monitor reference
    %% also identifies the attempt, so even an immediate failure is observable.
    Pid = proc_lib:spawn_link(fun() ->
        receive
            {discover, Ref} ->
                Result = discover(Instance, Identity, Options, Expiry),
                Resolver ! {resolved, Identity, Ref, Result}
        after es_kernel_deadline:remaining(Expiry) -> ok
        end
    end),
    {ok, Pid}.

-spec discover(
    es_kernel_instance:t(),
    es_contract_aggregate:identity(),
    es_kernel_aggregate:options(),
    integer()
) ->
    {ok, es_kernel_incarnation:t()} | {error, es_kernel_mgr_aggregate:resolution_error()}.
discover(Instance, Identity, Options, Expiry) ->
    maybe
        ok ?= available(Instance, Expiry),
        {ok, Pid} ?= locate(Instance, Identity, Options, Expiry),
        {ok, Incarnation} ?= request(Pid, Expiry),
        ok ?= available(Instance, Expiry),
        ok ?= ready(Incarnation, Expiry),
        {ok, Incarnation}
    else
        gone -> discover(Instance, Identity, Options, Expiry);
        {error, _} = Error -> Error
    end.

available(Instance, Expiry) ->
    maybe
        ok ?= es_kernel_instance:check(Instance),
        false ?= es_kernel_deadline:expired(Expiry),
        ok
    else
        true -> {error, resolution_timeout};
        {error, _} -> {error, kernel_closing}
    end.

ready(Incarnation, Expiry) ->
    case es_kernel_incarnation:retired(Incarnation) of
        false ->
            ok;
        true ->
            %% Retirement rules out execution, not continued ownership.
            Ref = es_kernel_incarnation:monitor(Incarnation),
            receive
                {'DOWN', Ref, process, _, _} -> gone
            after es_kernel_deadline:remaining(Expiry) ->
                demonitor(Ref, [flush]),
                {error, resolution_timeout}
            end
    end.

locate(Instance, Identity, Options, Expiry) ->
    Sup = es_kernel_instance:aggregate_sup(Instance),
    try supervisor:which_child(Sup, Identity) of
        {ok, {Identity, Pid, worker, _}} ->
            {ok, Pid};
        {error, not_found} ->
            maybe
                ok ?= available(Instance, Expiry),
                Id = es_kernel_instance:id(Instance),
                es_kernel_aggregate_sup:start_child(Sup, Id, Identity, Options, Expiry)
            end
    catch
        exit:{Reason, {gen_server, call, _}} -> {error, {discovery_failed, Reason}}
    end.

request(Pid, Expiry) ->
    Request = gen_server:send_request(Pid, discover),
    case gen_server:receive_response(Request, {abs, Expiry}) of
        {reply, Incarnation} -> {ok, Incarnation};
        %% An idle exit may win the race with discovery. No command was sent.
        {error, {Reason, Pid}} when Reason =:= noproc; Reason =:= normal -> gone;
        {error, {{activation_failed, _} = Reason, Pid}} -> {error, Reason};
        {error, {{rehydration_failed, _} = Reason, Pid}} -> {error, Reason};
        {error, {Reason, Pid}} -> {error, {discovery_failed, Reason}};
        timeout -> {error, resolution_timeout}
    end.
