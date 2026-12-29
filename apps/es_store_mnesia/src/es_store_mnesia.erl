-module(es_store_mnesia).
-moduledoc """
The Mnesia-based implementation of the event store.
Stores historical envelopes as native Erlang terms in a `set` (RAM copies
by default). Choose stable terms for data that must survive a restart.
Legacy `ordered_set` journals cannot distinguish numeric stream IDs such as
`1` and `1.0` and must be replaced offline, not reused.
""".

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).

-export([
    start/0,
    stop/0,
    fold/4,
    fold_all/3,
    append/3,
    store/1,
    load_latest/2
]).

-export_type([
    event/0, stream_id/0, sequence/0, timestamp/0, snapshot/0, snapshot_data/0
]).

-type stream_id() :: es_contract_stream:id().
-type sequence() :: es_contract_stream:sequence().
-type timestamp() :: non_neg_integer().
-type event() :: es_contract_event_envelope:t().
-type snapshot() :: es_contract_snapshot:t().
-type snapshot_data() :: es_contract_aggregate:state().

-record(event_record, {
    key :: es_contract_event_envelope:key(),
    stream_id :: stream_id(),
    sequence :: sequence(),
    position :: es_contract_event_store:position(),
    event :: event()
}).

-record(snapshot_record, {
    stream_id :: stream_id(),
    revision :: es_contract_aggregate:revision(),
    snapshot :: snapshot()
}).

%% Default table names; overridable via application environment.
-define(DEFAULT_EVENT_TABLE_NAME, events).
-define(DEFAULT_SNAPSHOT_TABLE_NAME, snapshots).
-define(DEFAULT_POSITION_COUNTER_TABLE_NAME, position_counter).
-define(EVENT_TABLE_NAME_KEY, {?MODULE, event_table_name}).
-define(SNAPSHOT_TABLE_NAME_KEY, {?MODULE, snapshot_table_name}).
-define(POSITION_COUNTER_TABLE_NAME_KEY, {?MODULE, position_counter_table_name}).

-spec start() -> ok.
start() ->
    cache_table_names(),
    EventTable = event_table_name(),
    SnapshotTable = snapshot_table_name(),
    PositionCounterTable = position_counter_table_name(),
    try mnesia:table_info(EventTable, all) of
        Properties ->
            Fields = record_info(fields, event_record),
            case maps:from_list(Properties) of
                #{type := set, record_name := event_record, attributes := Fields} -> ok;
                _ -> error({incompatible_journal, EventTable})
            end
    catch
        exit:{aborted, {no_exists, EventTable, all}} ->
            case
                mnesia:create_table(
                    EventTable,
                    [
                        {attributes, record_info(fields, event_record)},
                        {record_name, event_record},
                        {type, set}
                    ]
                )
            of
                {atomic, ok} ->
                    ok;
                {aborted, Reason} ->
                    erlang:error(Reason)
            end
    end,
    ensure_snapshot_table(SnapshotTable),
    %% Create position counter table if it doesn't exist
    try mnesia:table_info(PositionCounterTable, all) of
        _ ->
            ok
    catch
        exit:{aborted, {no_exists, PositionCounterTable, all}} ->
            case
                mnesia:create_table(
                    PositionCounterTable,
                    [
                        {attributes, [key, value]},
                        {type, set}
                    ]
                )
            of
                {atomic, ok} ->
                    %% Initialize global position counter to 0
                    mnesia:dirty_write(
                        PositionCounterTable, {PositionCounterTable, global_position, 0}
                    ),
                    ok;
                {aborted, CounterReason} ->
                    erlang:error(CounterReason)
            end
    end.

-spec stop() -> ok.
stop() ->
    ok.

-spec append(StreamId, ExpectedSequence, Events) ->
    {ok, NewSequence} | {error, Reason}
when
    StreamId :: stream_id(),
    ExpectedSequence :: es_contract_aggregate:revision(),
    Events :: [event()],
    NewSequence :: es_contract_aggregate:revision(),
    Reason :: term().
append(StreamId, ExpectedSequence, Events) ->
    case es_contract_event_store:validate_append(StreamId, ExpectedSequence, Events) of
        ok ->
            case
                mnesia:transaction(
                    fun() -> persist_events_in_tx(StreamId, ExpectedSequence, Events) end
                )
            of
                {atomic, Result} ->
                    Result;
                {aborted, Reason} ->
                    {error, Reason}
            end;
        {error, _} = Error ->
            Error
    end.

persist_events_in_tx(StreamId, ExpectedSequence, Events) ->
    PositionCounterTable = position_counter_table_name(),
    %% ponytail: global append lock; partition only with a commit-ordered log.
    [{_, global_position, CurrentPosition}] = mnesia:read(
        PositionCounterTable, global_position, write
    ),
    ActualSequence = stream_sequence(StreamId, ExpectedSequence),
    case ExpectedSequence =:= ActualSequence of
        false ->
            {error, {wrong_expected_sequence, ExpectedSequence, ActualSequence}};
        true ->
            persist_at_sequence(PositionCounterTable, CurrentPosition, ExpectedSequence, Events)
    end.

persist_at_sequence(_PositionCounterTable, _CurrentPosition, ExpectedSequence, []) ->
    {ok, ExpectedSequence};
persist_at_sequence(PositionCounterTable, CurrentPosition, ExpectedSequence, Events) ->
    NumEvents = length(Events),
    NewPosition = CurrentPosition + NumEvents,
    ok = mnesia:write(
        PositionCounterTable, {PositionCounterTable, global_position, NewPosition}, write
    ),
    ok = persist_events_with_positions(Events, CurrentPosition),
    {ok, ExpectedSequence + NumEvents}.

%% A contiguous stream ends at N iff N exists (or is zero) and N+1 does not.
%% Probe exact primary keys on the normal path; only conflicts need a scan.
stream_sequence(StreamId, Expected) ->
    case
        (Expected =:= 0 orelse event_exists(StreamId, Expected)) andalso
            not event_exists(StreamId, Expected + 1)
    of
        true ->
            Expected;
        false ->
            Pattern = {event_record, '_', '$1', '$2', '_', '_'},
            Guard = [{'=:=', '$1', {const, StreamId}}],
            Sequences = mnesia:select(event_table_name(), [{Pattern, Guard, ['$2']}]),
            lists:foldl(fun erlang:max/2, 0, Sequences)
    end.

event_exists(StreamId, Sequence) ->
    case mnesia:read(event_table_name(), {StreamId, Sequence}, read) of
        [] ->
            false;
        [Record] ->
            case validate_record(Record) of
                ok -> true;
                {error, Reason} -> mnesia:abort({corrupted_event, Reason})
            end
    end.

persist_events_with_positions([], _Position) ->
    ok;
persist_events_with_positions([Event | Rest], Position) ->
    {StreamId, Seq} = Id = es_contract_event_envelope:key(Event),
    Record = #event_record{
        key = Id,
        stream_id = StreamId,
        sequence = Seq,
        position = Position,
        event = Event
    },
    case mnesia:read(event_table_name(), Id, write) of
        [_] ->
            mnesia:abort(duplicate_event);
        _ ->
            ok = mnesia:write(event_table_name(), Record, write),
            persist_events_with_positions(Rest, Position + 1)
    end.

-spec fold(StreamId, Fun, Acc0, Range) -> {ok, Acc1} | {error, Reason} when
    StreamId :: stream_id(),
    Fun :: fun(
        (
            Event :: event(),
            Sequence :: sequence(),
            AccIn
        ) -> AccOut
    ),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold(StreamId, FoldFun, InitialAcc, Range) when is_function(FoldFun, 3) ->
    Pattern = {event_record, '_', '$1', '$2', '_', '_'},
    Guards = [
        {'=:=', '$1', {const, StreamId}},
        {'>=', '$2', es_contract_range:lower_bound(Range)},
        {'<', '$2', es_contract_range:upper_bound(Range)}
    ],
    fold_selected([{Pattern, Guards, ['$_']}], #event_record.sequence, FoldFun, InitialAcc).

-spec store(snapshot()) -> ok | {error, es_contract_snapshot_store:store_error()}.
store(Snapshot) ->
    case es_contract_snapshot:validate(Snapshot) of
        ok ->
            case mnesia:transaction(fun() -> replace_snapshot(Snapshot) end) of
                {atomic, ok} ->
                    ok;
                {aborted, Reason} ->
                    {error, {storage_failure, Reason}}
            end;
        {error, Reason} ->
            {error, {invalid_snapshot, Reason}}
    end.

replace_snapshot(#{headers := #{stream_id := StreamId, revision := Revision}} = Snapshot) ->
    Table = snapshot_table_name(),
    case mnesia:read(Table, StreamId, write) of
        [#snapshot_record{revision = Latest}] when Latest > Revision ->
            ok;
        _ ->
            Record = #snapshot_record{
                stream_id = StreamId, revision = Revision, snapshot = Snapshot
            },
            mnesia:write(Table, Record, write)
    end.

-spec load_latest(stream_id(), es_contract_aggregate:revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_latest(StreamId, MaxRevision) when is_integer(MaxRevision), MaxRevision >= 0 ->
    Fun = fun() -> mnesia:read(snapshot_table_name(), StreamId, read) end,
    case mnesia:transaction(Fun) of
        {atomic, [#snapshot_record{snapshot = Snapshot}]} ->
            es_contract_snapshot_store:select(StreamId, MaxRevision, Snapshot);
        {atomic, []} ->
            not_found;
        {aborted, Reason} ->
            {error, {storage_failure, Reason}}
    end.

-spec fold_all(Fun, Acc0, Range) -> {ok, Acc1} | {error, Reason} when
    Fun :: fun((Event :: event(), Position :: es_contract_event_store:position(), AccIn) -> AccOut),
    Acc0 :: term(),
    Range :: es_contract_range:range(),
    Acc1 :: term(),
    AccIn :: term(),
    AccOut :: term(),
    Reason :: term().
fold_all(FoldFun, InitialAcc, Range) when is_function(FoldFun, 3) ->
    Pattern = {event_record, '_', '_', '_', '$1', '_'},
    Guards = [
        {'>=', '$1', es_contract_range:lower_bound(Range)},
        {'<', '$1', es_contract_range:upper_bound(Range)}
    ],
    fold_selected([{Pattern, Guards, ['$_']}], #event_record.position, FoldFun, InitialAcc).

fold_selected(MatchSpec, Column, FoldFun, InitialAcc) ->
    Query = fun() -> mnesia:select(event_table_name(), MatchSpec) end,
    case mnesia:transaction(Query) of
        {atomic, Records} ->
            fold_records(lists:keysort(Column, Records), Column, FoldFun, InitialAcc);
        {aborted, Reason} ->
            {error, Reason}
    end.

fold_records([], _Column, _FoldFun, Acc) ->
    {ok, Acc};
fold_records([Record | Rest], Column, FoldFun, Acc) ->
    case validate_record(Record) of
        ok ->
            Next = FoldFun(Record#event_record.event, element(Column, Record), Acc),
            fold_records(Rest, Column, FoldFun, Next);
        {error, Reason} ->
            {error, {corrupted_event, Reason}}
    end.

validate_record(#event_record{
    key = {StreamId, Sequence},
    stream_id = StreamId,
    sequence = Sequence,
    position = Position,
    event = #{headers := #{stream_id := StreamId, sequence := Sequence}} = Event
}) when is_integer(Position), Position >= 0 ->
    es_contract_event_envelope:validate(Event);
validate_record(_) ->
    {error, invalid_event_record}.

%% Snapshots are disposable, so a snapshot table with another layout is recreated.
%% A table holding any other record is never dropped.
ensure_snapshot_table(Table) ->
    Fields = record_info(fields, snapshot_record),
    try mnesia:table_info(Table, record_name) of
        snapshot_record ->
            case mnesia:table_info(Table, attributes) of
                Fields ->
                    ok;
                _ ->
                    {atomic, ok} = mnesia:delete_table(Table),
                    create_snapshot_table(Table)
            end;
        _ ->
            error({incompatible_snapshot_table, Table})
    catch
        exit:{aborted, {no_exists, Table, record_name}} ->
            create_snapshot_table(Table)
    end.

create_snapshot_table(Table) ->
    Options = [
        {attributes, record_info(fields, snapshot_record)},
        {record_name, snapshot_record},
        {type, set}
    ],
    case mnesia:create_table(Table, Options) of
        {atomic, ok} -> ok;
        {aborted, Reason} -> erlang:error(Reason)
    end.

-spec event_table_name() -> atom().
event_table_name() ->
    persistent_term:get(?EVENT_TABLE_NAME_KEY).

-spec snapshot_table_name() -> atom().
snapshot_table_name() ->
    persistent_term:get(?SNAPSHOT_TABLE_NAME_KEY).

-spec position_counter_table_name() -> atom().
position_counter_table_name() ->
    persistent_term:get(?POSITION_COUNTER_TABLE_NAME_KEY).

cache_table_names() ->
    persistent_term:put(
        ?EVENT_TABLE_NAME_KEY,
        application:get_env(es_store_mnesia, event_table_name, ?DEFAULT_EVENT_TABLE_NAME)
    ),
    persistent_term:put(
        ?SNAPSHOT_TABLE_NAME_KEY,
        application:get_env(es_store_mnesia, snapshot_table_name, ?DEFAULT_SNAPSHOT_TABLE_NAME)
    ),
    persistent_term:put(
        ?POSITION_COUNTER_TABLE_NAME_KEY,
        application:get_env(
            es_store_mnesia, position_counter_table_name, ?DEFAULT_POSITION_COUNTER_TABLE_NAME
        )
    ).
