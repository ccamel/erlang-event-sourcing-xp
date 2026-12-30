-module(es_kernel_mgr_aggregate).
-moduledoc """
Relay commands within one kernel instance. The local PID index is a cache:
on a miss the original supervisor may already own a worker for that identity.
""".

-behaviour(gen_server).
-export([start_link/3, dispatch/2, init/1, handle_call/3, handle_cast/2, handle_info/2]).

-record(state, {
    id :: es_kernel_instance:id(),
    authority :: pid(),
    options :: es_kernel_aggregate:options(),
    resolution_timeout :: pos_integer(),
    pids = #{} :: #{es_contract_aggregate:identity() => {pid(), reference()}},
    requests :: gen_server:request_id_collection()
}).

-spec start_link(es_kernel_instance:id(), pid(), es_kernel_config:t()) -> gen_server:start_ret().
start_link(Id, Authority, Config) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {Id, Authority, Config}, []).

-spec dispatch(es_kernel_instance:t(), es_contract_command_envelope:t()) ->
    es_contract_command_outcome:t().
dispatch(Instance, Envelope) ->
    case whereis(?MODULE) of
        undefined ->
            {failed, {resolution_failed, {resolver_unavailable, noproc}}};
        Manager ->
            Request = gen_server:send_request(Manager, {dispatch, Instance, Envelope}),
            case gen_server:receive_response(Request, infinity) of
                {reply, Outcome} -> Outcome;
                %% The relay may already have sent the command.
                {error, {Reason, _}} -> {unknown, {transmission, Reason}}
            end
    end.

init({Id, Authority, #{aggregate_options := Options, resolution_options := Policy}}) ->
    {ok, #state{
        id = Id,
        authority = Authority,
        options = Options,
        resolution_timeout = maps:get(resolution_timeout, Policy),
        requests = gen_server:reqids_new()
    }}.

handle_call({dispatch, Instance, #{headers := #{aggregate := Target}} = Envelope}, From, State) ->
    maybe
        ok ?= bound(Instance, State),
        {ok, Pid, Next} ?= resolve(Instance, Target, State),
        forward(Instance, Target, Pid, Envelope, From, Next)
    else
        {error, Reason} -> {reply, {failed, {resolution_failed, Reason}}, State}
    end.

bound(Instance, #state{id = Id, authority = Authority}) ->
    case
        es_kernel_instance:id(Instance) =:= Id andalso
            es_kernel_instance:aggregate_sup(Instance) =:= Authority
    of
        true -> open(Instance);
        false -> {error, kernel_instance_changed}
    end.

open(Instance) ->
    case es_kernel_instance:check(Instance) of
        ok -> ok;
        {error, _} -> {error, kernel_closing}
    end.

resolve(Instance, Target, #state{pids = Pids, options = Options} = State) ->
    case Pids of
        #{Target := {Pid, _}} ->
            {ok, Pid, State};
        #{} ->
            maybe
                Deadline = es_kernel_deadline:new(State#state.resolution_timeout),
                {ok, Pid} ?= es_kernel_aggregate_sup:ensure(Instance, Target, Options, Deadline),
                Monitor = monitor(process, Pid, [{tag, {aggregate_down, Target}}]),
                {ok, Pid, State#state{pids = Pids#{Target => {Pid, Monitor}}}}
            end
    end.

forward(Instance, Target, Pid, Envelope, From, #state{requests = Requests} = State) ->
    %% Replay can take arbitrarily long. Do not forward on observed closure.
    case open(Instance) of
        ok ->
            Pending = gen_server:send_request(Pid, Envelope, {From, Target}, Requests),
            {noreply, State#state{requests = Pending}};
        {error, Reason} ->
            {reply, {failed, {resolution_failed, Reason}}, State}
    end.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info({{aggregate_down, Target}, Ref, process, Pid, _Reason}, #state{pids = Pids} = State) ->
    case Pids of
        #{Target := {Pid, Ref}} -> {noreply, State#state{pids = maps:remove(Target, Pids)}};
        #{} -> {noreply, State}
    end;
handle_info(Info, #state{requests = Requests} = State) ->
    case gen_server:check_response(Info, Requests, true) of
        {{reply, Result}, {From, _}, Pending} ->
            gen_server:reply(From, Result),
            {noreply, State#state{requests = Pending}};
        {{error, {Reason, Pid}}, {From, Target}, Pending} ->
            gen_server:reply(From, {unknown, {transmission, Reason}}),
            {noreply, evict(Target, Pid, State#state{requests = Pending})};
        _ ->
            {noreply, State}
    end.

evict(Target, Pid, #state{pids = Pids} = State) ->
    case Pids of
        #{Target := {Pid, Ref}} ->
            demonitor(Ref, [flush]),
            State#state{pids = maps:remove(Target, Pids)};
        #{} ->
            State
    end.
