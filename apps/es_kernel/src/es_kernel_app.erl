-module(es_kernel_app).
-moduledoc """
OTP lifecycle owner. Publish only a fully started tree. Keep a closed descriptor
across shutdown so the next serialized start can prove succession even after
an abrupt failure. Store and runtime lifetimes belong to the host.
""".

-behaviour(application).
-export([start/2, prep_stop/1, stop/1]).
-export_type([state/0]).

-type state() :: #{instance := es_kernel_instance:t(), drain_timeout := pos_integer()}.

-spec start(application:start_type(), term()) -> {ok, pid(), state()} | {error, term()}.
start(_Type, _Args) ->
    maybe
        {ok, Config} ?= es_kernel_config:load(),
        ok ?= predecessor(maps:get(recovery_timeout, Config)),
        Id = make_ref(),
        {ok, Root, Sup} ?= es_kernel_sup:start_link(Id, Config),
        Instance = es_kernel_instance:new(Id, Root, Sup, Config),
        State = #{instance => Instance, drain_timeout => maps:get(drain_timeout, Config)},
        case es_kernel_instance:publish(Instance) of
            ok ->
                {ok, Root, State};
            {error, Reason} ->
                ok = gen_server:stop(Root),
                {error, Reason}
        end
    end.

predecessor(Timeout) ->
    case es_kernel_instance:lookup() of
        none ->
            ok;
        {ok, Instance} ->
            case es_kernel_instance:lifecycle(Instance) of
                retired -> ok;
                _ -> recover(Instance, Timeout)
            end
    end.

recover(Instance, Timeout) ->
    Root = es_kernel_instance:root(Instance),
    case is_process_alive(Root) of
        true ->
            {error, {already_started, Root}};
        false ->
            ok = es_kernel_instance:close(Instance),
            Sup = es_kernel_instance:aggregate_sup(Instance),
            case es_kernel_recovery:await(Sup, Timeout) of
                ok -> es_kernel_instance:retire(Instance);
                {error, Reason} -> {error, {execution_authority_unavailable, Reason}}
            end
    end.

-spec prep_stop(state()) -> state().
prep_stop(#{instance := Instance} = State) ->
    ok = es_kernel_instance:close(Instance),
    State.

-spec stop(state()) -> ok.
stop(#{instance := Instance}) ->
    es_kernel_instance:close(Instance).
