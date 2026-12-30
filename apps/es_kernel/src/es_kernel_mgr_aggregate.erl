-module(es_kernel_mgr_aggregate).
-moduledoc """
Singleton aggregate manager for the event sourcing kernel.

This module implements a `gen_server` that manages all event-sourced
aggregates. It routes envelopes by `headers.aggregate` and tracks one
aggregate process per identity.

The manager is registered as a singleton and started by the application
supervisor.
""".

-behaviour(gen_server).

-export([
    init/1,
    handle_cast/2,
    handle_call/3,
    handle_info/2,
    terminate/2,
    start_link/2,
    stop/1,
    dispatch/2
]).

-record(state, {
    store :: es_kernel_store:t(),
    opts ::
        #{
            timeout => timeout(),
            now_fun => fun(() -> non_neg_integer()),
            snapshot_interval => non_neg_integer()
        },
    pids :: #{es_contract_aggregate:identity() => pid()},
    requests :: gen_server:request_id_collection()
}).

-opaque state() :: #state{}.
-export_type([state/0]).

-doc """
Start the singleton aggregate manager.

- StoreContext is built with `es_kernel_store:new/1` or `es_kernel_store:new/2`.
- Opts configures the aggregate processes:
  - `timeout`: Inactivity delay before passivation, in milliseconds (default: `5000`).
  - `now_fun`: Timestamp function (default: `erlang:system_time(millisecond)`).

Returns `{ok, Pid}` on success, or an error tuple if startup fails.
The manager is registered with name `es_kernel_mgr_aggregate`.
""".
-spec start_link(StoreContext, Opts) -> gen_server:start_ret() when
    StoreContext :: es_kernel_store:t(),
    Opts ::
        #{
            timeout => timeout(),
            now_fun => fun(() -> non_neg_integer()),
            snapshot_interval => non_neg_integer()
        }.
start_link(StoreContext, Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {StoreContext, Opts}, []).

-doc """
Stops the aggregate manager.

- ServerRef is a reference to the gen_server (pid or registered name).
""".
-spec stop(ServerRef) -> ok when ServerRef :: gen_server:server_ref().
stop(ServerRef) ->
    gen_server:stop(ServerRef).

-doc """
Dispatches a command to the appropriate aggregate instance.

- ServerRef is the pid or registered name of the manager process.
- Envelope carries the target identity and versioned command.

Relays the worker's outcome unchanged. Losing a reply after transmission
does not establish whether the worker published the command.
""".
-spec dispatch(gen_server:server_ref(), es_contract_command_envelope:t()) ->
    es_contract_command_outcome:t().
dispatch(ServerRef, Envelope) ->
    case es_contract_command_envelope:validate(Envelope) of
        ok -> request(ServerRef, Envelope);
        {error, Reason} -> {failed, {invalid_command_envelope, Reason}}
    end.

request(Name, Envelope) when is_atom(Name) ->
    case whereis(Name) of
        undefined -> {failed, kernel_unavailable};
        Pid -> request(Pid, Envelope)
    end;
request(ServerRef, Envelope) ->
    Request = gen_server:send_request(ServerRef, Envelope),
    case gen_server:receive_response(Request, infinity) of
        {reply, Outcome} -> Outcome;
        {error, {Reason, _}} -> {unknown, {transmission, Reason}}
    end.

-doc """
Initializes the aggregate manager state from the store context and options.
""".
-spec init({StoreContext, Opts}) -> {ok, State} when
    StoreContext :: es_kernel_store:t(),
    Opts ::
        #{
            timeout => timeout(),
            now_fun => fun(() -> non_neg_integer()),
            snapshot_interval => non_neg_integer()
        },
    State :: state().
init({StoreContext, Opts}) ->
    {ok, #state{
        store = StoreContext,
        opts = Opts,
        pids = #{},
        requests = gen_server:reqids_new()
    }}.

-spec handle_call(es_contract_command_envelope:t(), gen_server:from(), state()) ->
    {noreply, state()} | {reply, {failed, {resolution_failed, term()}}, state()}.
handle_call(#{headers := #{aggregate := Target}} = Envelope, From, State) ->
    case ensure_aggregate(Target, State) of
        {ok, Pid, #state{requests = Requests} = NewState} ->
            Pending = gen_server:send_request(Pid, Envelope, {From, Target}, Requests),
            {noreply, NewState#state{requests = Pending}};
        {error, Reason} ->
            {reply, {failed, {resolution_failed, Reason}}, State}
    end.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Msg, State) ->
    {noreply, State}.

-spec terminate(Reason, State) -> ok when
    Reason :: term(),
    State :: state().
terminate(_Reason, _State) ->
    ok.

-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({{aggregate_down, Target}, _Ref, process, Pid, _Reason}, State) ->
    {noreply, evict(Target, Pid, State)};
handle_info(Info, #state{requests = Requests} = State) ->
    case gen_server:check_response(Info, Requests, true) of
        {{reply, Result}, {From, _}, Pending} ->
            gen_server:reply(From, Result),
            {noreply, State#state{requests = Pending}};
        {{error, {Reason, Pid}}, {From, Target}, Pending} ->
            NewState = evict(Target, Pid, State#state{requests = Pending}),
            gen_server:reply(From, {unknown, {transmission, Reason}}),
            {noreply, NewState};
        _ ->
            {noreply, State}
    end.

-spec ensure_aggregate(es_contract_aggregate:identity(), state()) ->
    {ok, pid(), state()} | {error, term()}.
ensure_aggregate(
    {AggregateType, AggId} = Target,
    #state{store = StoreContext, pids = Pids, opts = Opts} = State
) ->
    case Pids of
        #{Target := Pid} ->
            {ok, Pid, State};
        #{} ->
            case
                es_kernel_aggregate_sup:start_aggregate(AggregateType, AggId, StoreContext, Opts)
            of
                {ok, Pid} ->
                    erlang:monitor(process, Pid, [{tag, {aggregate_down, Target}}]),
                    {ok, Pid, State#state{pids = Pids#{Target => Pid}}};
                {error, Reason} ->
                    {error, Reason}
            end
    end.

-spec evict(es_contract_aggregate:identity(), pid(), state()) -> state().
evict(Target, Pid, #state{pids = Pids} = State) ->
    case Pids of
        #{Target := Pid} -> State#state{pids = maps:remove(Target, Pids)};
        #{} -> State
    end.
