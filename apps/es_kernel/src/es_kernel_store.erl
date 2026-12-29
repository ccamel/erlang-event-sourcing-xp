-module(es_kernel_store).
-moduledoc """
Kernel API for event and snapshot storage.

This module provides:
- The `store_context()` type identifying the backend modules
- Storage operations delegated to the backends

A `store_context()` tuple `{EventStore, SnapshotStore}` identifies the backend modules.
Both may be the same module if it implements both event and snapshot storage.
`SnapshotStore` is `undefined` when snapshots are not configured.
""".

-define(PROJECTION_PG_SCOPE, es_projection_pg).

-export([
    monitor_journal/1,
    append/4,
    fold/5,
    fold_all/3,
    fold_all/4,
    retrieve_events/3,
    has_snapshot_store/1,
    store_snapshot/2,
    load_snapshot/3
]).

-export_type([store_context/0]).

-type store_backend() :: module().
-type store_context() :: {store_backend(), store_backend() | undefined}.

-doc """
Tie a materialization to the lifetime of a volatile journal. A persistent
journal has no process lifetime: losing a connection does not invalidate it.
""".
-spec monitor_journal(store_context()) -> ok.
monitor_journal({Module, _}) ->
    case persistent_term:get({es_contract_event_store, Module}, undefined) of
        #{owner := Owner} ->
            _ = erlang:monitor(process, Owner, [{tag, journal_down}]),
            ok;
        undefined ->
            ok
    end.

-doc """
Atomically append a contiguous batch at the expected stream sequence.
`0` means an empty stream; the first event has sequence `1`.
Backend conflicts and committed-command errors are returned unchanged.
""".
-spec append(StoreContext, StreamId, ExpectedSequence, Events) ->
    {ok, NewSequence} | {error, Reason}
when
    StoreContext :: store_context(),
    StreamId :: es_contract_stream:id(),
    ExpectedSequence :: es_contract_aggregate:revision(),
    Events :: [es_contract_event_envelope:t()],
    NewSequence :: es_contract_aggregate:revision(),
    Reason :: term().
append({EventModule, _} = StoreContext, StreamId, ExpectedSequence, Events) ->
    case es_contract_event_store:validate_append(StreamId, ExpectedSequence, Events) of
        ok ->
            case EventModule:append(StreamId, ExpectedSequence, Events) of
                {ok, _} = Result ->
                    case Events of
                        [] -> ok;
                        _ -> notify_projections(StoreContext)
                    end,
                    Result;
                {error, _} = Error ->
                    Error
            end;
        {error, _} = Error ->
            Error
    end.

-spec notify_projections(store_context()) -> ok.
notify_projections(StoreContext) ->
    case erlang:whereis(?PROJECTION_PG_SCOPE) of
        undefined ->
            ok;
        _Pid ->
            Members = pg:get_members(?PROJECTION_PG_SCOPE, {es_projection_wakeup, StoreContext}),
            lists:foreach(fun(Pid) -> Pid ! events_appended end, Members),
            ok
    end.
-doc """
Folds events from the event store into an accumulator using the specified persistence module.

This is the core operation for event replay and state reconstruction. The backend
retrieves events within the specified range and applies the fold function in sequence order.
""".
-spec fold(StoreContext, StreamId, Fun, Acc0, Range) -> {ok, Acc1} | {error, Reason} when
    StoreContext :: store_context(),
    StreamId :: es_contract_stream:id(),
    Fun :: fun(
        (
            Event :: es_contract_event_envelope:t(),
            Sequence :: es_contract_stream:sequence(),
            AccIn
        ) -> AccOut
    ),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold({EventModule, _}, StreamId, Fun, InitialResult, Range) ->
    EventModule:fold(StreamId, Fun, InitialResult, Range).

-doc """
Folds all events across all streams into an accumulator using the specified persistence module.

The backend retrieves events globally, ordered by their assigned positions, and applies the
fold function.
""".
-spec fold_all(StoreContext, Fun, Range) -> {ok, Acc1} | {error, Reason} when
    StoreContext :: store_context(),
    Fun :: fun(
        (
            Event :: es_contract_event_envelope:t(),
            Position :: es_contract_event_store:position(),
            AccIn
        ) -> AccOut
    ),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold_all({EventModule, _}, Fun, Range) ->
    EventModule:fold_all(Fun, #{}, Range).

-spec fold_all(StoreContext, Fun, Acc0, Range) -> {ok, Acc1} | {error, Reason} when
    StoreContext :: store_context(),
    Fun :: fun(
        (
            Event :: es_contract_event_envelope:t(),
            Position :: es_contract_event_store:position(),
            AccIn
        ) -> AccOut
    ),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold_all({EventModule, _}, Fun, InitialResult, Range) ->
    EventModule:fold_all(Fun, InitialResult, Range).

-doc """
Retrieves events for a given stream using the specified store module and range.

This is a convenience wrapper around fold/5 that collects all events into a list.
""".
-spec retrieve_events(StoreContext, StreamId, Range) -> Result when
    StoreContext :: store_context(),
    StreamId :: es_contract_stream:id(),
    Range :: es_contract_range:range(),
    Result :: [es_contract_event_envelope:t()].
retrieve_events(StoreContext, StreamId, Range) ->
    case
        fold(
            StoreContext,
            StreamId,
            fun(Event, _Seq, Acc) -> [Event | Acc] end,
            [],
            Range
        )
    of
        {ok, Events} -> lists:reverse(Events);
        {error, Reason} -> erlang:error(Reason)
    end.

-doc "Whether a snapshot backend is configured.".
-spec has_snapshot_store(store_context()) -> boolean().
has_snapshot_store({_, SnapshotModule}) ->
    SnapshotModule =/= undefined.

-doc """
Store a snapshot with the snapshot backend of `StoreContext`.

A failure only means the snapshot was not persisted: events remain the source
of truth.
""".
-spec store_snapshot(store_context(), es_contract_snapshot:t()) ->
    ok
    | {error, snapshot_store_not_configured | es_contract_snapshot_store:store_error()}.
store_snapshot({_, undefined}, _) ->
    {error, snapshot_store_not_configured};
store_snapshot({_, SnapshotModule}, Snapshot) ->
    SnapshotModule:store(Snapshot).

-doc "Load the latest retained snapshot of a stream at or below `MaxRevision`.".
-spec load_snapshot(
    store_context(), es_contract_stream:id(), es_contract_aggregate:revision()
) ->
    {ok, es_contract_snapshot:t()}
    | not_found
    | {error, snapshot_store_not_configured | es_contract_snapshot_store:read_error()}.
load_snapshot({_, undefined}, _, _) ->
    {error, snapshot_store_not_configured};
load_snapshot({_, SnapshotModule}, StreamId, MaxRevision) ->
    SnapshotModule:load_latest(StreamId, MaxRevision).
