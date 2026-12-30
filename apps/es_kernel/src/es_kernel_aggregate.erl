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

-define(INACTIVITY_TIMEOUT, 5000).

-record(materialization, {
    state :: es_contract_aggregate:state(),
    revision :: es_contract_aggregate:revision()
}).

-type materialization() :: #materialization{}.

-record(state, {
    stream :: es_contract_stream:id(),
    domain :: es_contract_domain:descriptor(),
    schema :: es_kernel_event_schema:t(),
    store :: es_kernel_store:t(),
    materialization :: materialization(),
    timeout = ?INACTIVITY_TIMEOUT :: timeout(),
    now_fun :: fun(() -> non_neg_integer()),
    timer_ref = undefined :: reference() | undefined,
    snapshot_interval = 0 :: non_neg_integer()
}).

-type rehydration_error() ::
    {head_failed, es_contract_event_store:read_error()}
    | {initialization_failed, es_contract_domain:failure()}
    | {read_failed, es_contract_event_store:read_error()}
    | {unexpected_stream, es_contract_stream:id(), es_contract_stream:id()}
    | {unexpected_sequence, es_contract_stream:sequence(), es_contract_stream:sequence()}
    | {normalization_failed, es_contract_stream:sequence(), es_kernel_event_schema:error()}
    | {evolution_failed, es_contract_stream:sequence(), es_contract_domain:failure()}
    | {incomplete_replay, es_contract_aggregate:revision(), es_contract_aggregate:revision()}.

-opaque state() :: #state{}.
-export_type([state/0, rehydration_error/0]).

-doc """
Starts an aggregate process for a given aggregate type and aggregate ID.

- AggregateType is the conceptual aggregate type (e.g., bank_account).
- AggId is the aggregate identifier.
- StoreContext selects the event store and optional snapshot store.
- Opts controls inactivity timeout, time source, and snapshot interval.

The aggregate type is resolved to its registered domain implementation in `init/1`.
""".
-spec start_link(AggregateType, AggId, StoreContext, Opts) -> gen_server:start_ret() when
    AggregateType :: es_contract_aggregate:type(),
    AggId :: es_contract_aggregate:id(),
    StoreContext :: es_kernel_store:t(),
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
    StoreContext :: es_kernel_store:t()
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
    StoreContext :: es_kernel_store:t(),
    Opts :: #{
        timeout => timeout(),
        now_fun => fun(() -> non_neg_integer()),
        snapshot_interval => non_neg_integer()
    }.
init({Type, Id, Store, Opts}) ->
    maybe
        {ok, Domain} ?= es_kernel_registry:domain(Type),
        {ok, Schema} = es_kernel_registry:event_schema(Type),
        ok = es_kernel_store:monitor_journal(Store),
        Stream = {Type, Id},
        case rehydrate(Store, Stream, Domain, Schema) of
            {ok, Materialization} ->
                Timeout = maps:get(timeout, Opts, ?INACTIVITY_TIMEOUT),
                {ok, #state{
                    stream = Stream,
                    domain = Domain,
                    schema = Schema,
                    store = Store,
                    materialization = Materialization,
                    timeout = Timeout,
                    timer_ref = install_passivation(Timeout, undefined),
                    now_fun = maps:get(now_fun, Opts, fun() -> erlang:system_time(millisecond) end),
                    snapshot_interval = maps:get(snapshot_interval, Opts, 0)
                }};
            {error, Failure} ->
                {stop, {rehydration_failed, Failure}}
        end
    else
        {error, Reason} -> {stop, Reason}
    end.

-spec rehydrate(
    es_kernel_store:t(),
    es_contract_stream:id(),
    es_contract_domain:descriptor(),
    es_kernel_event_schema:t()
) ->
    {ok, materialization()} | {error, rehydration_error()}.
rehydrate(Store, Stream, Domain, Schema) ->
    maybe
        {ok, Head} ?= replay_head(Store, Stream),
        {ok, Origin} ?= origin(Store, Stream, Head, Domain),
        replay(Store, Stream, Domain, Schema, Origin, Head)
    end.

replay_head(Store, Stream) ->
    case es_kernel_store:head(Store, Stream) of
        {ok, _} = Result -> Result;
        {error, Reason} -> {error, {head_failed, Reason}}
    end.

origin(Store, Stream, Head, Domain) ->
    case es_kernel_store:load_snapshot(Store, Stream, Head) of
        {ok, Snapshot} ->
            restore(Snapshot, Stream, Head, Domain);
        not_found ->
            initial_state(Domain);
        {error, snapshot_store_not_configured} ->
            initial_state(Domain);
        {error, Reason} ->
            logger:warning("Snapshot read failed for ~p: ~p", [Stream, Reason]),
            initial_state(Domain)
    end.

restore(Snapshot, Stream, Head, Domain) ->
    maybe
        ok ?= es_contract_snapshot:validate(Snapshot),
        #{
            headers := #{stream_id := Stream, revision := K, snapshot_version := Version},
            data := State
        } ?= Snapshot,
        true ?= K =< Head,
        {ok, Version} ?= es_kernel_domain:snapshot_version(Domain),
        {ok, #materialization{state = State, revision = K}}
    else
        {error, Reason} ->
            logger:warning("Unusable snapshot for ~p: ~p", [Stream, Reason]),
            initial_state(Domain);
        _ ->
            initial_state(Domain)
    end.

initial_state(Domain) ->
    case es_kernel_domain:init(Domain) of
        {ok, Initial} -> {ok, #materialization{state = Initial, revision = 0}};
        {error, Failure} -> {error, {initialization_failed, Failure}}
    end.

replay(Store, Stream, Domain, Schema, Origin, Head) ->
    Range = es_contract_range:new(Origin#materialization.revision + 1, Head + 1),
    Fold = fun(Envelope, Candidate) ->
        replay_event(Envelope, Stream, Domain, Schema, Candidate)
    end,
    case es_kernel_store:fold(Store, Stream, Range, Fold, Origin) of
        {ok, #materialization{revision = Head}} = Complete -> Complete;
        {ok, #materialization{revision = Applied}} -> {error, {incomplete_replay, Head, Applied}};
        {error, {consumer_failed, Reason}} -> {error, Reason};
        {error, {read_failed, _}} = Error -> Error
    end.

replay_event(
    #{headers := #{stream_id := Actual, sequence := Sequence}, data := Event},
    Stream,
    Domain,
    Schema,
    #materialization{state = State, revision = Revision}
) ->
    case Actual of
        Stream when Sequence =:= Revision + 1 ->
            case es_kernel_event_schema:normalize(Schema, Event) of
                {ok, Current} -> replay_evolve(Domain, Current, State, Sequence);
                {error, Reason} -> {error, {normalization_failed, Sequence, Reason}}
            end;
        Stream ->
            {error, {unexpected_sequence, Revision + 1, Sequence}};
        _ ->
            {error, {unexpected_stream, Stream, Actual}}
    end.

replay_evolve(Domain, Event, State, Sequence) ->
    case es_kernel_domain:apply_event(Domain, Event, State) of
        {ok, Next} -> {cont, #materialization{state = Next, revision = Sequence}};
        {error, Failure} -> {error, {evolution_failed, Sequence, Failure}}
    end.

%% Never continue from stale state after a committed append.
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
handle_info(passivate, #state{stream = Stream, materialization = Current} = State) ->
    logger:info("Passivating aggregate ~p at revision ~p", [
        Stream, Current#materialization.revision
    ]),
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
    {ok | {error, term()}, state()}
    | {stop, {
        runtime_failure | outcome_unknown | rehydration_failed | command_lookup_failed, term()
    }}.

-spec dispatch_command(es_contract_command_envelope:t(), state()) -> command_result().
dispatch_command(Envelope, State) ->
    Timer = install_passivation(State#state.timeout, State#state.timer_ref),
    case process_command(Envelope, State#state{timer_ref = Timer}) of
        {{error, Reason}, _} = Rejected ->
            logger:info("Command failed for aggregate ~p: ~p", [State#state.stream, Reason]),
            Rejected;
        Succeeded ->
            Succeeded
    end.

-spec process_command(es_contract_command_envelope:t(), state()) -> command_result().
process_command(#{headers := #{aggregate := Target}}, #state{stream = Stream} = State) when
    Target =/= Stream
->
    {{error, {aggregate_identity_mismatch, Stream, Target}}, State};
process_command(
    #{headers := #{id := CommandId} = Headers} = Envelope,
    #state{store = Store, stream = Stream, materialization = Current} = State
) ->
    Revision = Current#materialization.revision,
    case es_kernel_store:command_committed(Store, Stream, CommandId) of
        {ok, true} ->
            {ok, State};
        {ok, false} ->
            case Headers of
                #{expected_revision := Expected} when Expected =/= Revision ->
                    {{error, {precondition_failed, Expected, Revision}}, State};
                _ ->
                    decide(Envelope, State)
            end;
        {error, {corrupted_event, _} = Reason} ->
            {stop, {command_lookup_failed, Reason}};
        {error, Reason} ->
            {{error, {command_lookup_failed, Reason}}, State}
    end.

-spec decide(es_contract_command_envelope:t(), state()) -> command_result().
decide(#{data := Command} = Envelope, #state{domain = Domain, materialization = Current} = State) ->
    DomainState = Current#materialization.state,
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
                        materialization = #materialization{
                            state = NewDomainState, revision = NewSequence
                        }
                    },
                    maybe_save_snapshot(NewState),
                    {ok, NewState};
                {error, {outcome_unknown, _} = Uncertain} ->
                    {stop, Uncertain};
                {error, command_already_committed} ->
                    catch_up(ok, State);
                {error, {wrong_expected_revision, Expected, Actual}} ->
                    catch_up({error, {wrong_expected_sequence, Expected, Actual}}, State);
                {error, _} = Error ->
                    {Error, State}
            end;
        {ok, {rejected, Reason}} ->
            {{error, Reason}, State};
        {error, Failure} ->
            %% A runtime may have lost isolation. Never reuse its prior state.
            {stop, {runtime_failure, Failure}}
    end.

%% A competing append invalidates this materialization. Refresh without deciding again.
catch_up(
    Result,
    #state{
        store = Store,
        stream = Stream,
        domain = Domain,
        schema = Schema,
        materialization = Current
    } = State
) ->
    maybe
        {ok, Head} ?= replay_head(Store, Stream),
        {ok, Next} ?= replay(Store, Stream, Domain, Schema, Current, Head),
        {Result, State#state{materialization = Next}}
    else
        {error, Reason} -> {stop, {rehydration_failed, Reason}}
    end.

-spec persist_events([es_contract_event:t()], es_contract_command_envelope:t(), state()) ->
    {ok, es_contract_aggregate:revision()} | {error, term()}.
persist_events(
    Events,
    #{headers := #{aggregate := StreamId}} = Envelope,
    #state{schema = Schema, store = Store, materialization = Current, now_fun = NowFun}
) ->
    Revision = Current#materialization.revision,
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
    #state{
        snapshot_interval = Interval,
        materialization = #materialization{revision = Sequence},
        store = Store,
        domain = Domain
    } = State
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
        materialization = #materialization{state = DomainState, revision = Sequence},
        store = Store,
        stream = StreamId,
        now_fun = NowFun
    }
) ->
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
    {error, Failure}, #state{stream = Stream, materialization = Current}
) ->
    logger:warning(
        "No snapshot version for ~p at seq ~p: ~p", [
            Stream, Current#materialization.revision, Failure
        ]
    ).
