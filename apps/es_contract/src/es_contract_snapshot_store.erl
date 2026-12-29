-module(es_contract_snapshot_store).
-moduledoc """
Behaviour for snapshot store backends. Snapshots are optional: events remain
the source of truth, and a backend needs neither history nor deletion.

`store/1` compares the incoming revision with the retained one and publishes
atomically: a first or higher revision becomes latest, an equal revision
replaces the whole envelope, and a lower revision is ignored with `ok`.

`load_latest/2` returns the retained snapshot of the stream with the greatest
revision at or below the mandatory finite bound, or `not_found`.

A `storage_failure` on write means persistence was not confirmed. It never
affects the committed history.
""".

-export([select/3]).
-export_type([store_error/0, read_error/0]).

-type store_error() ::
    {invalid_snapshot, term()}
    | {storage_failure, term()}.

-type read_error() ::
    {storage_failure, term()}
    | {corrupted_snapshot, term()}.

-callback store(es_contract_snapshot:t()) ->
    ok | {error, store_error()}.

-callback load_latest(
    StreamId :: es_contract_stream:id(),
    MaxRevision :: es_contract_aggregate:revision()
) -> {ok, es_contract_snapshot:t()} | not_found | {error, read_error()}.

-doc "Check what a backend decoded for a stream and apply the revision bound.".
-spec select(es_contract_stream:id(), es_contract_aggregate:revision(), term()) ->
    {ok, es_contract_snapshot:t()} | not_found | {error, {corrupted_snapshot, term()}}.
select(StreamId, MaxRevision, Snapshot) ->
    case es_contract_snapshot:validate(Snapshot) of
        ok ->
            case Snapshot of
                #{headers := #{stream_id := StreamId, revision := Revision}} when
                    Revision =< MaxRevision
                ->
                    {ok, Snapshot};
                #{headers := #{stream_id := StreamId}} ->
                    not_found;
                _ ->
                    {error, {corrupted_snapshot, stream_mismatch}}
            end;
        {error, Reason} ->
            {error, {corrupted_snapshot, Reason}}
    end.
