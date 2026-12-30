-module(es_kernel_mgr_aggregate).
-moduledoc """
Resolve identities within one kernel instance. This process never receives a
command. Its monitored index is derived from the original supervisor's children;
losing the index does not affect workers or established transmissions.
""".

-behaviour(gen_server).
-export([start_link/3, resolve/3, init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([resolution_error/0]).

-type resolution_error() ::
    interaction_timeout
    | resolution_timeout
    | {resolver_unavailable, term()}
    | kernel_instance_changed
    | kernel_closing
    | {activation_failed, term()}
    | {rehydration_failed, es_kernel_aggregate:rehydration_error()}
    | {discovery_failed, term()}.
-type identity() :: es_contract_aggregate:identity().
-record(state, {
    id :: es_kernel_instance:id(),
    authority :: pid(),
    options :: es_kernel_aggregate:options(),
    resolution_timeout :: pos_integer(),
    index = #{} :: #{identity() => {es_kernel_incarnation:t(), reference()}},
    monitors = #{} :: #{reference() => identity()}
}).

-spec start_link(es_kernel_instance:id(), pid(), es_kernel_config:t()) -> gen_server:start_ret().
start_link(Id, Authority, Config) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {Id, Authority, Config}, []).

-spec resolve(es_kernel_instance:id(), es_contract_aggregate:identity(), es_kernel_deadline:t()) ->
    {ok, es_kernel_incarnation:t()} | {error, resolution_error()}.
resolve(InstanceId, Identity, Deadline) ->
    Request = gen_server:send_request(?MODULE, {resolve, InstanceId, Identity, Deadline}),
    Timeout = es_kernel_deadline:response_timeout(Deadline),
    case gen_server:receive_response(Request, Timeout) of
        {reply, Result} -> Result;
        timeout -> {error, interaction_timeout};
        {error, {Reason, _}} -> {error, {resolver_unavailable, Reason}}
    end.

init({Id, Authority, #{aggregate_options := Options, resolution_options := Policy}}) ->
    {ok, #state{
        id = Id,
        authority = Authority,
        options = Options,
        resolution_timeout = maps:get(resolution_timeout, Policy)
    }}.

handle_call({resolve, Id, _, _}, _, #state{id = Bound} = State) when Id =/= Bound ->
    {reply, {error, kernel_instance_changed}, State};
handle_call({resolve, Id, Identity, Deadline}, _, #state{authority = Sup} = State) ->
    maybe
        {ok, Instance} ?= es_kernel_instance:current(),
        Id ?= es_kernel_instance:id(Instance),
        Sup ?= es_kernel_instance:aggregate_sup(Instance),
        false ?= es_kernel_deadline:expired(Deadline),
        lookup(Instance, Identity, State)
    else
        true -> {reply, {error, interaction_timeout}, State};
        _ -> {reply, {error, kernel_closing}, State}
    end.

lookup(Instance, Identity, #state{index = Index, monitors = Monitors} = State) ->
    case Index of
        #{Identity := {Incarnation, Ref}} ->
            case es_kernel_incarnation:retired(Incarnation) of
                false ->
                    {reply, {ok, Incarnation}, State};
                true ->
                    demonitor(Ref, [flush]),
                    discover(Instance, Identity, State#state{
                        index = maps:remove(Identity, Index), monitors = maps:remove(Ref, Monitors)
                    })
            end;
        #{} ->
            discover(Instance, Identity, State)
    end.

discover(Instance, Identity, #state{options = Options, resolution_timeout = Timeout} = State) ->
    Expiry = es_kernel_deadline:new(Timeout),
    case es_kernel_aggregate_sup:ensure(Instance, Identity, Options, Expiry) of
        {ok, Incarnation} = Result ->
            Ref = es_kernel_incarnation:monitor(Incarnation),
            Index = (State#state.index)#{Identity => {Incarnation, Ref}},
            Monitors = (State#state.monitors)#{Ref => Identity},
            {reply, Result, State#state{index = Index, monitors = Monitors}};
        {error, _} = Error ->
            {reply, Error, State}
    end.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({'DOWN', Ref, process, _, _}, #state{index = Index, monitors = Monitors} = State) ->
    case maps:take(Ref, Monitors) of
        {Identity, Rest} ->
            {noreply, State#state{index = maps:remove(Identity, Index), monitors = Rest}};
        error ->
            {noreply, State}
    end;
handle_info(_, State) ->
    {noreply, State}.
