-module(es_kernel_store).
-moduledoc """
Event and optional snapshot storage. Page reads accept open-ended ranges.
For a fold the caller first captures a published head and supplies a finite
half-open range within that prefix. Reducers run in the caller, outside the
backend, and can continue, halt successfully or report an error.
""".

-export([new/1, new/2, monitor_journal/1, has_snapshot_store/1]).
-export([append/4, command_committed/3, head/2, global_head/1, read_stream/4, read_all/3]).
-export([fold/5, fold_all/4, store_snapshot/2, load_snapshot/3]).
-export_type([t/0, step/2, folder/3, fold_error/1, fold_result/2]).

-define(PROJECTION_PG_SCOPE, es_projection_pg).
-define(PAGE_SIZE, 256).

-type t() :: #{event_store := module(), snapshot_store => module()}.
-type step(Acc, Reason) :: {cont, Acc} | {halt, Acc} | {error, Reason}.
-type folder(Item, Acc, Reason) :: fun((Item, Acc) -> step(Acc, Reason)).
-type fold_error(Reason) ::
    {read_failed, es_contract_event_store:read_error()} | {consumer_failed, Reason}.
-type fold_result(Acc, Reason) :: {ok, Acc} | {error, fold_error(Reason)}.

-spec new(module()) -> t().
new(EventStore) ->
    #{event_store => EventStore}.

-spec new(module(), module()) -> t().
new(EventStore, SnapshotStore) ->
    #{event_store => EventStore, snapshot_store => SnapshotStore}.

-doc "Tie a materialization to the lifetime of a volatile journal.".
-spec monitor_journal(t()) -> ok.
monitor_journal(#{event_store := Module}) ->
    case persistent_term:get({es_contract_event_store, Module}, undefined) of
        #{owner := Owner} ->
            _ = erlang:monitor(process, Owner, [{tag, journal_down}]),
            ok;
        undefined ->
            ok
    end.

-spec append(t(), es_contract_stream:id(), es_contract_aggregate:revision(), [
    es_contract_event_envelope:t()
]) ->
    {ok, es_contract_aggregate:revision()} | {error, es_contract_event_store:append_error()}.
append(#{event_store := Module} = Store, Stream, Revision, Events) ->
    case Module:append(Stream, Revision, Events) of
        {ok, _} = Result when Events =/= [] ->
            notify_projections(Store),
            Result;
        Result ->
            Result
    end.

notify_projections(Store) ->
    case erlang:whereis(?PROJECTION_PG_SCOPE) of
        undefined ->
            ok;
        _Pid ->
            Members = pg:get_members(?PROJECTION_PG_SCOPE, {es_projection_wakeup, Store}),
            lists:foreach(fun(Pid) -> Pid ! events_appended end, Members)
    end.

-spec command_committed(t(), es_contract_stream:id(), es_contract_command_envelope:id()) ->
    {ok, boolean()} | {error, es_contract_event_store:read_error()}.
command_committed(#{event_store := Module}, Stream, CommandId) ->
    Module:command_committed(Stream, CommandId).

-spec head(t(), es_contract_stream:id()) ->
    {ok, es_contract_aggregate:revision()} | {error, es_contract_event_store:read_error()}.
head(#{event_store := Module}, Stream) ->
    Module:head(Stream).

-spec global_head(t()) ->
    {ok, es_contract_event_store:position() | empty}
    | {error, es_contract_event_store:read_error()}.
global_head(#{event_store := Module}) ->
    Module:global_head().

-spec read_stream(t(), es_contract_stream:id(), es_contract_range:range(), pos_integer()) ->
    {ok, [es_contract_event_envelope:t()]} | {error, es_contract_event_store:read_error()}.
read_stream(#{event_store := Module}, Stream, Range, Limit) ->
    Module:read_stream(Stream, Range, Limit).

-spec read_all(t(), es_contract_range:range(), pos_integer()) ->
    {ok, [es_contract_event_store:positioned_event()]}
    | {error, es_contract_event_store:read_error()}.
read_all(#{event_store := Module}, Range, Limit) ->
    Module:read_all(Range, Limit).

-doc "Reduce historical envelopes in stream sequence order without consulting the head.".
-spec fold(
    t(),
    es_contract_stream:id(),
    es_contract_range:bounded(),
    folder(es_contract_event_envelope:t(), Acc, Reason),
    Acc
) -> fold_result(Acc, Reason).
fold(Store, Stream, Range, Fun, Acc) ->
    Read = fun(Page) -> read_stream(Store, Stream, Page, ?PAGE_SIZE) end,
    fold_pages(Read, Range, Fun, Acc).

-doc "Reduce `{Position, Envelope}` pairs in global order, allowing gaps in positions.".
-spec fold_all(
    t(),
    es_contract_range:bounded(),
    folder(es_contract_event_store:positioned_event(), Acc, Reason),
    Acc
) -> fold_result(Acc, Reason).
fold_all(Store, Range, Fun, Acc) ->
    Read = fun(Page) -> read_all(Store, Page, ?PAGE_SIZE) end,
    fold_pages(Read, Range, Fun, Acc).

fold_pages(Read, {From, To} = Range, Fun, Acc) when
    is_integer(From), From >= 0, is_integer(To), From < To
->
    case Read(Range) of
        {ok, []} -> {ok, Acc};
        {ok, Page} -> reduce(Page, Read, To, Fun, Acc);
        {error, Reason} -> {error, {read_failed, Reason}}
    end;
fold_pages(_, {N, N}, _, Acc) when is_integer(N), N >= 0 ->
    {ok, Acc};
fold_pages(_, Range, _, _) ->
    {error, {read_failed, {invalid_range, Range}}}.

reduce([Item | Rest], Read, To, Fun, Acc) ->
    case Fun(Item, Acc) of
        {cont, Next} when Rest =:= [] -> fold_pages(Read, {successor(Item), To}, Fun, Next);
        {cont, Next} -> reduce(Rest, Read, To, Fun, Next);
        {halt, Final} -> {ok, Final};
        {error, Reason} -> {error, {consumer_failed, Reason}}
    end.

successor(#{headers := #{sequence := Sequence}}) -> Sequence + 1;
successor({Position, _}) -> Position + 1.

-spec has_snapshot_store(t()) -> boolean().
has_snapshot_store(Store) ->
    is_map_key(snapshot_store, Store).

-spec store_snapshot(t(), es_contract_snapshot:t()) ->
    ok | {error, snapshot_store_not_configured | es_contract_snapshot_store:store_error()}.
store_snapshot(#{snapshot_store := Module}, Snapshot) ->
    Module:store(Snapshot);
store_snapshot(#{}, _) ->
    {error, snapshot_store_not_configured}.

-spec load_snapshot(t(), es_contract_stream:id(), es_contract_aggregate:revision()) ->
    {ok, es_contract_snapshot:t()}
    | not_found
    | {error, snapshot_store_not_configured | es_contract_snapshot_store:read_error()}.
load_snapshot(#{snapshot_store := Module}, Stream, MaxRevision) ->
    Module:load_latest(Stream, MaxRevision);
load_snapshot(#{}, _, _) ->
    {error, snapshot_store_not_configured}.
