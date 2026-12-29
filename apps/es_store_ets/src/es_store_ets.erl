-module(es_store_ets).
-moduledoc """
Volatile, single-node journal. Events are native Erlang terms. One caller-side
`ets:insert_new/2` publishes the stream rows, global references and command key.
The journal lock serializes publication and head capture. No process can finish
an abandoned append on the writer's behalf. Readers pin a table and an immutable
prefix, then walk ordered keys without holding the lock across consumer code.

The application owns the tables. Stop consumers and discard external snapshots,
views and checkpoints before explicitly stopping and starting a new journal.
""".

-behaviour(es_contract_event_store).
-behaviour(es_contract_snapshot_store).

-export([start/0, stop/0, open/0, close/0, append/3, command_committed/2, head/1, global_head/0]).
-export([read_stream/3, read_all/2, fold/4, fold_all/3, store/1, load_latest/2]).
-export_type([event/0, stream_id/0, sequence/0, timestamp/0, snapshot/0, snapshot_data/0]).

-type stream_id() :: es_contract_stream:id().
-type sequence() :: es_contract_stream:sequence().
-type timestamp() :: non_neg_integer().
-type event() :: es_contract_event_envelope:t().
-type snapshot() :: es_contract_snapshot:t().
-type snapshot_data() :: es_contract_aggregate:state().
-export_type([position/0, revision/0]).
-type position() :: es_contract_event_store:position().
-type revision() :: es_contract_aggregate:revision().

-record(snapshot_record, {
    stream_id :: stream_id(),
    revision :: revision(),
    snapshot :: snapshot()
}).

-define(OWNER, {es_contract_event_store, ?MODULE}).
-define(UNAVAILABLE, {error, {storage_failure, table_unavailable}}).

-spec start() -> ok.
start() ->
    case application:ensure_all_started(?MODULE) of
        {ok, _} ->
            case tables() of
                undefined -> error(journal_lost);
                _ -> ok
            end;
        {error, {?MODULE, {Reason, _}}} ->
            error(Reason);
        {error, Reason} ->
            error(Reason)
    end.

-spec stop() -> ok.
stop() ->
    case application:stop(?MODULE) of
        ok -> ok;
        {error, {not_started, ?MODULE}} -> ok
    end,
    %% Explicit acknowledgement of a lost journal, never done by start/0.
    case persistent_term:get(?OWNER, undefined) of
        #{owner := Pid} ->
            case is_process_alive(Pid) of
                false -> close();
                true -> ok
            end;
        undefined ->
            ok
    end.

%% Called only by the application supervisor. Never adopt a table by name.
-doc false.
-spec open() -> ok | {error, journal_lost | {incompatible_journal, atom()}}.
open() ->
    Events = application:get_env(?MODULE, event_table_name, events),
    Snapshots = application:get_env(?MODULE, snapshot_table_name, snapshots),
    case persistent_term:get(?OWNER, undefined) of
        undefined ->
            case ets:whereis(Events) of
                undefined ->
                    _ = ets:new(Events, [named_table, public, ordered_set]),
                    _ = ets:new(Snapshots, [
                        named_table, public, set, {keypos, #snapshot_record.stream_id}
                    ]),
                    persistent_term:put(?OWNER, #{
                        owner => self(),
                        events => ets:whereis(Events),
                        snapshots => ets:whereis(Snapshots)
                    }),
                    ok;
                _ ->
                    {error, {incompatible_journal, Events}}
            end;
        _ ->
            {error, journal_lost}
    end.

-doc false.
-spec close() -> ok.
close() ->
    _ = persistent_term:erase(?OWNER),
    ok.

%% Keep the original tids: a replacement table with the same name is not
%% this journal. A lost journal also invalidates its snapshot table.
tables() ->
    case persistent_term:get(?OWNER, undefined) of
        #{events := Table, owner := Owner} = Tables ->
            case ets:info(Table, owner) of
                Owner ->
                    Tables;
                undefined ->
                    %% Even explicit deletion outside the owner ends its lifetime.
                    exit(Owner, kill),
                    undefined
            end;
        undefined ->
            undefined
    end.

%% Map keys (unlike tuple elements) compare in exact term order, recursively.
%% This preserves numeric types and equal maps without encoding stream IDs.
stream(Stream) -> #{Stream => true}.

-spec append(stream_id(), revision(), [event()]) -> {ok, revision()} | {error, term()}.
append(Stream, Revision, Events) ->
    maybe
        {ok, Id} ?= es_contract_event_store:validate_batch(Stream, Revision, Events),
        Scope = stream(Stream),
        with_journal(fun(Table) ->
            locked(fun() -> append_locked(Table, Scope, Id, Revision, Events) end)
        end)
    end.

locked(Fun) ->
    global:trans({{?MODULE, append}, self()}, Fun, [node()], infinity).

append_locked(Table, Scope, Id, Revision, Events) ->
    Command = {command, Scope, Id},
    case Id =/= undefined andalso ets:member(Table, Command) of
        true ->
            {error, command_already_committed};
        false ->
            case last(Table, Scope) of
                Revision when Events =:= [] ->
                    {ok, Revision};
                Revision ->
                    Start = last(Table, global) + 1,
                    {Rows, End} = rows(Events, Scope, Start, [{Command}]),
                    case insert(Table, Rows) of
                        true -> {ok, Revision + (End - Start)};
                        false -> {error, {storage_failure, key_collision}}
                    end;
                Actual ->
                    {error, {wrong_expected_revision, Revision, Actual}}
            end
    end.

rows([], _, Position, Acc) ->
    {Acc, Position};
rows([#{headers := #{sequence := Seq}} = Event | Rest], Scope, Position, Acc) ->
    Key = {Scope, Seq},
    rows(Rest, Scope, Position + 1, [{Key, Event}, {{global, Position}, Key} | Acc]).

-ifdef(TEST).
insert(Table, Rows) ->
    case get({?MODULE, insert}) of
        undefined -> ets:insert_new(Table, Rows);
        Insert -> Insert(Table, Rows)
    end.
-else.
insert(Table, Rows) -> ets:insert_new(Table, Rows).
-endif.

-spec command_committed(stream_id(), es_contract_command_envelope:id()) ->
    {ok, boolean()} | {error, term()}.
command_committed(Stream, Id) ->
    with_journal(fun(Table) -> {ok, ets:member(Table, {command, stream(Stream), Id})} end).

-spec head(stream_id()) -> {ok, revision()} | {error, term()}.
head(Stream) ->
    with_journal(fun(Table) -> {ok, horizon(Table, stream(Stream))} end).

-spec global_head() -> {ok, position() | empty} | {error, term()}.
global_head() ->
    with_journal(fun(Table) ->
        case horizon(Table, global) of
            -1 -> {ok, empty};
            Position -> {ok, Position}
        end
    end).

horizon(Table, Scope) ->
    locked(fun() -> last(Table, Scope) end).

last(Table, Scope) ->
    case ets:prev(Table, {Scope, infinity}) of
        {Scope, N} -> N;
        _ when Scope =:= global -> -1;
        _ -> 0
    end.

-spec read_stream(stream_id(), es_contract_range:range(), pos_integer()) ->
    {ok, [event()]} | {error, term()}.
read_stream(Stream, Range, Limit) ->
    read(stream(Stream), Range, Limit).

-spec read_all(es_contract_range:range(), pos_integer()) ->
    {ok, [{position(), event()}]} | {error, term()}.
read_all(Range, Limit) ->
    read(global, Range, Limit).

read(_, _, Limit) when not is_integer(Limit) orelse Limit =< 0 ->
    {error, {invalid_limit, Limit}};
read(Scope, {From, To}, Limit) when
    is_integer(From) andalso From >= 0 andalso
        (To =:= infinity orelse (is_integer(To) andalso To >= From))
->
    scan(Scope, {From, To}, Limit);
read(_, Range, _) ->
    {error, {invalid_range, Range}}.

scan(Scope, {From, To}, Limit) ->
    with_journal(fun(Table) ->
        End = min(To, horizon(Table, Scope) + 1),
        page(Table, Scope, From, End, min(Limit, End - From), [])
    end).

page(_, _, From, End, Limit, Acc) when From >= End; Limit =:= 0 ->
    {ok, lists:reverse(Acc)};
page(Table, Scope, From, End, Limit, Acc) ->
    case ets:next_lookup(Table, {Scope, From - 1}) of
        {{Scope, N}, [Row]} when N < End ->
            maybe
                {ok, Item} ?= item(Table, Scope, N, Row),
                page(Table, Scope, N + 1, End, Limit - 1, [Item | Acc])
            end;
        _ ->
            {ok, lists:reverse(Acc)}
    end.

item(Table, global, Position, {_, {Scope, Seq} = Key}) ->
    case ets:lookup(Table, Key) of
        [Row] ->
            maybe
                {ok, Event} ?= event(Scope, Seq, Row),
                {ok, {Position, Event}}
            end;
        [] ->
            {error, {corrupted_event, Key}}
    end;
item(_, Scope, Seq, Row) ->
    event(Scope, Seq, Row).

event(Scope, Seq, {_, #{headers := #{stream_id := Stream, sequence := Seq}} = Event}) when
    Scope =:= #{Stream => true}
->
    case es_contract_event_envelope:validate(Event) of
        ok -> {ok, Event};
        {error, Reason} -> {error, {corrupted_event, Reason}}
    end;
event(_, _, _) ->
    {error, {corrupted_event, invalid_event_record}}.

with_journal(Fun) ->
    case tables() of
        #{events := Table} ->
            try
                Fun(Table)
            catch
                error:badarg -> ?UNAVAILABLE
            end;
        undefined ->
            ?UNAVAILABLE
    end.

-spec fold(
    stream_id(), fun((event(), sequence(), term()) -> term()), term(), es_contract_range:range()
) ->
    {ok, term()} | {error, term()}.
fold(Stream, Fun, Acc, Range) ->
    reduce(scan(stream(Stream), Range, infinity), Fun, Acc).

-spec fold_all(fun((event(), position(), term()) -> term()), term(), es_contract_range:range()) ->
    {ok, term()} | {error, term()}.
fold_all(Fun, Acc, Range) ->
    reduce(scan(global, Range, infinity), Fun, Acc).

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
    Record = #snapshot_record{stream_id = StreamId, revision = Revision, snapshot = Snapshot},
    try
        Table = snapshot_table_name(),
        case ets:lookup(Table, StreamId) of
            [#snapshot_record{revision = Latest}] when Latest > Revision ->
                ok;
            _ ->
                true = ets:insert(Table, Record),
                ok
        end
    catch
        error:badarg -> ?UNAVAILABLE
    end.

-spec load_latest(stream_id(), revision()) ->
    {ok, snapshot()} | not_found | {error, es_contract_snapshot_store:read_error()}.
load_latest(StreamId, MaxRevision) when is_integer(MaxRevision), MaxRevision >= 0 ->
    try ets:lookup(snapshot_table_name(), StreamId) of
        [#snapshot_record{snapshot = Snapshot}] ->
            es_contract_snapshot_store:select(StreamId, MaxRevision, Snapshot);
        [] ->
            not_found
    catch
        error:badarg -> ?UNAVAILABLE
    end.

snapshot_table_name() ->
    case tables() of
        #{snapshots := Table} -> Table;
        undefined -> error(badarg)
    end.
