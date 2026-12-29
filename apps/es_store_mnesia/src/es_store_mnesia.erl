-module(es_store_mnesia).
-moduledoc """
Single-node, volatile Mnesia journal (`ram_copies`). The calling process owns
the top-level transaction. All views conflict with appends on `global_position`;
Mnesia resolves the coordinator's decision before releasing its locks.

Only immutable rows are written. OTP may redo a decided transaction if the
coordinator dies after releasing locks but before unregistering. Rewriting an
old counter would then regress the head. Both heads are instead the greatest
published keys. Native terms retain exact identity for this journal's lifetime.
""".

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).

-export([
    start/0,
    stop/0,
    fold/4,
    fold_all/3,
    append/3,
    command_committed/2,
    head/1,
    global_head/0,
    read_stream/3,
    read_all/2,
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

-export_type([revision/0, position/0]).
-type revision() :: es_contract_aggregate:revision().
-type position() :: es_contract_event_store:position().

-record(journal_row, {key, value}).
-record(journal_position, {key, value}).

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

-define(JOURNAL, {es_contract_event_store, ?MODULE}).

-spec start() -> ok.
start() ->
    cache_table_names(),
    Events = event_table_name(),
    Positions = position_counter_table_name(),
    Snapshots = snapshot_table_name(),
    Tables = mnesia:system_info(tables),
    case {lists:member(Events, Tables), lists:member(Positions, Tables)} of
        {false, false} ->
            create_journal(Events, Positions, Snapshots, Tables);
        {true, true} ->
            check_table(Events, journal_row, record_info(fields, journal_row)),
            check_table(Positions, journal_position, record_info(fields, journal_position));
        {false, true} ->
            error({incompatible_journal, Events});
        {true, false} ->
            error({incompatible_journal, Positions})
    end,
    Owner = whereis(mnesia_tm),
    case mnesia:transaction(fun() -> journal_id(Events, Positions, read) end) of
        {atomic, Id} ->
            Journal = #{owner => Owner, id => Id},
            case persistent_term:get(?JOURNAL, Journal) of
                Journal ->
                    ensure_snapshot_table(Snapshots),
                    persistent_term:put(?JOURNAL, Journal);
                _ ->
                    error(journal_lost)
            end;
        {aborted, Reason} ->
            error(Reason)
    end.

create_journal(Events, Positions, Snapshots, Tables) ->
    case
        persistent_term:get(?JOURNAL, undefined) =/= undefined orelse
            lists:member(Snapshots, Tables)
    of
        true -> error(journal_lost);
        false -> ok
    end,
    create_table(Events, journal_row, record_info(fields, journal_row)),
    create_table(Positions, journal_position, record_info(fields, journal_position)),
    Id = make_ref(),
    {atomic, ok} = mnesia:transaction(fun() ->
        ok = mnesia:write(Positions, #journal_position{key = global_position, value = Id}, write),
        mnesia:write(Events, #journal_row{key = journal_id, value = Id}, write)
    end),
    ok.

create_table(Table, Name, Fields) ->
    {atomic, ok} = mnesia:create_table(Table, [
        {attributes, Fields}, {record_name, Name}, {type, ordered_set}, {ram_copies, [node()]}
    ]),
    ok.

check_table(Table, Name, Fields) ->
    Local = node(),
    case maps:from_list(mnesia:table_info(Table, all)) of
        #{
            type := ordered_set,
            record_name := Name,
            attributes := Fields,
            ram_copies := [Local],
            disc_copies := [],
            disc_only_copies := []
        } ->
            ok;
        _ ->
            error({incompatible_journal, Table})
    end.

-spec stop() -> ok.
stop() ->
    _ = persistent_term:erase(?JOURNAL),
    ok.

journal_id(Events, Positions, Lock) ->
    case mnesia:read(Positions, global_position, Lock) of
        [#journal_position{value = Id}] when is_reference(Id) ->
            case mnesia:read(Events, journal_id, read) of
                [#journal_row{value = Id}] -> Id;
                _ -> mnesia:abort({incompatible_journal, Events})
            end;
        _ ->
            mnesia:abort({incompatible_journal, Positions})
    end.

%% Nested transactions would expose provisional success and let an outer
%% coordinator commit after the apparent owner has finished.
transaction(Lock, Fun) ->
    case {mnesia:is_transaction(), persistent_term:get(?JOURNAL, undefined)} of
        {true, _} ->
            {error, {storage_failure, nested_transaction}};
        {false, undefined} ->
            {error, {storage_failure, journal_unavailable}};
        {false, #{id := Id}} ->
            Events = event_table_name(),
            Positions = position_counter_table_name(),
            Tx = fun() ->
                Id = journal_id(Events, Positions, Lock),
                Fun(Events, Positions)
            end,
            case mnesia:transaction(Tx) of
                {atomic, Result} -> Result;
                {aborted, {corrupted_event, _} = Error} when Lock =:= read -> {error, Error};
                {aborted, Reason} -> {error, {storage_failure, Reason}}
            end
    end.

%% Map keys compare in exact term order even inside an ordered_set.
scope(Stream) -> #{Stream => true}.

-spec append(stream_id(), revision(), [event()]) -> {ok, revision()} | {error, term()}.
append(Stream, Revision, Batch) ->
    maybe
        {ok, Id} ?= es_contract_event_store:validate_batch(Stream, Revision, Batch),
        Scope = scope(Stream),
        transaction(write, fun(Events, Positions) ->
            Key = {command, Scope, Id},
            case Id =/= undefined andalso committed(Events, Key) of
                true ->
                    {error, command_already_committed};
                false ->
                    append_locked(Events, Positions, Key, Revision, Batch)
            end
        end)
    end.

append_locked(Events, Positions, {command, Scope, _} = Key, Revision, Batch) ->
    case revision(Events, Scope) of
        Revision when Batch =:= [] ->
            {ok, Revision};
        Revision ->
            First = last_position(Positions) + 1,
            %% The position lock already excludes every journal reader and
            %% writer. Avoid two additional lock-manager calls per event.
            ok = mnesia:write_lock_table(Events),
            ok = mnesia:write_lock_table(Positions),
            ok = mnesia:write(Events, #journal_row{key = Key, value = true}, write),
            End = publish(Events, Positions, Scope, Batch, First),
            {ok, Revision + (End - First)};
        Actual ->
            {error, {wrong_expected_revision, Revision, Actual}}
    end.

publish(_, _, _, [], Pos) ->
    Pos;
publish(Events, Positions, Scope, [#{headers := #{sequence := Seq}} = Event | Rest], Pos) ->
    Key = {Scope, Seq},
    ok = mnesia:write(Events, #journal_row{key = Key, value = Event}, write),
    ok = mnesia:write(Positions, #journal_position{key = Pos, value = Key}, write),
    publish(Events, Positions, Scope, Rest, Pos + 1).

-spec command_committed(stream_id(), es_contract_command_envelope:id()) ->
    {ok, boolean()} | {error, term()}.
command_committed(Stream, Id) ->
    transaction(read, fun(Events, _) ->
        {ok, committed(Events, {command, scope(Stream), Id})}
    end).

committed(Events, Key) ->
    case mnesia:read(Events, Key, read) of
        [] -> false;
        [#journal_row{value = true}] -> true;
        _ -> mnesia:abort({corrupted_event, Key})
    end.

-spec head(stream_id()) -> {ok, revision()} | {error, term()}.
head(Stream) ->
    transaction(read, fun(Events, _) -> {ok, revision(Events, scope(Stream))} end).

revision(Events, Scope) ->
    case last_sequence(Events, Scope) of
        0 ->
            0;
        Seq ->
            _ = event(Events, {Scope, Seq}),
            Seq
    end.

last_sequence(Events, Scope) ->
    case mnesia:prev(Events, {Scope, infinity}) of
        {Scope, Seq} -> Seq;
        _ -> 0
    end.

-spec global_head() -> {ok, position() | empty} | {error, term()}.
global_head() ->
    transaction(read, fun(_, Positions) ->
        case last_position(Positions) of
            -1 -> {ok, empty};
            Pos -> {ok, Pos}
        end
    end).

last_position(Positions) ->
    case mnesia:prev(Positions, global_position) of
        '$end_of_table' -> -1;
        Pos when is_integer(Pos), Pos >= 0 -> Pos
    end.

-spec read_stream(stream_id(), es_contract_range:range(), pos_integer()) ->
    {ok, [event()]} | {error, term()}.
read_stream(Stream, Range, Limit) ->
    read(scope(Stream), Range, Limit).

-spec read_all(es_contract_range:range(), pos_integer()) ->
    {ok, [{position(), event()}]} | {error, term()}.
read_all(Range, Limit) ->
    read(global, Range, Limit).

read(_, _, Limit) when not is_integer(Limit) orelse Limit =< 0 ->
    {error, {invalid_limit, Limit}};
read(Scope, {From, To} = Range, Limit) when
    is_integer(From) andalso From >= 0 andalso
        (To =:= infinity orelse (is_integer(To) andalso To >= From))
->
    scan(Scope, Range, Limit);
read(_, Range, _) ->
    {error, {invalid_range, Range}}.

scan(global, {From, To}, Limit) ->
    transaction(read, fun(Events, Positions) ->
        ok = mnesia:read_lock_table(Events),
        End = min(To, last_position(Positions) + 1),
        {ok, global_page(Events, Positions, From, End, min(Limit, End - From), [])}
    end);
scan(Scope, {From, To}, Limit) ->
    transaction(read, fun(Events, _) ->
        Start = max(1, From),
        End = min(To, last_sequence(Events, Scope) + 1),
        Count = min(Limit, End - Start),
        {ok, stream_page(Events, Scope, Start, Count)}
    end).

stream_page(_, _, _, Count) when Count =< 0 ->
    [];
stream_page(Events, Scope, Seq, Count) ->
    [event(Events, {Scope, Seq}) | stream_page(Events, Scope, Seq + 1, Count - 1)].

global_page(_, _, From, To, Limit, Acc) when From >= To; Limit =:= 0 ->
    lists:reverse(Acc);
global_page(Events, Positions, From, To, Limit, Acc) ->
    case mnesia:next(Positions, From - 1) of
        Pos when is_integer(Pos), Pos < To ->
            [#journal_position{value = Key}] = mnesia:read(Positions, Pos, read),
            Item = {Pos, event(Events, Key)},
            global_page(Events, Positions, Pos + 1, To, Limit - 1, [Item | Acc]);
        _ ->
            lists:reverse(Acc)
    end.

event(Events, Key) ->
    case mnesia:read(Events, Key, read) of
        [#journal_row{value = #{headers := #{stream_id := Stream, sequence := Seq}} = Event}] when
            Key =:= {#{Stream => true}, Seq}
        ->
            case es_contract_event_envelope:validate(Event) of
                ok -> Event;
                {error, Reason} -> mnesia:abort({corrupted_event, Reason})
            end;
        _ ->
            mnesia:abort({corrupted_event, Key})
    end.

-spec fold(
    stream_id(), fun((event(), sequence(), term()) -> term()), term(), es_contract_range:range()
) ->
    {ok, term()} | {error, term()}.
fold(Stream, Fun, Acc, Range) ->
    reduce(scan(scope(Stream), Range, infinity), Fun, Acc).

-spec fold_all(fun((event(), position(), term()) -> term()), term(), es_contract_range:range()) ->
    {ok, term()} | {error, term()}.
fold_all(Fun, Acc, Range) ->
    reduce(scan(global, Range, infinity), Fun, Acc).

%% Run consumer code once, outside Mnesia's retryable transaction.
reduce({ok, Rows}, Fun, Acc) ->
    Step = fun
        ({Position, Event}, A) -> Fun(Event, Position, A);
        (#{headers := #{sequence := Seq}} = Event, A) -> Fun(Event, Seq, A)
    end,
    {ok, lists:foldl(Step, Acc, Rows)};
reduce({error, _} = Error, _, _) ->
    Error.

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
