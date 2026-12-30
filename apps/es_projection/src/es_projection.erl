-module(es_projection).

-moduledoc """
Projection runtime built on the global event log.

`run_once/3` is an independent fold that returns its projection state and never
reads or writes checkpoints. `start/3` and `start_link/3` run fail-fast,
at-least-once continuous consumers. When the projection application's `pg`
service is running, they wake immediately after successful kernel-store appends;
polling remains the recovery path for missed notifications and direct backend
writes. A continuous consumer requires a checkpoint store configured in its
options or the `es_projection` application environment.

Each run or catch-up scans only through the global head observed at its start.
Later appends are left for the next scan. A failed head lookup returns
`{error, {head_failed, Reason}}` and a failed page read returns
`{error, {read_failed, Reason}}`. Either failure stops a continuous runner.

Both modes filter stored envelopes before resolving their stream's schema.
Selected events are delivered with current `data`, original headers, metadata
and global position. If schema lookup or normalization fails, `run_once/3`
returns `{error, {normalization_failed, StreamId, Sequence, Position, Reason}}`.
Continuous consumers stop with the same reason without checkpointing the event.
""".

-behaviour(gen_server).

-export([
    run_once/3,
    start/3,
    start_link/3,
    lookup/1,
    stop/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(DEFAULT_START_POSITION, 0).
-define(DEFAULT_POLL_INTERVAL, 200).
-define(PROJECTION_PG_SCOPE, es_projection_pg).
-define(PG_RETRY_INTERVAL, 100).

-record(state, {
    store_context :: es_kernel_store:t(),
    projection_module :: module(),
    projection_name :: atom(),
    checkpoint_store :: module(),
    projection_state :: es_contract_projection:projection_state(),
    next_position :: es_contract_event_store:position(),
    last_position :: es_contract_event_store:position() | undefined,
    poll_interval :: pos_integer(),
    pg_monitor = undefined :: reference() | undefined
}).

-opaque state() :: #state{}.
-export_type([options/0, state/0]).

-type checkpoint() :: none | {module(), atom()}.
-type progress() ::
    {es_contract_projection:projection_state(), es_contract_event_store:position() | undefined}.
-type step() :: {cont, progress()} | {error, term()}.
-type fold_result() ::
    {ok, es_contract_projection:projection_state(), es_contract_event_store:position() | undefined}
    | {error, term()}.

-type options() :: #{
    checkpoint_store => module(),
    start_position => es_contract_event_store:position(),
    poll_interval => pos_integer(),
    name => atom() | undefined
}.

-doc """
Fold the global event log from `start_position` and return its projection state.

Each call is independent: it initializes the projection and never loads or
persists a checkpoint.
""".
-spec run_once(StoreContext, ProjectionModule, Options) ->
    {ok, ProjectionState, LastPosition} | {error, Reason}
when
    StoreContext :: es_kernel_store:t(),
    ProjectionModule :: module(),
    Options :: options(),
    ProjectionState :: es_contract_projection:projection_state(),
    LastPosition :: es_contract_event_store:position() | undefined,
    Reason :: term().
run_once(StoreContext, ProjectionModule, Options) ->
    ProjectionState = ProjectionModule:init(),
    StartPosition = maps:get(start_position, Options, ?DEFAULT_START_POSITION),
    fold_events(StoreContext, ProjectionModule, StartPosition, {ProjectionState, undefined}, none).

-doc """
Starts a managed, persistent projection runner.

A managed runner is woken after successful appends through `es_kernel_store`.
A checkpoint store must be configured with `checkpoint_store` in `Options` or
the `es_projection` application environment. Otherwise this returns
`{error, checkpoint_store_not_configured}`.
""".
-spec start(StoreContext, ProjectionModule, Options) -> {ok, pid()} | {error, Reason} when
    StoreContext :: es_kernel_store:t(),
    ProjectionModule :: module(),
    Options :: options(),
    Reason :: term().
start(StoreContext, ProjectionModule, Options) ->
    es_projection_mgr:start_projection(StoreContext, ProjectionModule, Options).

-doc """
Return the pid of a managed projection runner.
""".
-spec lookup(atom()) -> {ok, pid()} | {error, not_found}.
lookup(ProjectionName) ->
    es_projection_mgr:lookup(ProjectionName).

-doc """
Starts a linked, persistent projection runner.

When the projection application's `pg` service is running, the runner is woken
after successful appends through `es_kernel_store`. A checkpoint store must be
configured with `checkpoint_store` in `Options` or the `es_projection`
application environment. Otherwise this returns
`{error, checkpoint_store_not_configured}`.
""".
-spec start_link(StoreContext, ProjectionModule, Options) -> gen_server:start_ret() when
    StoreContext :: es_kernel_store:t(),
    ProjectionModule :: module(),
    Options :: options().
start_link(StoreContext, ProjectionModule, Options) ->
    Args = {StoreContext, ProjectionModule, Options},
    case maps:get(name, Options, undefined) of
        undefined ->
            gen_server:start_link(?MODULE, Args, []);
        Name when is_atom(Name) ->
            gen_server:start_link({local, Name}, ?MODULE, Args, [])
    end.

-doc """
Stop a polling projection runner.

When passed an atom, the managed projection with that name is stopped. Other
server references are stopped directly. If no projection manager is running,
an atom is treated as a locally registered runner name.
""".
-spec stop(gen_server:server_ref()) -> ok | {error, not_found}.
stop(ProjectionName) when is_atom(ProjectionName) ->
    case erlang:whereis(es_projection_mgr) of
        undefined ->
            stop_local_or_not_found(ProjectionName);
        _Pid ->
            case es_projection_mgr:stop_projection(ProjectionName) of
                ok ->
                    ok;
                {error, not_found} ->
                    stop_local_or_not_found(ProjectionName)
            end
    end;
stop(ServerRef) ->
    gen_server:stop(ServerRef).

-spec init({StoreContext, ProjectionModule, Options}) ->
    {ok, state()} | {stop, Reason}
when
    StoreContext :: es_kernel_store:t(),
    ProjectionModule :: module(),
    Options :: options(),
    Reason :: term().
init({StoreContext, ProjectionModule, Options}) ->
    ok = es_kernel_store:monitor_journal(StoreContext),
    case init_runtime(StoreContext, ProjectionModule, Options) of
        {ok, State} ->
            State1 = subscribe_to_appends(State),
            self() ! tick,
            {ok, State1};
        {error, Reason} ->
            {stop, Reason}
    end.

-spec handle_call(term(), {pid(), term()}, state()) -> {reply, {error, unknown_call}, state()}.
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_call}, State}.

-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast(_Request, State) ->
    {noreply, State}.

-spec handle_info(term(), state()) -> {noreply, state()} | {stop, term(), state()}.
handle_info({journal_down, _, process, _, _}, State) ->
    {stop, normal, State};
handle_info(tick, State) ->
    catch_up_and_continue(State, true);
handle_info(events_appended, State) ->
    catch_up_and_continue(State, false);
handle_info(retry_pg_subscription, #state{pg_monitor = undefined} = State) ->
    {noreply, subscribe_to_appends(State)};
handle_info(retry_pg_subscription, State) ->
    {noreply, State};
handle_info(
    {'DOWN', MonitorRef, process, _Pid, _Reason},
    #state{pg_monitor = MonitorRef} = State
) ->
    schedule_pg_retry(),
    {noreply, State#state{pg_monitor = undefined}};
handle_info(_Info, State) ->
    {noreply, State}.

-spec subscribe_to_appends(state()) -> state().
subscribe_to_appends(#state{store_context = StoreContext} = State) ->
    case erlang:whereis(?PROJECTION_PG_SCOPE) of
        undefined ->
            schedule_pg_retry(),
            State;
        Pid ->
            MonitorRef = erlang:monitor(process, Pid),
            try
                pg:join(
                    ?PROJECTION_PG_SCOPE,
                    {es_projection_wakeup, StoreContext},
                    self()
                )
            of
                ok ->
                    State#state{pg_monitor = MonitorRef}
            catch
                _:_ ->
                    _ = erlang:demonitor(MonitorRef, [flush]),
                    schedule_pg_retry(),
                    State
            end
    end.

-spec schedule_pg_retry() -> reference().
schedule_pg_retry() ->
    erlang:send_after(?PG_RETRY_INTERVAL, self(), retry_pg_subscription).

-spec catch_up_and_continue(state(), boolean()) ->
    {noreply, state()} | {stop, term(), state()}.
catch_up_and_continue(State, SchedulePoll) ->
    case catch_up(State) of
        {ok, ProjectionState, LastPosition} ->
            NextPosition = next_position(LastPosition, State#state.next_position),
            _ =
                case SchedulePoll of
                    true ->
                        _ = erlang:send_after(State#state.poll_interval, self(), tick);
                    false ->
                        ok
                end,
            {noreply, State#state{
                projection_state = ProjectionState,
                last_position = LastPosition,
                next_position = NextPosition
            }};
        {error, Reason} ->
            {stop, Reason, State}
    end.
-spec terminate(term(), state()) -> ok.
terminate(_Reason, _State) ->
    ok.

-spec code_change(term(), state(), term()) -> {ok, state()}.
code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

-spec init_runtime(es_kernel_store:t(), module(), options()) ->
    {ok, state()} | {error, term()}.
init_runtime(StoreContext, ProjectionModule, Options) ->
    case configured_checkpoint_store(Options) of
        {ok, CheckpointStore} ->
            StartPosition = maps:get(start_position, Options, ?DEFAULT_START_POSITION),
            PollInterval = maps:get(poll_interval, Options, ?DEFAULT_POLL_INTERVAL),
            ProjectionName = ProjectionModule:name(),
            case ensure_checkpoint_store_started(CheckpointStore) of
                ok ->
                    case load_next_position(CheckpointStore, ProjectionName, StartPosition) of
                        {ok, NextPosition, LastPosition} ->
                            ProjectionState = ProjectionModule:init(),
                            {ok, #state{
                                store_context = StoreContext,
                                projection_module = ProjectionModule,
                                projection_name = ProjectionName,
                                checkpoint_store = CheckpointStore,
                                projection_state = ProjectionState,
                                next_position = NextPosition,
                                last_position = LastPosition,
                                poll_interval = PollInterval
                            }};
                        {error, Reason} ->
                            {error, Reason}
                    end;
                {error, Reason} ->
                    {error, Reason}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

-spec configured_checkpoint_store(options()) -> {ok, module()} | {error, term()}.
configured_checkpoint_store(Options) ->
    case maps:find(checkpoint_store, Options) of
        {ok, CheckpointStore} ->
            validate_checkpoint_store(CheckpointStore);
        error ->
            case application:get_env(es_projection, checkpoint_store) of
                {ok, CheckpointStore} ->
                    validate_checkpoint_store(CheckpointStore);
                undefined ->
                    {error, checkpoint_store_not_configured}
            end
    end.

-spec validate_checkpoint_store(term()) -> {ok, module()} | {error, invalid_checkpoint_store}.
validate_checkpoint_store(CheckpointStore) when is_atom(CheckpointStore) ->
    {ok, CheckpointStore};
validate_checkpoint_store(_) ->
    {error, invalid_checkpoint_store}.

-spec stop_local_or_not_found(atom()) -> ok | {error, not_found}.
stop_local_or_not_found(Name) ->
    case erlang:whereis(Name) of
        undefined ->
            {error, not_found};
        _Pid ->
            gen_server:stop(Name)
    end.

-spec ensure_checkpoint_store_started(module()) -> ok | {error, term()}.
ensure_checkpoint_store_started(CheckpointStore) ->
    case code:ensure_loaded(CheckpointStore) of
        {module, CheckpointStore} ->
            case erlang:function_exported(CheckpointStore, start, 0) of
                true ->
                    CheckpointStore:start();
                false ->
                    ok
            end;
        {error, Reason} ->
            {error, Reason}
    end.

-spec load_next_position(module(), atom(), es_contract_event_store:position()) ->
    {ok, NextPosition, LastPosition} | {error, term()}
when
    NextPosition :: es_contract_event_store:position(),
    LastPosition :: es_contract_event_store:position() | undefined.
load_next_position(CheckpointStore, ProjectionName, StartPosition) ->
    case CheckpointStore:load_checkpoint(ProjectionName) of
        {ok, LastPosition} ->
            {ok, max(StartPosition, LastPosition + 1), LastPosition};
        {error, not_found} ->
            {ok, StartPosition, undefined};
        {error, Reason} ->
            {error, Reason}
    end.

-spec catch_up(state()) -> fold_result().
catch_up(State) ->
    fold_events(
        State#state.store_context,
        State#state.projection_module,
        State#state.next_position,
        {State#state.projection_state, State#state.last_position},
        {State#state.checkpoint_store, State#state.projection_name}
    ).

-spec fold_events(
    es_kernel_store:t(),
    module(),
    es_contract_event_store:position(),
    progress(),
    checkpoint()
) -> fold_result().
fold_events(StoreContext, ProjectionModule, StartPosition, {State, Last} = Acc0, Checkpoint) ->
    case es_kernel_store:global_head(StoreContext) of
        {error, Reason} ->
            {error, {head_failed, Reason}};
        {ok, Head} when Head =:= empty; Head < StartPosition ->
            {ok, State, Last};
        {ok, Head} ->
            Range = es_contract_range:new(StartPosition, Head + 1),
            HasFilter = erlang:function_exported(ProjectionModule, event_filter, 1),
            FoldFun = fun({Position, Envelope}, {ProjectionState, _}) ->
                case not HasFilter orelse ProjectionModule:event_filter(Envelope) of
                    true ->
                        deliver(ProjectionModule, Envelope, Position, ProjectionState, Checkpoint);
                    false ->
                        checkpoint(Position, ProjectionState, Checkpoint)
                end
            end,
            case es_kernel_store:fold_all(StoreContext, Range, FoldFun, Acc0) of
                {ok, {NewState, NewLast}} -> {ok, NewState, NewLast};
                {error, {consumer_failed, Reason}} -> {error, Reason};
                {error, {read_failed, _}} = Error -> Error
            end
    end.

-spec deliver(
    module(),
    es_contract_event_envelope:t(),
    es_contract_event_store:position(),
    es_contract_projection:projection_state(),
    checkpoint()
) -> step().
deliver(ProjectionModule, Envelope, Position, ProjectionState, Checkpoint) ->
    #{headers := #{stream_id := {Type, _} = StreamId, sequence := Sequence}, data := Event} =
        Envelope,
    maybe
        {ok, Schema} ?= es_kernel_registry:event_schema(Type),
        {ok, Current} ?= es_kernel_event_schema:normalize(Schema, Event),
        case ProjectionModule:handle_event(Envelope#{data := Current}, Position, ProjectionState) of
            {ok, NewProjectionState} ->
                checkpoint(Position, NewProjectionState, Checkpoint);
            {error, HandlerReason} ->
                {error, {handle_event_failed, Position, HandlerReason}}
        end
    else
        {error, Reason} ->
            {error, {normalization_failed, StreamId, Sequence, Position, Reason}}
    end.

-spec checkpoint(
    es_contract_event_store:position(),
    es_contract_projection:projection_state(),
    checkpoint()
) -> step().
checkpoint(Position, ProjectionState, none) ->
    {cont, {ProjectionState, Position}};
checkpoint(Position, ProjectionState, {CheckpointStore, ProjectionName}) ->
    case CheckpointStore:store_checkpoint(ProjectionName, Position) of
        ok ->
            {cont, {ProjectionState, Position}};
        {error, Reason} ->
            {error, {checkpoint_failed, Position, Reason}}
    end.

-spec next_position(
    es_contract_event_store:position() | undefined,
    es_contract_event_store:position()
) ->
    es_contract_event_store:position().
next_position(undefined, CurrentNextPosition) ->
    CurrentNextPosition;
next_position(LastPosition, CurrentNextPosition) ->
    max(CurrentNextPosition, LastPosition + 1).
