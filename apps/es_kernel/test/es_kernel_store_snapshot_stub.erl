-module(es_kernel_store_snapshot_stub).

-behaviour(es_contract_snapshot_store).

-export([start/0, stop/0, store/1, load_latest/2]).

-define(TABLE, ?MODULE).

-spec start() -> ok.
start() ->
    case ets:info(?TABLE) of
        undefined ->
            try
                _ = ets:new(?TABLE, [set, named_table, public]),
                ok
            catch
                error:badarg ->
                    ok
            end;
        _ ->
            ok
    end.

-spec stop() -> ok.
stop() ->
    case ets:info(?TABLE) of
        undefined ->
            ok;
        _ ->
            try
                ets:delete(?TABLE),
                ok
            catch
                error:badarg ->
                    ok
            end
    end.

-spec store(es_contract_snapshot:t()) -> ok.
store(#{headers := #{stream_id := StreamId, revision := Revision}} = Snapshot) ->
    case ets:lookup(?TABLE, StreamId) of
        [{_, #{headers := #{revision := Latest}}}] when Latest > Revision ->
            ok;
        _ ->
            true = ets:insert(?TABLE, {StreamId, Snapshot}),
            ok
    end.

-spec load_latest(es_contract_stream:id(), es_contract_aggregate:revision()) ->
    {ok, es_contract_snapshot:t()} | not_found.
load_latest(StreamId, MaxRevision) ->
    case ets:lookup(?TABLE, StreamId) of
        [{_, #{headers := #{revision := Revision}} = Snapshot}] when Revision =< MaxRevision ->
            {ok, Snapshot};
        _ ->
            not_found
    end.
