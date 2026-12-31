-module(es_kernel_snapshot).
-moduledoc """
A load or save has one deadline, including admission and the domain's version
query. Only a compatible, timely load can supply a replay origin. Mandatory
initialization, replay and materialization stay in the aggregate process.
""".

-export([load/5, save/5]).
-export_type([saved/0]).

-type saved() :: {es_contract_aggregate:revision(), es_contract_aggregate:state()}.

-spec load(
    es_kernel_instance:t(),
    es_contract_domain:descriptor(),
    es_contract_stream:id(),
    es_contract_aggregate:revision(),
    es_kernel_aggregate:options()
) -> {ok, saved()} | skip.
load(Instance, Domain, Stream, Head, #{snapshot_timeout := Timeout}) ->
    Store = es_kernel_instance:store(Instance),
    case enabled(Store, Domain) of
        false ->
            skip;
        true ->
            Deadline = es_kernel_deadline:new(Timeout),
            Operation = fun() -> read(Store, Domain, Stream, Head, Deadline) end,
            attempt(Instance, load, Stream, Deadline, Operation)
    end.

read(Store, Domain, Stream, Head, Deadline) ->
    maybe
        {ok, Snapshot} ?= es_kernel_store:load_snapshot(Store, Stream, Head),
        {ok, #{headers := Headers, data := State}} ?=
            es_contract_snapshot_store:select(Stream, Head, Snapshot),
        #{revision := Revision, snapshot_version := Version} = Headers,
        ok ?= in_time(Deadline),
        {ok, Version} ?= version(Domain),
        {ok, {Revision, State}}
    else
        not_found -> skip;
        {ok, _OtherVersion} -> skip;
        {error, _} = Error -> Error
    end.

-spec save(
    es_kernel_instance:t(),
    es_contract_domain:descriptor(),
    es_contract_stream:id(),
    saved(),
    es_kernel_aggregate:options()
) -> ok.
save(Instance, Domain, Stream, {Revision, State}, #{snapshot_timeout := Timeout, now_fun := Now}) ->
    Store = es_kernel_instance:store(Instance),
    case enabled(Store, Domain) of
        false ->
            ok;
        true ->
            Deadline = es_kernel_deadline:new(Timeout),
            Operation = fun() ->
                maybe
                    {ok, Version} ?= version(Domain),
                    ok ?= in_time(Deadline),
                    Snapshot = es_contract_snapshot:new(Stream, Revision, Version, Now(), State),
                    ok ?= in_time(Deadline),
                    es_kernel_store:store_snapshot(Store, Snapshot)
                end
            end,
            _ = attempt(Instance, save, Stream, Deadline, Operation),
            ok
    end.

enabled(Store, Domain) ->
    es_kernel_store:has_snapshot_store(Store) andalso es_kernel_domain:has_snapshot_version(Domain).

version(Domain) ->
    case es_kernel_domain:snapshot_version(Domain) of
        {ok, V} when is_integer(V), V > 0 -> {ok, V};
        {ok, Invalid} -> {error, {invalid_snapshot_version, Invalid}};
        {error, Reason} -> {error, {version_failed, Reason}}
    end.

in_time(Deadline) ->
    case es_kernel_deadline:expired(Deadline) of
        true -> {error, snapshot_timeout};
        false -> ok
    end.

attempt(Instance, Kind, Stream, Deadline, Operation) ->
    Id = es_kernel_instance:id(Instance),
    case es_kernel_snapshot_tasks:run(Id, Deadline, Operation) of
        {error, Reason} ->
            logger:warning("Snapshot ~p failed for ~p: ~p", [Kind, Stream, Reason]),
            skip;
        Result ->
            Result
    end.
