-module(es_kernel_aggregate).

-include_lib("kernel/include/logger.hrl").

-behaviour(gen_server).

-export([
    start_link/3,
    handle_info/2,
    init/1,
    handle_call/3,
    handle_continue/2,
    handle_cast/2,
    code_change/3,
    terminate/2
]).

-export_type([options/0, rehydration_error/0]).

-type options() :: #{
    inactivity_timeout => timeout(),
    snapshot_interval => non_neg_integer(),
    snapshot_timeout => 1..4294967295,
    now_fun => fun(() -> es_contract_envelope:timestamp())
}.

-record(context, {
    instance :: es_kernel_instance:t(),
    identity :: es_contract_aggregate:identity(),
    domain :: es_contract_domain:descriptor(),
    schema :: es_kernel_event_schema:t(),
    options :: options(),
    incarnation :: es_kernel_incarnation:t()
}).

-type context() :: #context{}.

-record(materialization, {
    state :: es_contract_aggregate:state(),
    revision :: es_contract_aggregate:revision()
}).

-type materialization() :: #materialization{}.

-record(state, {
    context :: context(),
    materialization :: materialization()
}).

-type state() :: #state{}.
-type notify() :: reference() | undefined.
-type activation_failure() ::
    {activation_failed, es_kernel_instance:admission_error()}
    | {rehydration_failed, rehydration_error()}.

-type rehydration_error() ::
    {head_failed, es_contract_event_store:read_error()}
    | {initialization_failed, es_contract_domain:failure()}
    | {read_failed, es_contract_event_store:read_error()}
    | {unexpected_stream, es_contract_stream:id(), es_contract_stream:id()}
    | {unexpected_sequence, es_contract_stream:sequence(), es_contract_stream:sequence()}
    | {normalization_failed, es_contract_stream:sequence(), es_kernel_event_schema:error()}
    | {evolution_failed, es_contract_stream:sequence(), es_contract_domain:failure()}
    | {incomplete_replay, es_contract_aggregate:revision(), es_contract_aggregate:revision()}.

-doc """
Starts a linked worker for one identity. OTP startup acknowledges configuration
and registry resolution only. The guarded supervisor start supplies a reply
alias for the result of admission and replay.
""".
-spec start_link(
    es_kernel_instance:t(), es_contract_aggregate:identity(), options() | {options(), reference()}
) -> gen_server:start_ret().
start_link(Instance, Identity, {Options, Notify}) when is_reference(Notify) ->
    gen_server:start_link(?MODULE, {Instance, Identity, Options, Notify}, []);
start_link(Instance, Identity, Options) ->
    gen_server:start_link(?MODULE, {Instance, Identity, Options, undefined}, []).

-spec init({es_kernel_instance:t(), es_contract_aggregate:identity(), options(), notify()}) ->
    {ok, context(), {continue, {activate, notify()}}} | {stop, term()}.
init({Instance, {Type, _} = Identity, Options, Notify}) ->
    maybe
        {ok, Normalized} ?= es_kernel_config:aggregate_options(Options),
        {ok, Domain} ?= es_kernel_registry:domain(Type),
        {ok, Schema} ?= es_kernel_registry:event_schema(Type),
        Context = #context{
            instance = Instance,
            identity = Identity,
            domain = Domain,
            schema = Schema,
            options = Normalized,
            incarnation = es_kernel_incarnation:new()
        },
        {ok, Context, {continue, {activate, Notify}}}
    else
        {error, Reason} -> {stop, Reason}
    end.

-spec rehydrate(context()) -> {ok, materialization()} | {error, rehydration_error()}.
rehydrate(#context{identity = Stream, domain = Domain, schema = Schema} = Context) ->
    Store = store(Context),
    ok = es_kernel_store:monitor_journal(Store),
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

-spec handle_call
    (discover, gen_server:from(), state()) ->
        {reply, es_kernel_incarnation:t(), state(), timeout()};
    ({retire, es_kernel_instance:id()}, gen_server:from(), state()) ->
        {stop, normal, retired, state()}
        | {reply, {error, kernel_instance_changed}, state(), timeout()};
    (
        {execute, es_kernel_incarnation:id(), es_contract_command_envelope:t()},
        gen_server:from(),
        state()
    ) ->
        command_result().
handle_call(discover, _, #state{context = Context} = State) ->
    reply(Context#context.incarnation, State);
handle_call({retire, InstanceId}, _, #state{context = Context} = State) ->
    case es_kernel_instance:id(Context#context.instance) of
        InstanceId ->
            ok = es_kernel_incarnation:retire(Context#context.incarnation),
            {stop, normal, retired, State};
        _ ->
            reply({error, kernel_instance_changed}, State)
    end;
handle_call({execute, Id, Envelope}, _, #state{context = Context} = State) ->
    case es_kernel_incarnation:id(Context#context.incarnation) of
        Id -> command(Envelope, State);
        _ -> reply({failed, incarnation_mismatch}, State)
    end.

command(
    #{headers := #{aggregate := Target}}, #state{context = #context{identity = Stream}} = State
) when Target =/= Stream ->
    reply({failed, {aggregate_identity_mismatch, Stream, Target}}, State);
command(
    #{headers := #{id := CommandId, aggregate := Stream} = Headers} = Envelope,
    #state{context = #context{identity = Stream} = Context, materialization = Current} = State
) ->
    Revision = Current#materialization.revision,
    case es_kernel_store:command_committed(store(Context), Stream, CommandId) of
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

store(#context{instance = Instance}) ->
    es_kernel_instance:store(Instance).

inactivity_timeout(#state{context = #context{options = #{inactivity_timeout := Timeout}}}) ->
    Timeout.

reply(Outcome, State) ->
    {reply, Outcome, State, inactivity_timeout(State)}.

%% Startup continuations precede every request, including discovery.
%% Carry the reply alias only until admission and replay are complete.
-spec handle_continue
    ({activate | rehydrate, notify()}, context()) ->
        {noreply, context(), {continue, {rehydrate, notify()}}}
        | {noreply, state(), timeout()}
        | {stop, activation_failure(), context()};
    (materialize(), state()) ->
        {noreply, state(), timeout()} | {stop, {evolution_failed, pos_integer(), term()}, state()}.
handle_continue({activate, Notify}, #context{instance = Instance, identity = Identity} = Context) ->
    case es_kernel_instance:admit(Instance, Identity) of
        ok -> {noreply, Context, {continue, {rehydrate, Notify}}};
        {error, Reason} -> stop_activation(Notify, {activation_failed, Reason}, Context)
    end;
handle_continue({rehydrate, Notify}, Context) ->
    case rehydrate(Context) of
        {ok, Materialization} ->
            Ready = #state{context = Context, materialization = Materialization},
            notify(Notify, ok),
            {noreply, Ready, inactivity_timeout(Ready)};
        {error, Reason} ->
            stop_activation(Notify, {rehydration_failed, Reason}, Context)
    end;
%% OTP sends the commit reply before this continuation, and runs it before
%% taking another request. Never install a partially applied batch.
handle_continue(
    {materialize, Events, Revision}, #state{context = Context, materialization = M} = State
) ->
    case materialize(Context#context.domain, Events, M) of
        {ok, #materialization{revision = Revision} = Next} ->
            Ready = State#state{materialization = Next},
            maybe_save_snapshot(Context, Next),
            {noreply, Ready, inactivity_timeout(Ready)};
        {error, Failure} ->
            {stop, Failure, State}
    end.

stop_activation(Notify, Reason, Context) ->
    notify(Notify, {error, Reason}),
    {stop, Reason, Context}.

notify(undefined, _) ->
    ok;
notify(Alias, Result) ->
    Alias ! {Alias, self(), Result},
    ok.

materialize(_, [], Current) ->
    {ok, Current};
materialize(Domain, [Event | Rest], #materialization{state = State, revision = Revision}) ->
    maybe
        {cont, Next} ?= evolve(Domain, Event, State, Revision + 1),
        materialize(Domain, Rest, Next)
    end.

-spec handle_cast(term(), state()) -> {noreply, state(), timeout()}.
handle_cast(_Message, State) ->
    {noreply, State, inactivity_timeout(State)}.

terminate(_Reason, _State) ->
    ok.

handle_info({journal_down, _, process, _, _}, State) ->
    {stop, normal, State};
handle_info(timeout, #state{context = Context, materialization = Current} = State) ->
    logger:info("Passivating aggregate ~p at revision ~p", [
        Context#context.identity, Current#materialization.revision
    ]),
    ok = es_kernel_incarnation:retire(Context#context.incarnation),
    {stop, normal, State};
handle_info(_Info, State) ->
    {noreply, State, inactivity_timeout(State)}.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

-spec decide(es_contract_command_envelope:t(), state()) -> command_result().
decide(#{data := Command} = Envelope, #state{context = Context, materialization = M} = State) ->
    DomainState = M#materialization.state,
    case es_kernel_domain:handle_command(Context#context.domain, Command, DomainState) of
        {ok, {accepted, []}} ->
            reply(accepted_noop, State);
        {ok, {accepted, Events}} when is_list(Events) ->
            case validate_emissions(Context#context.schema, Events, 1) of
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
    #state{context = Context, materialization = Current} = State
) ->
    Revision = Current#materialization.revision,
    RecordedAt = now_ms(Context),
    {Batch, _} = lists:mapfoldl(
        fun(Event, Seq) ->
            {es_contract_event_envelope:new(Envelope, Seq, RecordedAt, Event), Seq + 1}
        end,
        Revision + 1,
        Events
    ),
    case es_kernel_store:append(store(Context), StreamId, Revision, Batch) of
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

now_ms(#context{options = #{now_fun := NowFun}}) ->
    NowFun().

-spec maybe_save_snapshot(context(), materialization()) -> ok.
maybe_save_snapshot(
    #context{options = #{snapshot_interval := Interval}, domain = Domain} = Context,
    #materialization{revision = Sequence} = Current
) when Interval > 0, Sequence rem Interval =:= 0 ->
    case es_kernel_store:has_snapshot_store(store(Context)) of
        true -> save_snapshot(es_kernel_domain:snapshot_version(Domain), Context, Current);
        false -> ok
    end;
maybe_save_snapshot(_, _) ->
    ok.

-spec save_snapshot(Version, context(), materialization()) -> ok when
    Version :: undefined | es_contract_domain:result(es_contract_snapshot:version()).
save_snapshot(undefined, _, _) ->
    ok;
save_snapshot(
    {ok, Version},
    #context{identity = StreamId} = Context,
    #materialization{state = DomainState, revision = Sequence}
) ->
    logger:info("Saving snapshot for ~p at sequence ~p", [StreamId, Sequence]),
    Snapshot = es_contract_snapshot:new(StreamId, Sequence, Version, now_ms(Context), DomainState),
    case es_kernel_store:store_snapshot(store(Context), Snapshot) of
        ok ->
            ok;
        {error, Reason} ->
            logger:warning(
                "Snapshot save failed for ~p at seq ~p: ~p", [StreamId, Sequence, Reason]
            )
    end;
save_snapshot({error, Failure}, #context{identity = Stream}, Current) ->
    logger:warning(
        "No snapshot version for ~p at seq ~p: ~p", [
            Stream, Current#materialization.revision, Failure
        ]
    ).
