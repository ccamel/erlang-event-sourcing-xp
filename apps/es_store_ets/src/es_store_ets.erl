-module(es_store_ets).
-moduledoc """
The ETS-based implementation of the event store.
Stores historical envelopes as native Erlang terms in a volatile `set`.
Exact key equality distinguishes stream IDs such as `1` and `1.0`.
An existing `ordered_set` journal is incompatible; stop the host and use
fresh tables rather than reusing a legacy journal.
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

-define(DEFAULT_EVENT_TABLE_NAME, events).
-define(DEFAULT_SNAPSHOT_TABLE_NAME, snapshots).
-define(DEFAULT_POSITION_COUNTER_TABLE_NAME, position_counter).
-define(DEFAULT_STREAM_SEQUENCE_TABLE_NAME, stream_sequences).

-spec start() -> ok.
start() ->
    EventTable = event_table_name(),
    SnapshotTable = snapshot_table_name(),
    PositionCounterTable = position_counter_table_name(),
    StreamSequenceTable = stream_sequence_table_name(),
    case {ets:info(EventTable, type), ets:info(EventTable, keypos)} of
        {undefined, undefined} ->
            EventTable = ets:new(
                EventTable, [set, named_table, public, {keypos, #event_record.key}]
            ),
            ok;
        {set, #event_record.key} ->
            ok;
        _ ->
            error({incompatible_journal, EventTable})
    end,
    _ = ensure_table(
        SnapshotTable, [set, named_table, public, {keypos, #snapshot_record.stream_id}]
    ),
    case ensure_table(PositionCounterTable, [set, named_table, public]) of
        true ->
            true = ets:insert_new(PositionCounterTable, {global_position, 0});
        false ->
            ok
    end,
    case ets:info(StreamSequenceTable, type) of
        undefined -> rebuild_stream_sequences(EventTable, StreamSequenceTable);
        _ -> ok
    end.

-spec stop() -> ok.
stop() ->
    delete_table(event_table_name()),
    delete_table(snapshot_table_name()),
    delete_table(position_counter_table_name()),
    delete_table(stream_sequence_table_name()),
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
            %% ponytail: global append lock; partition only with a commit-ordered log.
            global:trans(
                {{?MODULE, append}, self()},
                fun() -> append_locked(StreamId, ExpectedSequence, Events) end,
                [node()],
                infinity
            );
        {error, _} = Error ->
            Error
    end.

append_locked(StreamId, ExpectedSequence, Events) ->
    ActualSequence = stream_sequence(StreamId),
    case ExpectedSequence =:= ActualSequence of
        false ->
            {error, {wrong_expected_sequence, ExpectedSequence, ActualSequence}};
        true ->
            append_at_sequence(StreamId, ExpectedSequence, Events)
    end.

append_at_sequence(_StreamId, ExpectedSequence, []) ->
    {ok, ExpectedSequence};
append_at_sequence(StreamId, ExpectedSequence, Events) ->
    NumEvents = length(Events),
    EventTable = event_table_name(),
    PositionCounterTable = position_counter_table_name(),
    NewPosition = ets:update_counter(PositionCounterTable, global_position, NumEvents),
    Records = records_with_positions(Events, NewPosition - NumEvents),
    case ets:insert_new(EventTable, Records) of
        true ->
            ets:insert(stream_sequence_table_name(), {StreamId, ExpectedSequence + NumEvents}),
            {ok, ExpectedSequence + NumEvents};
        false ->
            _ = ets:update_counter(PositionCounterTable, global_position, -NumEvents),
            {error, duplicate_event}
    end.

records_with_positions([], _Position) ->
    [];
records_with_positions([Event | Rest], Position) ->
    [event_to_record(Event, Position) | records_with_positions(Rest, Position + 1)].

stream_sequence(StreamId) ->
    case ets:lookup(stream_sequence_table_name(), StreamId) of
        [{StreamId, Sequence}] -> Sequence;
        [] -> 0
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

event_to_record(Event, Position) ->
    {StreamId, Sequence} = Key = es_contract_event_envelope:key(Event),
    #event_record{
        key = Key,
        stream_id = StreamId,
        sequence = Sequence,
        position = Position,
        event = Event
    }.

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

ensure_table(Table, Options) ->
    case ets:info(Table) of
        undefined ->
            _ = ets:new(Table, Options),
            true;
        _ ->
            false
    end.

rebuild_stream_sequences(EventTable, StreamSequenceTable) ->
    Heads = ets:foldl(fun collect_sequence/2, #{}, EventTable),
    _ = ets:new(StreamSequenceTable, [set, named_table, public]),
    true = ets:insert(StreamSequenceTable, maps:to_list(Heads)),
    ok.

collect_sequence(Record, Heads) ->
    case validate_record(Record) of
        ok ->
            #event_record{stream_id = StreamId, sequence = Sequence} = Record,
            case Heads of
                #{StreamId := Current} when Current >= Sequence -> Heads;
                _ -> Heads#{StreamId => Sequence}
            end;
        {error, Reason} ->
            error({corrupted_event, Reason})
    end.

delete_table(Table) ->
    case ets:info(Table) of
        undefined ->
            ok;
        _ ->
            ets:delete(Table)
    end.

-spec store(snapshot()) -> ok | {error, es_contract_snapshot_store:store_error()}.
store(Snapshot) ->
    case es_contract_snapshot:validate(Snapshot) of
        ok ->
            %% Compare and replace under a lock of its own, never the append lock.
            global:trans(
                {{?MODULE, snapshot}, self()},
                fun() -> replace_snapshot(Snapshot) end,
                [node()],
                infinity
            );
        {error, Reason} ->
            {error, {invalid_snapshot, Reason}}
    end.

replace_snapshot(#{headers := #{stream_id := StreamId, revision := Revision}} = Snapshot) ->
    Table = snapshot_table_name(),
    Record = #snapshot_record{stream_id = StreamId, revision = Revision, snapshot = Snapshot},
    try
        case ets:lookup(Table, StreamId) of
            [#snapshot_record{revision = Latest}] when Latest > Revision ->
                ok;
            _ ->
                true = ets:insert(Table, Record),
                ok
        end
    catch
        error:badarg ->
            {error, {storage_failure, table_unavailable}}
    end.

-spec load_latest(stream_id(), es_contract_aggregate:revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_latest(StreamId, MaxRevision) when is_integer(MaxRevision), MaxRevision >= 0 ->
    try ets:lookup(snapshot_table_name(), StreamId) of
        [#snapshot_record{snapshot = Snapshot}] ->
            es_contract_snapshot_store:select(StreamId, MaxRevision, Snapshot);
        [] ->
            not_found
    catch
        error:badarg ->
            {error, {storage_failure, table_unavailable}}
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
    try ets:select(event_table_name(), MatchSpec) of
        Records -> fold_records(lists:keysort(Column, Records), Column, FoldFun, InitialAcc)
    catch
        error:badarg:Stacktrace ->
            {error, {error, badarg, Stacktrace}}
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

-spec event_table_name() -> atom().
event_table_name() ->
    application:get_env(es_store_ets, event_table_name, ?DEFAULT_EVENT_TABLE_NAME).

-spec snapshot_table_name() -> atom().
snapshot_table_name() ->
    application:get_env(es_store_ets, snapshot_table_name, ?DEFAULT_SNAPSHOT_TABLE_NAME).

-spec position_counter_table_name() -> atom().
position_counter_table_name() ->
    application:get_env(
        es_store_ets, position_counter_table_name, ?DEFAULT_POSITION_COUNTER_TABLE_NAME
    ).

-spec stream_sequence_table_name() -> atom().
stream_sequence_table_name() ->
    application:get_env(
        es_store_ets, stream_sequence_table_name, ?DEFAULT_STREAM_SEQUENCE_TABLE_NAME
    ).
