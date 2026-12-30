-module(es_kernel_aggregate).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([
    start_link/3, start_link/4,
    handle_info/2,
    init/1,
    handle_call/3,
    handle_continue/2,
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

Waits for the outcome, not for post-commit materialization. A lost reply
does not rule out publication. Never retry the decision automatically.
""".
-spec execute(pid(), es_contract_command_envelope:t()) -> es_contract_command_outcome:t().
execute(Pid, Envelope) ->
    case es_contract_command_envelope:validate(Envelope) of
        ok ->
            Request = gen_server:send_request(Pid, Envelope),
            case gen_server:receive_response(Request, infinity) of
                {reply, Outcome} -> Outcome;
                {error, {Reason, _}} -> {unknown, {transmission, Reason}}
            end;
        {error, Reason} ->
            {failed, {invalid_command_envelope, Reason}}
    end.
-doc """
Initializes the aggregate process.

Resolves the domain, rehydrates the aggregate and arms the inactivity timeout.
Options control inactivity timeout, time source, and snapshot interval.
""".
-spec init(
    {AggregateType, AggregateId, StoreContext, Opts}
) -> {ok, state(), timeout()} | {stop, term()} when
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
                State = #state{
                    stream = Stream,
                    domain = Domain,
                    schema = Schema,
                    store = Store,
                    materialization = Materialization,
                    timeout = Timeout,
                    now_fun = maps:get(now_fun, Opts, fun() -> erlang:system_time(millisecond) end),
                    snapshot_interval = maps:get(snapshot_interval, Opts, 0)
                },
                {ok, State, Timeout};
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
                {ok, Current} -> evolve(Domain, Current, State, Sequence);
                {error, Reason} -> {error, {normalization_failed, Sequence, Reason}}
            end;
        Stream ->
            {error, {unexpected_sequence, Revision + 1, Sequence}};
        _ ->
            {error, {unexpected_stream, Stream, Actual}}
    end.

evolve(Domain, Event, State, Sequence) ->
    case es_kernel_domain:apply_event(Domain, Event, State) of
        {ok, Next} -> {cont, #materialization{state = Next, revision = Sequence}};
        {error, Failure} -> {error, {evolution_failed, Sequence, Failure}}
    end.

-type materialize() :: {materialize, [es_contract_event:t()], es_contract_aggregate:revision()}.
-type command_result() ::
    {reply, es_contract_command_outcome:t(), state(), timeout() | {continue, materialize()}}
    | {stop, normal, es_contract_command_outcome:t(), state()}.

-spec handle_call(es_contract_command_envelope:t(), gen_server:from(), state()) -> command_result().
handle_call(#{headers := #{aggregate := Target}}, _, #state{stream = Stream} = State) when
    Target =/= Stream
->
    reply({failed, {aggregate_identity_mismatch, Stream, Target}}, State);
handle_call(
    #{headers := #{id := CommandId} = Headers} = Envelope,
    _From,
    #state{store = Store, stream = Stream, materialization = Current} = State
) ->
    Revision = Current#materialization.revision,
    case es_kernel_store:command_committed(Store, Stream, CommandId) of
        {ok, true} ->
            reply(already_committed, State);
        {ok, false} ->
            case Headers of
                #{expected_revision := Expected} when Expected =/= Revision ->
                    reply({failed, {precondition_failed, Expected, Revision}}, State);
                _ ->
                    decide(Envelope, State)
            end;
        {error, {corrupted_event, _} = Reason} ->
            {stop, normal, {failed, {command_lookup_failed, Reason}}, State};
        {error, Reason} ->
            reply({failed, {command_lookup_failed, Reason}}, State)
    end.

reply(Outcome, State) ->
    {reply, Outcome, State, State#state.timeout}.

%% OTP sends the commit reply before this continuation, and runs it before
%% taking another request. Never install a partially applied batch.
-spec handle_continue(materialize(), state()) ->
    {noreply, state(), timeout()} | {stop, {evolution_failed, pos_integer(), term()}, state()}.
handle_continue(
    {materialize, Events, Revision}, #state{domain = Domain, materialization = M} = State
) ->
    case materialize(Domain, Events, M) of
        {ok, #materialization{revision = Revision} = Next} ->
            Ready = State#state{materialization = Next},
            maybe_save_snapshot(Ready),
            {noreply, Ready, Ready#state.timeout};
        {error, Failure} ->
            {stop, Failure, State}
    end.

materialize(_, [], Current) ->
    {ok, Current};
materialize(Domain, [Event | Rest], #materialization{state = State, revision = Revision}) ->
    maybe
        {cont, Next} ?= evolve(Domain, Event, State, Revision + 1),
        materialize(Domain, Rest, Next)
    end.

-spec handle_cast(term(), state()) -> {noreply, state(), timeout()}.
handle_cast(_Message, State) ->
    {noreply, State, State#state.timeout}.

terminate(_Reason, _State) ->
    ok.

handle_info({journal_down, _, process, _, _}, State) ->
    {stop, normal, State};
handle_info(timeout, #state{stream = Stream, materialization = Current} = State) ->
    logger:info("Passivating aggregate ~p at revision ~p", [
        Stream, Current#materialization.revision
    ]),
    {stop, normal, State};
handle_info(_Info, State) ->
    {noreply, State, State#state.timeout}.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

-spec decide(es_contract_command_envelope:t(), state()) -> command_result().
decide(#{data := Command} = Envelope, #state{domain = Domain, materialization = Current} = State) ->
    DomainState = Current#materialization.state,
    case es_kernel_domain:handle_command(Domain, Command, DomainState) of
        {ok, {accepted, []}} ->
            reply(accepted_noop, State);
        {ok, {accepted, Events}} when is_list(Events) ->
            case validate_emissions(State#state.schema, Events, 1) of
                ok -> publish(Events, Envelope, State);
                {error, Reason} -> reply({failed, Reason}, State)
            end;
        {ok, {rejected, Reason}} ->
            reply({rejected, Reason}, State);
        {error, Failure} ->
            %% A runtime may have lost isolation. Never reuse its prior state.
            {stop, normal, {failed, {execution_failed, Failure}}, State}
    end.

validate_emissions(_, [], _) ->
    ok;
validate_emissions(Schema, [Event | Rest], Index) ->
    case es_kernel_event_schema:validate(Schema, Event) of
        ok -> validate_emissions(Schema, Rest, Index + 1);
        {error, Reason} -> {error, {event_validation_failed, Index, Reason}}
    end.

publish(
    Events,
    #{headers := #{aggregate := StreamId}} = Envelope,
    #state{store = Store, materialization = Current, now_fun = NowFun} = State
) ->
    Revision = Current#materialization.revision,
    RecordedAt = NowFun(),
    {Batch, _} = lists:mapfoldl(
        fun(Event, Seq) ->
            {es_contract_event_envelope:new(Envelope, Seq, RecordedAt, Event), Seq + 1}
        end,
        Revision + 1,
        Events
    ),
    case es_kernel_store:append(Store, StreamId, Revision, Batch) of
        {ok, NewRevision} ->
            {reply, {committed, NewRevision}, State,
                {continue, {materialize, Events, NewRevision}}};
        {error, command_already_committed} ->
            %% The negative lookup and the publication disagree. Discard this view.
            {stop, normal, already_committed, State};
        {error, {outcome_unknown, Reason}} ->
            {stop, normal, {unknown, {append, Reason}}, State};
        {error, {storage_failure, _} = Reason} ->
            reply({failed, Reason}, State);
        {error, Reason} ->
            {stop, normal, {failed, Reason}, State}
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
