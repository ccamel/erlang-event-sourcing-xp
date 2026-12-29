-module(es_kernel_aggregate).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([
    start_link/3, start_link/4,
    handle_info/2,
    init/1,
    handle_call/3,
    handle_cast/2,
    code_change/3,
    terminate/2,
    execute/2
]).

-define(SEQUENCE_ZERO, 0).
-define(INACTIVITY_TIMEOUT, 5000).

-type aggregate_state() :: es_contract_aggregate:state().

-record(state, {
    aggregate_type :: es_contract_aggregate:type(),
    domain :: es_contract_domain:descriptor(),
    schema :: es_kernel_event_schema:t(),
    store :: es_kernel_store:store_context(),
    aggregate_id :: es_contract_aggregate:id(),
    state :: aggregate_state(),
    sequence = ?SEQUENCE_ZERO :: non_neg_integer(),
    timeout = ?INACTIVITY_TIMEOUT :: timeout(),
    now_fun :: fun(() -> non_neg_integer()),
    timer_ref = undefined :: reference() | undefined,
    snapshot_interval = 0 :: non_neg_integer(),
    command_ids = #{} :: #{es_contract_command_envelope:id() => true}
}).

-opaque state() :: #state{}.
-export_type([state/0]).

-doc """
Starts an aggregate process for a given aggregate type and aggregate ID.

- AggregateType is the conceptual aggregate type (e.g., bank_account).
- AggId is the aggregate identifier.
- StoreContext is the `{EventStore, SnapshotStore}` context.
- Opts controls inactivity timeout, time source, and snapshot interval.

The aggregate type is resolved to its registered domain implementation in `init/1`.
""".
-spec start_link(AggregateType, AggId, StoreContext, Opts) -> gen_server:start_ret() when
    AggregateType :: es_contract_aggregate:type(),
    AggId :: es_contract_aggregate:id(),
    StoreContext :: es_kernel_store:store_context(),
    Opts ::
        #{
            timeout => timeout(),
            now_fun => fun(() -> non_neg_integer()),
            snapshot_interval => non_neg_integer()
        }.
start_link(AggregateType, AggId, StoreContext, Opts) ->
    gen_server:start_link(?MODULE, {AggregateType, AggId, StoreContext, Opts}, []).

-doc """
Starts an aggregate process with default options.
""".
-spec start_link(
    AggregateType :: es_contract_aggregate:type(),
    AggId :: es_contract_aggregate:id(),
    StoreContext :: es_kernel_store:store_context()
) ->
    gen_server:start_ret().
start_link(AggregateType, AggId, StoreContext) ->
    start_link(AggregateType, AggId, StoreContext, #{}).

-doc """
Executes a command on an aggregate process.

Sends a command to a running aggregate and waits for the result. Returns
`ok` if the command was handled successfully, or `{error, Reason}` if
it failed.
An already committed command ID returns `ok` without creating new events.
On an unrelated version conflict, the aggregate reloads committed events and
returns the conflict without retrying the command.

The call waits for the aggregate reply; runtimes must bound external execution.
""".
-spec execute(pid(), es_contract_command_envelope:t()) -> ok | {error, term()}.
execute(Pid, Envelope) ->
    case es_contract_command_envelope:validate(Envelope) of
        ok -> gen_server:call(Pid, Envelope, infinity);
        {error, Reason} -> {error, {invalid_command_envelope, Reason}}
    end.
-doc """
Initializes the aggregate process.

Rehydrates the aggregate state from the store and installs the
passivation timer. Resolves the aggregate type to its domain implementation.
Options control inactivity timeout, time source, and snapshot interval.
""".
-spec init(
    {AggregateType, AggregateId, StoreContext, Opts}
) -> {ok, state()} | {stop, term()} when
    AggregateType :: es_contract_aggregate:type(),
    AggregateId :: es_contract_aggregate:id(),
    StoreContext :: es_kernel_store:store_context(),
    Opts :: #{
        timeout => timeout(),
        now_fun => fun(() -> non_neg_integer()),
        snapshot_interval => non_neg_integer()
    }.
init({Type, Id, Store, Opts}) ->
    maybe
        {ok, Domain} ?= es_kernel_registry:domain(Type),
        {ok, Schema} = es_kernel_registry:event_schema(Type),
        {ok, Initial} ?= initial_state(Domain),
        ok = es_kernel_store:monitor_journal(Store),
        Timeout = maps:get(timeout, Opts, ?INACTIVITY_TIMEOUT),
        State = replay(#state{
            aggregate_type = Type,
            domain = Domain,
            schema = Schema,
            store = Store,
            aggregate_id = Id,
            state = Initial,
            timeout = Timeout,
            now_fun = maps:get(now_fun, Opts, fun() -> erlang:system_time(millisecond) end),
            snapshot_interval = maps:get(snapshot_interval, Opts, 0)
        }),
        logger:info("Rehydrated aggregate ~p at sequence ~p", [{Type, Id}, State#state.sequence]),
        {ok, State#state{timer_ref = install_passivation(Timeout, undefined)}}
    else
        {error, Reason} -> {stop, Reason}
    end.

%% Rehydration replays the whole stream. Reading a snapshot needs a trustworthy
%% revision bound, which the event store does not provide.
-spec initial_state(es_contract_domain:descriptor()) ->
    {ok, aggregate_state()} | {error, {runtime_failure, es_contract_domain:failure()}}.
initial_state(Domain) ->
    case es_kernel_domain:init(Domain) of
        {ok, Initial} -> {ok, Initial};
        {error, Failure} -> {error, {runtime_failure, Failure}}
    end.

%% Apply the events committed after the current sequence.
-spec replay(state()) -> state().
replay(
    #state{
        domain = Domain,
        schema = Schema,
        store = Store,
        aggregate_type = Type,
        aggregate_id = Id,
        state = DomainState,
        sequence = Sequence,
        command_ids = CommandIds
    } = State
) ->
    Fold = fun(#{headers := #{command_id := CommandId}, data := Event}, Seq, {Acc, _, Seen}) ->
        case es_kernel_event_schema:normalize(Schema, Event) of
            {ok, Current} -> {evolve(Domain, Current, Acc), Seq, Seen#{CommandId => true}};
            {error, Cause} -> error({normalization_failed, {Type, Id}, Seq, Cause})
        end
    end,
    case
        es_kernel_store:fold(
            Store,
            {Type, Id},
            Fold,
            {DomainState, Sequence, CommandIds},
            es_contract_range:new(Sequence + 1, infinity)
        )
    of
        {ok, {NewState, NewSequence, NewIds}} ->
            State#state{state = NewState, sequence = NewSequence, command_ids = NewIds};
        {error, Reason} ->
            erlang:error(Reason)
    end.

%% Never install a partial replay or continue from stale state after a committed append.
evolve(Domain, Event, State) ->
    case es_kernel_domain:apply_event(Domain, Event, State) of
        {ok, NewState} -> NewState;
        {error, Failure} -> error({runtime_failure, Failure})
    end.

-doc """
Handles synchronous commands sent to the aggregate.

Processes the command, updates state and sequence if needed, and
returns `ok` or `{error, Reason}` to the caller.
""".
-spec handle_call(es_contract_command_envelope:t(), gen_server:from(), state()) ->
    {reply, ok | {error, term()}, state()} | {stop, normal, {error, term()}, state()}.
handle_call(Envelope, _From, State) ->
    case dispatch_command(Envelope, State) of
        {stop, Reason} -> {stop, normal, {error, Reason}, State};
        {Result, NewState} -> {reply, Result, NewState}
    end.

-doc """
Handles asynchronous commands sent to the aggregate.

Processes the command and updates state and sequence if needed without
replying to the caller.
""".
-spec handle_cast(term(), state()) -> {noreply, state()} | {stop, normal, state()}.
handle_cast(Envelope, State) ->
    case es_contract_command_envelope:validate(Envelope) of
        ok ->
            case dispatch_command(Envelope, State) of
                {stop, _} -> {stop, normal, State};
                {_, NewState} -> {noreply, NewState}
            end;
        {error, _} ->
            {noreply, State}
    end.

terminate(_Reason, _State) ->
    ok.

handle_info({journal_down, _, process, _, _}, State) ->
    {stop, normal, State};
handle_info(
    passivate, #state{aggregate_type = Type, aggregate_id = Id, sequence = Sequence} = State
) ->
    logger:info("Passivating aggregate ~p at sequence ~p", [{Type, Id}, Sequence]),
    {stop, normal, State};
handle_info(_Info, State) ->
    {noreply, State}.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

-doc """
Installs or refreshes the passivation timer for the aggregate.

- Timeout is the inactivity delay before passivation in milliseconds.
- TimerRef is the current timer reference, if any.
""".
-spec install_passivation(Timeout, TimerRef0) -> TimerRef1 when
    Timeout :: non_neg_integer(),
    TimerRef0 :: reference() | undefined,
    TimerRef1 :: reference().
install_passivation(Timeout, TimerRef) ->
    _ =
        case TimerRef of
            undefined ->
                ok;
            _ ->
                erlang:cancel_timer(TimerRef)
        end,
    erlang:send_after(Timeout, self(), passivate).

-type command_result() ::
    {ok | {error, term()}, state()} | {stop, {runtime_failure | outcome_unknown, term()}}.

-spec dispatch_command(es_contract_command_envelope:t(), state()) -> command_result().
dispatch_command(Envelope, State) ->
    Timer = install_passivation(State#state.timeout, State#state.timer_ref),
    case process_command(Envelope, State#state{timer_ref = Timer}) of
        {{error, Reason}, _} = Rejected ->
            StreamId = {State#state.aggregate_type, State#state.aggregate_id},
            logger:info("Command failed for aggregate ~p: ~p", [StreamId, Reason]),
            Rejected;
        Succeeded ->
            Succeeded
    end.

-spec process_command(es_contract_command_envelope:t(), state()) -> command_result().
process_command(
    #{headers := #{aggregate := Target, id := CommandId} = Headers} = Envelope,
    #state{aggregate_type = Type, aggregate_id = Id, command_ids = Ids, sequence = Revision} = State
) ->
    case Headers of
        _ when Target =/= {Type, Id} ->
            {{error, {aggregate_identity_mismatch, {Type, Id}, Target}}, State};
        _ when is_map_key(CommandId, Ids) ->
            {ok, State};
        #{expected_revision := Expected} when Expected =/= Revision ->
            check_rejected_command(
                CommandId, {error, {precondition_failed, Expected, Revision}}, State
            );
        _ ->
            decide(Envelope, CommandId, State)
    end.

-spec decide(es_contract_command_envelope:t(), es_contract_command_envelope:id(), state()) ->
    command_result().
decide(
    #{data := Command} = Envelope,
    CommandId,
    #state{domain = Domain, state = DomainState, command_ids = Seen} = State
) ->
    case es_kernel_domain:handle_command(Domain, Command, DomainState) of
        {ok, {accepted, []}} ->
            {ok, State};
        {ok, {accepted, Events}} when is_list(Events) ->
            case persist_events(Events, Envelope, State) of
                {ok, NewSequence} ->
                    NewDomainState = lists:foldl(
                        fun(Event, Acc) -> evolve(Domain, Event, Acc) end,
                        DomainState,
                        Events
                    ),
                    NewState = State#state{
                        state = NewDomainState,
                        sequence = NewSequence,
                        command_ids = Seen#{CommandId => true}
                    },
                    maybe_save_snapshot(NewState),
                    {ok, NewState};
                {error, {outcome_unknown, _} = Uncertain} ->
                    {stop, Uncertain};
                {error, command_already_committed} ->
                    {ok, replay(State)};
                {error, {Tag, Expected, Actual}} when
                    Tag =:= wrong_expected_sequence; Tag =:= wrong_expected_revision
                ->
                    Refreshed = replay(State),
                    case is_map_key(CommandId, Refreshed#state.command_ids) of
                        true -> {ok, Refreshed};
                        false -> {{error, {wrong_expected_sequence, Expected, Actual}}, Refreshed}
                    end;
                {error, _} = Error ->
                    {Error, State}
            end;
        {ok, {rejected, Reason}} ->
            check_rejected_command(CommandId, {error, Reason}, State);
        {error, Failure} ->
            %% A runtime may have lost isolation. Never reuse its prior state.
            {stop, {runtime_failure, Failure}}
    end.

-spec check_rejected_command(es_contract_command_envelope:id(), {error, term()}, state()) ->
    {ok | {error, term()}, state()}.
check_rejected_command(
    CommandId,
    Rejection,
    #state{store = Store, aggregate_type = Type, aggregate_id = Id, sequence = Sequence} = State
) ->
    %% A stale aggregate can reject a command that another writer already committed.
    Find = fun(#{headers := #{command_id := Seen}}, _, Found) ->
        Found orelse Seen =:= CommandId
    end,
    From = Sequence + 1,
    case
        es_kernel_store:fold(Store, {Type, Id}, Find, false, es_contract_range:new(From, infinity))
    of
        {ok, true} -> {ok, replay(State)};
        {ok, false} -> {Rejection, State};
        {error, _} = Error -> {Error, State}
    end.

-spec persist_events([es_contract_event:t()], es_contract_command_envelope:t(), state()) ->
    {ok, es_contract_aggregate:revision()} | {error, term()}.
persist_events(
    Events,
    #{headers := #{aggregate := StreamId}} = Envelope,
    #state{schema = Schema, store = Store, sequence = Revision, now_fun = NowFun}
) ->
    case validate_emissions(Schema, Events) of
        ok ->
            RecordedAt = NowFun(),
            {Batch, _} = lists:mapfoldl(
                fun(Event, Seq) ->
                    {es_contract_event_envelope:new(Envelope, Seq, RecordedAt, Event), Seq + 1}
                end,
                Revision + 1,
                Events
            ),
            es_kernel_store:append(Store, StreamId, Revision, Batch);
        {error, Reason} ->
            {error, {invalid_emission, Reason}}
    end.

validate_emissions(_, []) ->
    ok;
validate_emissions(Schema, [Event | Rest]) ->
    maybe
        ok ?= es_kernel_event_schema:validate(Schema, Event),
        validate_emissions(Schema, Rest)
    end.

-doc """
Saves a snapshot of the committed state when the sequence reaches a multiple of
the configured interval, a snapshot store is configured and the domain declares
a snapshot version. A failure never affects the committed events.

- State is the current aggregate state record.
""".
-spec maybe_save_snapshot(State) -> ok when State :: state().
maybe_save_snapshot(
    #state{snapshot_interval = Interval, sequence = Sequence, store = Store, domain = Domain} =
        State
) when Interval > 0, Sequence rem Interval =:= 0 ->
    case es_kernel_store:has_snapshot_store(Store) of
        true -> save_snapshot(es_kernel_domain:snapshot_version(Domain), State);
        false -> ok
    end;
maybe_save_snapshot(_) ->
    ok.

-spec save_snapshot(Version, state()) -> ok when
    Version :: undefined | es_contract_domain:result(es_contract_snapshot:version()).
save_snapshot(undefined, _) ->
    ok;
save_snapshot(
    {ok, Version},
    #state{
        sequence = Sequence,
        store = Store,
        aggregate_type = Type,
        aggregate_id = Id,
        state = DomainState,
        now_fun = NowFun
    }
) ->
    StreamId = {Type, Id},
    logger:info("Saving snapshot for ~p at sequence ~p", [StreamId, Sequence]),
    Snapshot = es_contract_snapshot:new(StreamId, Sequence, Version, NowFun(), DomainState),
    case es_kernel_store:store_snapshot(Store, Snapshot) of
        ok ->
            ok;
        {error, Reason} ->
            logger:warning(
                "Snapshot save failed for ~p at seq ~p: ~p", [StreamId, Sequence, Reason]
            )
    end;
save_snapshot(
    {error, Failure}, #state{aggregate_type = Type, aggregate_id = Id, sequence = Sequence}
) ->
    logger:warning(
        "No snapshot version for ~p at seq ~p: ~p", [{Type, Id}, Sequence, Failure]
    ).
