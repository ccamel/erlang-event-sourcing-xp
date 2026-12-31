-module(es_kernel_app).
-moduledoc """
OTP lifecycle owner. Publish only a fully started tree. Drain before OTP
stops the tree and retain the closed descriptor for recovery if termination
cannot be proved. Store and runtime lifetimes belong to the host.
""".

-behaviour(application).
-export([start/2, prep_stop/1, stop/1]).
-export_type([state/0]).

-type state() :: #{
    instance := es_kernel_instance:t(),
    drain_timeout := pos_integer(),
    drain => es_kernel_shutdown:result(),
    inventory => [pid()]
}.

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
prep_stop(#{instance := Instance, drain_timeout := Timeout} = State) ->
    Deadline = es_kernel_deadline:new(Timeout),
    case es_kernel_shutdown:prepare(Instance, Deadline) of
        {ok, Result, Workers} -> State#{drain => {ok, Result}, inventory => Workers};
        {error, _} = Error -> State#{drain => Error}
    end.

-spec stop(state()) -> ok.
stop(#{instance := Instance} = State) ->
    ok = es_kernel_instance:close(Instance),
    case State of
        #{drain := {ok, _}, inventory := Workers} ->
            case es_kernel_shutdown:terminated(Instance, Workers) of
                true -> ok = es_kernel_instance:retire(Instance);
                false -> ok
            end;
        _ ->
            ok
    end,
    report(State).

report(#{drain := {ok, #{completion := completed, observations := #{unconfirmed := 0}}}}) ->
    ok;
report(#{drain := Result}) ->
    logger:warning("Kernel execution drain: ~p", [Result]);
report(#{}) ->
    ok.
